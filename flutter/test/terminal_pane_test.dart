import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/terminal_pane.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

class _Socket extends Stream<dynamic> implements WebSocket {
  final incoming = StreamController<dynamic>();
  final sent = <Object>[];
  bool failWrite = false;
  Iterable<String> get input => sent.whereType<List<int>>().map(utf8.decode);
  @override
  int readyState = WebSocket.open;

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(dynamic data) {
    if (failWrite) throw const SocketException('write failure');
    sent.add(data as Object);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    readyState = WebSocket.closed;
    unawaited(incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Api implements Channel, TerminalApi {
  Completer<WebSocket>? pending;
  final paths = <String>[];
  final sockets = <_Socket>[];
  @override
  Stream<Obj> get events => const Stream.empty();

  @override
  Future<WebSocket> terminal(String cwd) async {
    paths.add(cwd);
    final attempt = pending;
    pending = null;
    if (attempt != null) return attempt.future;
    final socket = _Socket();
    sockets.add(socket);
    return socket;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Api api;
  late Session session;
  setUp(() {
    api = _Api();
    session = Session(api, {'home': '/home/demo', 'defaultCwd': '/default'})
      ..project = {'path': '/project'}
      ..current = {'cwd': '~/work space'};
  });
  tearDown(() => session.dispose());

  Future<void> mount(
    WidgetTester tester, {
    bool visible = true,
    double width = 500,
    double? height,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            height: height,
            child: Offstage(
              offstage: !visible,
              child: TerminalPane(session: session, visible: visible),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Terminal terminal(WidgetTester tester) =>
      tester.widget<TerminalView>(find.byType(TerminalView)).terminal;

  testWidgets('switching sessions closes the old shell and drops scrollback', (
    tester,
  ) async {
    await mount(tester);
    final first = api.sockets.single;
    final previous = terminal(tester);
    first.incoming.add('first session');
    await tester.pump();
    expect(previous.buffer.getText(), contains('first session'));
    session.dispose();
    session = Session(api, {'defaultCwd': '/second'});
    await mount(tester);
    expect(api.paths.last, '/second');
    expect(first.readyState, WebSocket.closed);
    expect(terminal(tester).buffer.getText(), isNot(contains('first session')));
    previous.textInput('late');
    expect(api.sockets.last.input, isEmpty);
  });

  testWidgets(
    'write failure during resize does not throw or send stale input',
    (tester) async {
      await mount(tester);
      final socket = api.sockets.single..failWrite = true;
      await mount(tester, width: 340);
      expect(tester.takeException(), isNull);
      expect(socket.readyState, WebSocket.closed);
      terminal(tester).textInput('stale');
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(api.sockets, hasLength(2));
      expect(api.sockets.last.input, isEmpty);
    },
  );

  testWidgets('collapsed panel survives zero-height layout, then fits again', (
    tester,
  ) async {
    await mount(tester, height: 0, visible: false);
    expect(tester.takeException(), isNull);
    await mount(tester);
    final socket = api.sockets.single;
    await mount(tester, height: 30);
    expect(tester.takeException(), isNull);
    await mount(tester, height: 0, visible: false);
    expect(tester.takeException(), isNull);
    await mount(tester);
    expect(api.sockets.single, same(socket));
    expect(
      jsonDecode(socket.sent.last as String)['rows'],
      terminal(tester).viewHeight,
    );
  });

  testWidgets('desktop keyboard follows visible tab, including after hiding', (
    tester,
  ) async {
    await mount(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await mount(tester, visible: false);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await mount(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(api.sockets.single.input, ['\r', '\r']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'reconnect opens a fresh PTY, never replaying commands or stale input',
    (tester) async {
      await mount(tester);
      final first = api.sockets.single;
      final previous = terminal(tester);
      first.incoming.add('\x1b[?2004h');
      previous.textInput('before');
      await first.close();
      await tester.pump();
      expect(find.textContaining('重连'), findsWidgets);
      previous.textInput('during');
      expect(first.input, ['before']);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(api.sockets, hasLength(2));
      final next = api.sockets.last;
      previous.paste('late');
      expect(next.input, isEmpty);
      expect(jsonDecode(next.sent.first as String)['type'], 'resize');
      terminal(tester).paste('after');
      expect(next.input, ['after']);
      next.incoming.addError(const SocketException('lost'));
      await tester.pump();
      expect(next.readyState, WebSocket.closed);
      await mount(tester, visible: false);
      await tester.pump(const Duration(minutes: 1));
      expect(api.paths, hasLength(2));
      session.current = null;
      await mount(tester);
      expect(api.paths.last, '/project');
      expect(api.sockets, hasLength(3));
    },
  );

  testWidgets('failed handshake retries; a late socket closes after disposal', (
    tester,
  ) async {
    final handshake = api.pending = Completer<WebSocket>();
    await mount(tester);
    await mount(tester, visible: false);
    await mount(tester);
    expect(api.paths, hasLength(1));
    handshake.completeError(const HttpException('test failure'));
    await tester.pump();
    final retry = api.pending = Completer<WebSocket>();
    await tester.pump(const Duration(seconds: 1));
    expect(api.paths, hasLength(2));
    await tester.pumpWidget(const SizedBox());
    final socket = _Socket();
    retry.complete(socket);
    await tester.pump();
    expect(socket.readyState, WebSocket.closed);
    expect(socket.sent, isEmpty);
  });

  testWidgets('hidden pane keeps reading, loses focus and refits when shown', (
    tester,
  ) async {
    await mount(tester);
    final term = terminal(tester);
    final socket = api.sockets.single;
    final initial = socket.sent.length;
    await tester.tap(find.byType(TerminalView));
    await tester.pump(kDoubleTapTimeout);
    await mount(tester, visible: false, width: 320);
    expect(tester.testTextInput.hasAnyClients, isFalse);
    socket.incoming.add('hidden output');
    term.textInput('not user input');
    await tester.pump();
    expect(socket.sent, hasLength(initial));
    await mount(tester, width: 320);
    expect(api.sockets.single, same(socket));
    expect(terminal(tester), same(term));
    expect(term.buffer.getText(), contains('hidden output'));
    expect(jsonDecode(socket.sent.last as String)['cols'], term.viewWidth);
  });

  testWidgets(
    'large paste respects per-frame server limit and UTF-8 boundaries',
    (tester) async {
      await mount(tester);
      final text = 'a' * 999999 + '中文';
      terminal(tester).paste(text);
      final socket = api.sockets.single;
      expect(socket.input.join() == text, isTrue);
      expect(
        socket.sent.whereType<List<int>>().every((b) => b.length <= 1000000),
        isTrue,
      );
    },
  );

  testWidgets(
    'IME, hardware Ctrl and touch keys send only UTF-8 binary input',
    (tester) async {
      await mount(tester);
      final socket = api.sockets.single;
      await tester.tap(find.byType(TerminalView));
      await tester.pump(kDoubleTapTimeout);
      final prefix = tester.testTextInput.editingState!['text'] as String;
      tester.testTextInput.enterText('$prefix中文');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(socket.input, ['中文', '\x01', '\x03']);
      for (final name in ['Ctrl+C', 'Ctrl+D', 'Esc', 'Tab', '↑', 'Enter']) {
        await tester.ensureVisible(find.text(name));
        await tester.pump();
        await tester.tap(find.text(name));
        await tester.pump();
      }
      expect(socket.input.skip(3), [
        '\x03',
        '\x04',
        '\x1b',
        '\t',
        '\x1b[A',
        '\r',
      ]);
      expect(tester.testTextInput.hasAnyClients, isTrue);
    },
  );

  testWidgets('split ANSI and UTF-8 output update the screen, not stdin', (
    tester,
  ) async {
    await mount(tester);
    final socket = api.sockets.single;
    final bytes = utf8.encode('色\x1b[0m!');
    socket.incoming
      ..add('\x1b[3')
      ..add('1mR')
      ..add(bytes.sublist(0, 2))
      ..add(bytes.sublist(2));
    await tester.pump();
    final screen = terminal(tester).buffer;
    expect(screen.getText(), startsWith('R色!'));
    expect(
      screen.lines[0].getForeground(0),
      isNot(screen.lines[0].getForeground(3)),
    );
    expect(socket.sent.whereType<List<int>>(), isEmpty);
  });

  testWidgets('lazy PTY opens with thread cwd and resizes via text frames', (
    tester,
  ) async {
    await mount(tester, visible: false);
    expect(api.paths, isEmpty);
    await mount(tester);
    expect(api.paths, ['/home/demo/work space']);
    final socket = api.sockets.single;
    final size = jsonDecode(socket.sent.last as String);
    expect(size, {
      'type': 'resize',
      'cols': inInclusiveRange(20, 500),
      'rows': inInclusiveRange(5, 200),
    });
    await mount(tester, width: 160);
    expect(jsonDecode(socket.sent.last as String)['cols'], 20);
    expect(api.sockets, hasLength(1));
    await tester.pumpWidget(const SizedBox());
    expect(socket.readyState, WebSocket.closed);
  });
}
