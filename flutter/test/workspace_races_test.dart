import 'dart:async';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scenario.dart';

class _DelayedDelete extends Scenario implements Bridge {
  final deletion = Completer<Obj>();
  @override
  final base = Uri.parse('https://workspace.example');

  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (method != 'thread/delete') return super.call(method, params);
    log.add((method, params));
    return deletion.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Paged extends _DelayedDelete {
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'thread/list') {
      if (params['cursor'] == 'next') {
        return {
          'data': [Scenario.other],
        };
      }
      return {
        'data': [Scenario.main],
        'nextCursor': 'next',
      };
    }
    return super.call(method, params);
  }
}

void main() {
  final draft = find.byKey(const Key('draft'));

  Future<Session> start(WidgetTester t, Scenario api) async {
    t.view.physicalSize = const Size(1440, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final session = Session(api, {});
    await session.load();
    await session.open(Scenario.main);
    session.project = Scenario.project;
    await t.pumpWidget(MaterialApp(home: Workspace(session: session)));
    await t.pumpAndSettle();
    return session;
  }

  Future<void> finish(WidgetTester t, Session session) async {
    await t.pumpWidget(const SizedBox());
    session.dispose();
    await (session.api as Scenario).bus.close();
  }

  testWidgets(
    'restore saved older chat outside visible page without a writer',
    (t) async {
      final api = _Paged();
      SharedPreferences.setMockInitialValues({
        'thread:${api.base.origin}': 'b',
      });
      final s = Session(api, {});
      await s.load();
      expect(s.threads.map((t) => t['id']), ['a']);
      await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
      await t.pumpAndSettle();
      expect(s.id, 'b');
      expect(s.threads.map((t) => t['id']), contains('b'));
      expect(api.log.any((e) => e.$1 == 'thread/resume'), false);
      await finish(t, s);
    },
  );
  testWidgets(
    'reopening a pending deletion cannot leak its draft into new chat',
    (t) async {
      final api = _DelayedDelete();
      final key = 'thread:${api.base.origin}';
      SharedPreferences.setMockInitialValues({key: 'a'});
      final prefs = await SharedPreferences.getInstance();
      final s = await start(t, api);
      await t.enterText(draft, 'only A');
      await t.pump();
      await t.longPress(find.text('核对发布清单').first);
      await t.pumpAndSettle();
      await t.tap(find.text('删除'));
      await t.pumpAndSettle();
      await t.tap(find.text('核对发布清单').first);
      await t.pumpAndSettle();
      api.deletion.complete({});
      await t.pumpAndSettle();
      expect(s.id, isNull);
      expect(t.widget<TextField>(draft).controller!.text, isEmpty);
      expect(prefs.getString(key), isNull);
      await finish(t, s);
    },
  );
  for (final (destination, id) in [('检查项目布局', 'b'), ('新对话', null)]) {
    testWidgets('late deletion preserves input after choosing $destination', (
      t,
    ) async {
      final api = _DelayedDelete();
      final key = 'thread:${api.base.origin}';
      SharedPreferences.setMockInitialValues({key: 'a'});
      final prefs = await SharedPreferences.getInstance();
      final session = await start(t, api);
      await t.longPress(find.text('核对发布清单').first);
      await t.pumpAndSettle();
      await t.tap(find.text('删除'));
      await t.pumpAndSettle();
      expect(api.log.where((e) => e.$1 == 'thread/delete').single.$2, {
        'threadId': 'a',
      });
      await t.tap(find.text(destination));
      await t.pumpAndSettle();
      expect(session.id, id);
      expect(prefs.getString(key), id);
      await t.enterText(draft, 'keep this draft');
      await t.pump();
      api.deletion.complete({});
      await t.pumpAndSettle();
      expect(find.text('核对发布清单'), findsNothing);
      expect(session.id, id);
      expect(prefs.getString(key), id);
      expect(t.widget<TextField>(draft).controller!.text, 'keep this draft');
      await finish(t, session);
    });
  }

  testWidgets('IME and Shift+Enter leave completion to the editor', (t) async {
    final api = Scenario();
    final session = await start(t, api);
    await t.showKeyboard(draft);
    t.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/ini',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 1, end: 4),
      ),
    );
    await t.pump();
    final suggestion = find.byKey(const Key('mention:init'));
    expect(suggestion, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(suggestion, findsOneWidget);
    await t.enterText(draft, '/in');
    await t.pump();
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pump();
    expect(suggestion, findsOneWidget);
    expect(api.log.map((e) => e.$1), isNot(contains('turn/start')));
    await t.enterText(draft, 'plain draft');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(api.log.where((e) => e.$1 == 'turn/start'), hasLength(1));
    await finish(t, session);
  });

  for (final (partial, id, accepted) in [
    ('/ini', 'init', '/init '),
    ('check @检查', 'b', 'check @检查项目布局 '),
  ]) {
    testWidgets('desktop Enter accepts $partial without sending', (t) async {
      final api = Scenario();
      final session = await start(t, api);
      await t.enterText(draft, partial);
      await t.pumpAndSettle();
      final suggestion = find.byKey(Key('mention:$id'));
      expect(t.widget<ListTile>(suggestion).selected, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(api.log.map((e) => e.$1), isNot(contains('turn/start')));
      expect(t.widget<TextField>(draft).controller!.text, accepted);
      expect(suggestion, findsNothing);
      await finish(t, session);
    });
  }
}
