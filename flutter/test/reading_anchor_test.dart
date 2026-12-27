import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/transcript.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

Obj _message(String text, {String? id}) => {
  'id': id ?? text,
  'type': 'agentMessage',
  'phase': 'commentary',
  'text': text,
};

Obj _turn(int n) => {
  'id': 'turn$n',
  'items': [_message('line$n')],
};

class _ImageApi extends Scenario implements Bridge {
  final result = Completer<Uint8List>();
  void resolve() => result.complete(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgaPj/HwAEggJ/59habAAAAABJRU5ErkJggg==',
    ),
  );
  @override
  Future<Uint8List> image(String id, String cwd, String path) => result.future;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TrackedTurn extends MapView<String, dynamic> {
  _TrackedTurn(int n) : super(_turn(n));
  bool built = false;
  @override
  dynamic operator [](Object? key) {
    if (key == 'items') built = true;
    return super[key];
  }
}

class _Chat {
  _Chat(this.tester) {
    addTearDown(scroll.dispose);
    addTearDown(api.bus.close);
  }
  final WidgetTester tester;
  final scroll = ScrollController();
  final api = _ImageApi();
  final turns = List.generate(40, _turn);

  VoidCallback? earlier;
  Future<void> show({Obj thread = Scenario.main}) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Transcript(
          api: api,
          thread: thread,
          turns: turns,
          scroll: scroll,
          earlier: earlier,
        ),
      ),
    ),
  );

  Future<void> readAt(double pixels) async {
    await show();
    scroll.jumpTo(pixels);
    await tester.pumpAndSettle();
  }

  double y(String text) {
    final top = tester.getTopLeft(find.text(text)).dy;
    expect(top, inInclusiveRange(0, 600));
    return top;
  }
}

void main() {
  testWidgets('a shrink cannot expose a fake bottom above unloaded turns', (
    tester,
  ) async {
    final chat = _Chat(tester);
    final items = List.generate(50, (i) => _message('step$i'));
    chat.turns.last['items'] = items;
    await chat.readAt(1200);
    final before = chat.y('step18');
    chat.turns.addAll(List.generate(100, (i) => _turn(i + 40)));
    await chat.show();
    expect(chat.y('step18') - before, closeTo(0, .01));
    items.removeRange(20, items.length);
    await chat.show();
    expect(tester.takeException(), isNull);
    expect(chat.y('step18') - before, closeTo(0, .01));
    expect(chat.scroll.offset, greaterThan(1));
  });

  testWidgets('a streamed turn cannot evict the reader before correction', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.readAt(90);
    final before = chat.y('line31');
    for (final n in [800, 2000, 20, 1]) {
      chat.turns.last['items'] = [_message('text ' * n, id: 'line39')];
      await chat.show();
      expect(chat.y('line31') - before, closeTo(0, .01));
      expect(chat.scroll.offset, greaterThan(1));
    }
  });

  testWidgets('older page and a tall new answer arrive in one frame', (
    tester,
  ) async {
    final chat = _Chat(tester);
    chat.earlier = () {};
    await chat.show();
    chat.scroll.jumpTo(chat.scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final before = chat.y('line3');
    expect(find.text('加载更早的消息'), findsOneWidget);
    chat.earlier = null;
    chat.turns.insertAll(0, List.generate(12, (i) => _turn(i + 100)));
    chat.turns.add({
      'id': 'huge',
      'items': [_message('stream ' * 4000)],
    });
    await chat.show();
    expect(chat.y('line3') - before, closeTo(0, .01));
    expect(find.text('加载更早的消息'), findsNothing);
  });

  testWidgets('repeated offscreen appends do not drift', (tester) async {
    final chat = _Chat(tester);
    await chat.readAt(610);
    final before = chat.y('line20');
    for (var i = 40; i < 65; i++) {
      chat.turns.add({
        'id': 'turn$i',
        'items': [_message('tail ' * i)],
      });
      await chat.show();
      expect(chat.y('line20') - before, closeTo(0, .01));
    }
  });

  testWidgets('a single streaming answer keeps its own top fixed', (
    tester,
  ) async {
    final chat = _Chat(tester);
    final answer = {
      'type': 'agentMessage',
      'text': 'stream ' * 500,
      'id': 'answer',
    };
    chat.turns.last['items'] = [answer];
    await chat.readAt(580);
    final paragraph = find.textContaining('stream');
    final before = tester.getTopLeft(paragraph).dy;
    expect(before, lessThan(0));
    expect(tester.getBottomLeft(paragraph).dy, greaterThan(600));
    answer['text'] = 'stream ' * 800;
    await chat.show();
    expect(tester.getTopLeft(paragraph).dy - before, closeTo(0, .01));
  });

  testWidgets(
    'streams during a drag preserve user motion and never signal bottom',
    (tester) async {
      final chat = _Chat(tester);
      await chat.readAt(130);
      final observed = <double>[];
      chat.scroll.addListener(() => observed.add(chat.scroll.offset));
      final gesture = await tester.startGesture(const Offset(300, 150));
      await gesture.moveBy(const Offset(0, 40));
      await tester.pump();
      final before = chat.y('line26');
      await gesture.moveBy(const Offset(0, 30));
      chat.turns.add(_turn(40));
      await chat.show();
      expect(chat.y('line26') - before, closeTo(30, .01));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(observed, isNotEmpty);
      expect(observed, everyElement(greaterThan(1)));
    },
  );

  testWidgets('a new turn does not recreate the visible answer at bottom', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.show();
    final first = tester.element(find.text('line39'));
    chat.turns.addAll([_turn(40), _turn(41)]);
    await chat.show();
    expect(tester.element(find.text('line39')), same(first));
    expect(chat.scroll.offset, 0);
  });

  testWidgets('an image resolving below the reader is compensated', (
    tester,
  ) async {
    final chat = _Chat(tester);
    chat.turns.last['items'] = [
      {
        'id': 'image',
        'type': 'imageGeneration',
        'savedPath': '/example/test.png',
      },
    ];
    await chat.readAt(6);
    final before = chat.y('line35');
    expect(find.text('加载图片…'), findsOneWidget);
    chat.api.resolve();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(chat.y('line35') - before, closeTo(0, .01));
    expect(chat.scroll.offset, greaterThan(6));
  });

  testWidgets('an image resolving above the reader inside a large turn', (
    tester,
  ) async {
    final chat = _Chat(tester);
    chat.turns.last['items'] = [
      {
        'id': 'image',
        'type': 'imageGeneration',
        'savedPath': '/example/test.png',
      },
      for (var i = 0; i < 40; i++) _message('step$i'),
    ];
    await chat.readAt(240);
    final before = chat.y('step25');
    expect(find.text('加载图片…'), findsOneWidget);
    chat.api.resolve();
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(chat.y('step25') - before, closeTo(0, .01));
  });

  testWidgets('an offscreen tail does not cause a jump when scrolling back', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.readAt(880);
    final distanceToTop =
        chat.scroll.position.maxScrollExtent - chat.scroll.offset;
    final before = chat.y('line15');
    chat.turns.addAll(List.generate(100, (i) => _turn(i + 40)));
    await chat.show();
    expect(chat.y('line15') - before, closeTo(0, .01));
    chat.scroll.jumpTo(180);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(chat.scroll.offset, greaterThan(1));
    chat.scroll.jumpTo(chat.scroll.position.maxScrollExtent - distanceToTop);
    await tester.pumpAndSettle();
    expect(chat.y('line15') - before, closeTo(0, .01));
    for (var i = 0; i < 22; i++) {
      chat.scroll.jumpTo(chat.scroll.offset - 50);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(chat.scroll.offset, greaterThan(1));
    }
    chat.y('line40');
  });

  testWidgets('lazy offscreen tail can grow and still scroll back to bottom', (
    tester,
  ) async {
    final chat = _Chat(tester);
    chat.turns.addAll(List.generate(280, (i) => _turn(40 + i)));
    await chat.readAt(1500);
    final before = chat.y('line280');
    expect(find.text('line319'), findsNothing);
    chat.turns.last['items'] = [_message('offscreen ' * 1000)];
    await chat.show();
    expect(chat.y('line280') - before, closeTo(0, .01));
    chat.turns.addAll(List.generate(150, (i) => _turn(i + 320)));
    await chat.show();
    expect(chat.y('line280') - before, closeTo(0, .01));
    expect(find.byType(Text).evaluate().length, lessThan(40));
    expect(find.text('line469'), findsNothing);
    chat.scroll.jumpTo(180);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    chat.scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(chat.scroll.offset, 0);
    chat.y('line469');
  });

  testWidgets('a huge tail appended near the reader stays lazy', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.readAt(180);
    final before = chat.y('line25');
    final tail = List.generate(500, (i) => _TrackedTurn(i + 40));
    chat.turns.addAll(tail);
    await chat.show();
    expect(chat.y('line25') - before, closeTo(0, .01));
    expect(tail.where((t) => t.built).length, lessThan(40));
    chat.scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(chat.scroll.offset, 0);
    chat.y('line539');
  });

  testWidgets('a long turn grows and shrinks below its visible messages', (
    tester,
  ) async {
    final chat = _Chat(tester);
    final items = List.generate(50, (i) => _message('step$i'));
    chat.turns.last['items'] = items;
    await chat.readAt(950);
    final before = chat.y('step20');
    items.add(_message('new'));
    await chat.show();
    expect(chat.y('step20') - before, closeTo(0, .01));
    for (final size in [200, 400, 600, 90, 1]) {
      items.last['text'] = 'new ' * size;
      await chat.show();
      expect(chat.y('step20') - before, closeTo(0, .01));
      expect(chat.scroll.offset, greaterThan(950));
    }
  });

  testWidgets('folding below the reading point does not move it', (
    tester,
  ) async {
    final chat = _Chat(tester);
    chat.turns.last['items'] = [
      for (var i = 0; i < 30; i++) _message('step$i'),
      {'type': 'reasoning', 'id': 'r', 'summary': 'detail ' * 500},
      for (var i = 0; i < 6; i++) _message('after$i'),
    ];
    await chat.readAt(120);
    final before = chat.y('step25');
    for (final open in [true, false]) {
      await tester.tap(find.text('思考'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('detail'),
        open ? findsOneWidget : findsNothing,
      );
      expect(chat.y('step25') - before, closeTo(0, .01));
    }
  });

  testWidgets(
    'prepend older history and switch threads on the same controller',
    (tester) async {
      final chat = _Chat(tester);
      await chat.readAt(1000);
      final before = chat.y('line5');
      chat.turns.insertAll(0, List.generate(20, (i) => _turn(i + 40)));
      await chat.show();
      expect(chat.y('line5') - before, closeTo(0, .01));
      expect(chat.scroll.offset, 1000);
      await chat.show(thread: Scenario.other);
      expect(chat.scroll.offset, 0);
      chat.y('line39');
    },
  );

  testWidgets('bottom follows appends and streaming; jumpTo(0) resumes it', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.show();
    final bottom = chat.y('line39');
    chat.turns.add(_turn(40));
    await chat.show();
    expect(chat.scroll.offset, 0);
    expect(chat.y('line40'), bottom);
    chat.turns.last['items'] = [_message('stream ' * 200), _message('end')];
    await chat.show();
    expect(chat.y('end'), bottom);
    expect(chat.scroll.offset, 0);
    chat.scroll.jumpTo(700);
    await tester.pumpAndSettle();
    chat.scroll.jumpTo(0);
    chat.turns.add(_turn(41));
    await chat.show();
    expect(chat.y('line41'), bottom);
    expect(chat.scroll.offset, 0);
  });

  testWidgets('reading near bottom but outside the read threshold', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.readAt(6);
    final before = chat.y('line30');
    chat.turns.add(_turn(40));
    await chat.show();
    expect(chat.y('line30') - before, closeTo(0, .01));
  });

  testWidgets('new turn preserves the visible line in the first frame', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.readAt(180);
    final before = chat.y('line25');
    chat.turns.add(_turn(40));
    await chat.show();
    expect(chat.y('line25') - before, closeTo(0, .01));
    expect(chat.scroll.offset, greaterThan(180));
  });
}
