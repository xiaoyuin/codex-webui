import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/workspace.dart';
import 'package:codex_webui/session.dart';
import 'scenario.dart';
import 'package:codex_webui/preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'changing language affects navigation and composer, never thread text',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      final api = Scenario();
      final s = Session(api, {});
      await s.load();
      await s.open(Scenario.main);
      await t.pumpWidget(
        MaterialApp(
          home: Workspace(session: s, prefs: prefs),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('New chat'), findsOneWidget);
      expect(find.byTooltip('Send'), findsOneWidget);
      expect(find.text('检查已完成。'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      s.dispose();
      prefs.dispose();
      await api.bus.close();
    },
  );
  testWidgets(
    'mobile overlay hides parent semantics and archive input stays read only',
    (t) async {
      t.view.physicalSize = const Size(390, 820);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = Scenario();
      final s = Session(api, {});
      await s.load();
      await s.open({...Scenario.main, 'archived': true});
      await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(find.byKey(const Key('draft'))).readOnly,
        true,
      );
      await t.tap(find.byTooltip('子 Agent'));
      await t.pumpAndSettle();
      expect(
        find
            .byType(ExcludeFocus)
            .evaluate()
            .any(
              (e) =>
                  (e.widget as ExcludeFocus).excluding &&
                  find
                      .descendant(
                        of: find.byWidget(e.widget),
                        matching: find.byKey(const Key('draft')),
                      )
                      .evaluate()
                      .isNotEmpty,
            ),
        true,
      );
      await t.pumpWidget(const SizedBox());
      s.dispose();
      await api.bus.close();
    },
  );
  late Session session;
  Future<void> finish(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    session.dispose();
    await (session.api as Scenario).bus.close();
  }

  Future<Scenario> start(WidgetTester t) async {
    final api = Scenario();
    final s = session = Session(api, {'home': '/example'});
    await s.load();
    await s.open(Scenario.main);
    await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
    await t.pumpAndSettle();
    return api;
  }

  testWidgets('slash menu, mention and removal retain draft without sending', (
    t,
  ) async {
    final api = await start(t);
    final draft = find.byKey(const Key('draft'));
    await t.enterText(draft, '/co');
    await t.pumpAndSettle();
    expect(find.text('/compact'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(find.text('/compact'), findsNothing);
    await t.enterText(draft, '核对 @检查');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('mention:b')));
    await t.pumpAndSettle();
    expect(find.byType(InputChip), findsOneWidget);
    expect(t.widget<TextField>(draft).controller!.text, contains('@检查项目布局'));
    await t.tap(find.byTooltip('移除引用'));
    await t.pumpAndSettle();
    expect(find.byType(InputChip), findsNothing);
    expect(api.log.any((e) => e.$1 == 'turn/start'), false);
    await finish(t);
  });
  testWidgets(
    'launcher navigates all tools, Ctrl J closes and Ctrl K starts standalone',
    (t) async {
      await start(t);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      for (final tool in [
        'Review',
        'Terminal',
        'Browser',
        'Files',
        'Subagents',
      ]) {
        expect(find.text(tool), findsWidgets);
      }
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.text('Browser'), findsNothing);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(find.text('不在项目中'), findsOneWidget);
      await finish(t);
    },
  );
  testWidgets('stop and steer take turns sharing the submit control', (
    t,
  ) async {
    final api = await start(t);
    await session.send('begin');
    api.notify('turn/started', {
      'threadId': 'a',
      'turn': {'id': 'live'},
    });
    await t.pump();
    expect(find.byTooltip('停止'), findsOneWidget);
    expect(find.byTooltip('追加指令'), findsNothing);
    await t.enterText(find.byKey(const Key('draft')), 'more');
    await t.pump();
    expect(find.byTooltip('追加指令'), findsOneWidget);
    expect(find.byTooltip('停止'), findsNothing);
    await t.tap(find.byTooltip('追加指令'));
    await t.pump();
    expect(
      api.log.where((e) => e.$1 == 'turn/steer').single.$2['expectedTurnId'],
      'live',
    );
    await finish(t);
  });
}
