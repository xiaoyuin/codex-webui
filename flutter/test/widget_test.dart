import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/main.dart';

import 'package:codex_webui/session.dart';
import 'package:codex_webui/workspace.dart';
import 'scenario.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'opening a hidden thread does not acknowledge it until it is visible at the bottom',
    (t) async {
      final api = Scenario();
      final s = Session(api, {});
      await s.load();
      await s.open(Scenario.other);
      expect(s.unread('b'), isTrue);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(s.unread('b'), isFalse);
      expect(
        api.log
            .where((e) => e.$1 == 'thread/readState/update')
            .single
            .$2['expectedRevision'],
        'r',
      );
      await t.pumpWidget(const SizedBox());
      s.dispose();
      await api.bus.close();
    },
  );
  for (final size in [
    const Size(390, 820),
    const Size(1440, 820),
    const Size(320, 600),
  ]) {
    testWidgets('parent draft and target survive child navigation $size', (
      t,
    ) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = Scenario();
      final s = Session(api, {
        'home': '/example',
        'defaultCwd': '/example/Orchard',
      });
      await s.load();
      await s.open(Scenario.main);
      await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
      await t.pumpAndSettle();
      expect(find.text('检查已完成。'), findsOneWidget);
      await t.enterText(find.byKey(const Key('draft')), '主会话草稿，不发送');
      await t.pump();
      await t.tap(find.byTooltip('子 Agent'));
      await t.pumpAndSettle();
      await t.tap(find.text('Lin').last);
      await t.pumpAndSettle();
      expect(find.text('已确认输入框与消息没有重叠。'), findsOneWidget);
      expect(find.byType(TextField).evaluate().length, lessThanOrEqualTo(1));
      expect(s.id, 'a');
      await t.tap(find.byTooltip('返回子 Agent 列表'));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('关闭面板'));
      await t.pumpAndSettle();
      expect(find.text('主会话草稿，不发送'), findsOneWidget);
      expect(api.log.any((e) => e.$1 == 'thread/resume'), false);
      t.view.viewInsets = FakeViewPadding(bottom: size.height * 0.4);
      await t.pumpAndSettle();
      expect(
        t.getBottomRight(find.byTooltip('发送')).dy,
        lessThanOrEqualTo(size.height * .6),
      );
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      expect(api.log.last.$1, 'turn/start');
      expect(api.log.last.$2['threadId'], 'a');
      await t.pumpWidget(const SizedBox());
      s.dispose();
      await api.bus.close();
    });
  }

  testWidgets('remote plaintext is rejected before login', (t) async {
    SharedPreferences.setMockInitialValues({});
    await t.pumpWidget(const MyApp());
    await t.pumpAndSettle();
    expect(find.text('连接 Codex'), findsOneWidget);
    await t.enterText(find.byType(TextField).first, 'http://example.org');
    await t.tap(find.text('连接'));
    await t.pumpAndSettle();
    expect(find.textContaining('HTTPS'), findsOneWidget);
  });
}
