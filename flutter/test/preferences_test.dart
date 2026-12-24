import 'dart:async';
import 'dart:typed_data';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/session.dart';
import 'scenario.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends Scenario implements WebApi {
  final reads = <(String, Map<String, String>)>[];
  final downloads = <String>[];
  Obj identity = {
    'type': 'chatgpt',
    'displayName': 'Test Member',
    'initials': 'TM',
    'planType': 'plus',
    'avatarUrl': 'https://invalid.example/avatar',
  };
  Obj limits = {
    'rateLimitsByLimitId': {
      'codex': {
        'secondary': {'windowDurationMins': 300, 'usedPercent': 71},
        'primary': {'windowDurationMins': 10080, 'usedPercent': 17.5},
      },
    },
    'rateLimits': {
      'primary': {'windowDurationMins': 300, 'usedPercent': 99},
    },
  };
  bool blocked = false;
  Completer<Obj>? pendingUsage;
  @override
  Future<Obj> getJson(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    reads.add((path, query));
    if (blocked) throw const FormatException('403 private fixture');
    return identity;
  }

  @override
  Future<Obj> postJson(String path, Obj body) => throw UnsupportedError(path);
  @override
  Future<Uint8List> download(String path, Map<String, String> query) async {
    downloads.add(path);
    throw const FormatException('unavailable');
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'account/rateLimits/read') {
      log.add((method, params));
      return pendingUsage == null ? limits : await pendingUsage!.future;
    }
    if (method == 'account/logout') {
      log.add((method, params));
      identity = {'type': 'unknown'};
      return {};
    }
    return super.call(method, params);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'footer uses public identity, codex remaining limits and ignores stale responses',
    (tester) async {
      final api = _Api();
      final session = Session(api, {});
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      var opened = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 240,
              child: AccountFooter(
                session: session,
                onSettings: () => opened = true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(api.reads.single.$1, '/api/account');
      expect(api.downloads, isEmpty);
      expect(find.text('29%'), findsOneWidget);
      expect(find.text('82.5%'), findsOneWidget);
      await tester.tap(find.text('Test Member'));
      expect(opened, true);
      api.pendingUsage = Completer<Obj>();
      api.notify('account/rateLimits/updated', {
        'rateLimits': {'limitId': 'codex'},
      });
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        api.log.where((r) => r.$1 == 'account/rateLimits/read'),
        hasLength(2),
      );
      api.identity = {'type': 'apiKey', 'displayName': 'API key'};
      api.notify('account/updated', {});
      await tester.pumpAndSettle();
      expect(api.reads.last.$2, {'refresh': '1'});
      api.pendingUsage!.complete(api.limits);
      await tester.pumpAndSettle();
      expect(find.text('Test Member'), findsNothing);
      expect(find.text('29%'), findsNothing);
      expect(find.text('API key'), findsOneWidget);
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    },
  );

  testWidgets(
    'resume refreshes quota, offline clears identity, reconnect fetches again',
    (tester) async {
      final api = _Api();
      final session = Session(api, {});
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AccountFooter(session: session, onSettings: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      api.limits = {
        'rateLimits': {
          'primary': {'windowDurationMins': 300, 'usedPercent': 13},
        },
      };
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pumpAndSettle();
      expect(find.text('87%'), findsOneWidget);
      api.bus.add({'type': 'offline'});
      await tester.pumpAndSettle();
      expect(find.text('Test Member'), findsNothing);
      expect(find.text('87%'), findsNothing);
      session.offline = false;
      session.emit();
      await tester.pumpAndSettle();
      expect(find.text('Test Member'), findsOneWidget);
      expect(find.text('87%'), findsOneWidget);
    },
  );

  testWidgets(
    'profile confirms host logout separately from disconnect and refreshes identity',
    (tester) async {
      final api = _Api()..identity['avatarUrl'] = '/api/account/avatar';
      final session = Session(api, {});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(prefs.dispose);
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      var disconnected = false;
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () => disconnected = true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Profile'));
      await tester.pumpAndSettle();
      expect(api.downloads, ['/api/account/avatar']);
      expect(find.text('TM'), findsOneWidget);
      expect(find.text('Plus plan'), findsOneWidget);
      await tester.tap(find.text('Log out'));
      await tester.pumpAndSettle();
      expect(api.log.any((r) => r.$1 == 'account/logout'), false);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(api.log.where((r) => r.$1 == 'account/logout'), hasLength(1));
      expect(api.reads.last.$2, {'refresh': '1'});
      expect(find.text('Test Member'), findsNothing);
      expect(disconnected, false);
      await tester.tap(find.text('Disconnect'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(disconnected, true);
    },
  );

  testWidgets(
    'mobile starts with searchable categories and returns to the list',
    (tester) async {
      final api = Scenario();
      final session = Session(api, {'home': '/example'})
        ..model = 'model-fixture';
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      addTearDown(prefs.dispose);
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      expect(find.text('Task notifications'), findsNothing);
      await tester.enterText(find.byType(TextField), 'notifications');
      await tester.pumpAndSettle();
      expect(find.text('Appearance'), findsNothing);
      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Task notifications'));
      await tester.pumpAndSettle();
      expect((await Preferences.load()).notifications, false);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.clear));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Configuration'));
      await tester.pumpAndSettle();
      expect(find.text('model-fixture'), findsOneWidget);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dark'));
      await tester.pumpAndSettle();
      expect(prefs.themeMode, ThemeMode.dark);
      await tester.tap(find.text('简体中文'));
      await tester.pumpAndSettle();
      expect(find.text('外观'), findsOneWidget);
      expect(prefs.language, 'zh');
    },
  );

  testWidgets(
    'landscape phone opens categories first and supports keyboard insets',
    (tester) async {
      final api = _Api();
      final session = Session(api, {});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      addTearDown(prefs.dispose);
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('General'), findsOneWidget);
      tester.view.viewInsets = const FakeViewPadding(bottom: 190);
      await tester.enterText(find.byType(TextField), 'usage');
      await tester.pumpAndSettle();
      expect(find.text('Usage'), findsOneWidget);
    },
  );

  testWidgets(
    'desktop access visibility requires confirmation without granting host permissions',
    (tester) async {
      final api = _Api();
      final session = Session(api, {});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      addTearDown(prefs.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Full access'));
      await tester.pumpAndSettle();
      expect(prefs.showFullAccess, false);
      await tester.tap(find.text('Full access'));
      await tester.pumpAndSettle();
      expect(prefs.showFullAccess, false);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(prefs.showFullAccess, true);
      expect(session.access, 'default');
      expect(api.log, isEmpty);
    },
  );

  testWidgets(
    'settings exposes help, WebUI shortcuts, integrations and live archives',
    (tester) async {
      final api = _Api();
      final session = Session(api, {});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      addTearDown(prefs.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final entry in {
        'Help': 'Codex documentation',
        'Keyboard shortcuts': 'New chat',
        'Plugins': 'Installed plugins',
        'Skills': 'Installed skills',
        'Browser': 'Browser access',
        'Computer use': 'Not configured',
        'Connections': 'Disconnect',
        'Cloud preferences': 'Diff view',
        'Cloud environments': 'Environments',
        'Code review': 'Review instructions',
        'Git': 'Git integration',
        'Hooks': 'Configured hooks',
        'Worktrees': 'Worktree behavior',
        'Archived chats': Scenario.main['name'] as String,
      }.entries) {
        await tester.enterText(find.byType(TextField), entry.key);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ListTile, entry.key).first);
        await tester.pumpAndSettle();
        expect(find.text(entry.value), findsOneWidget, reason: entry.key);
      }
      expect(api.log.single.$1, 'thread/list');
      expect(api.log.single.$2['archived'], true);
      await tester.tap(find.text(Scenario.main['name'] as String));
      await tester.pumpAndSettle();
      expect(find.text('检查已完成。'), findsOneWidget);
      expect(session.current, isNull);
      expect(api.log.skip(1).every((v) => v.$1 == 'thread/turns/list'), true);
    },
  );

  testWidgets(
    'usage respects localhost restrictions and can retry without exposing errors',
    (tester) async {
      final api = _Api()..blocked = true;
      final session = Session(api, {});
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      addTearDown(session.dispose);
      addTearDown(api.bus.close);
      addTearDown(prefs.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            session: session,
            prefs: prefs,
            disconnect: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Usage'));
      await tester.pumpAndSettle();
      expect(find.textContaining('localhost'), findsOneWidget);
      expect(find.textContaining('private fixture'), findsNothing);
      expect(api.log, isEmpty);
      api.blocked = false;
      api.limits = {
        'rateLimits': {
          'primary': {
            'windowDurationMins': 300,
            'usedPercent': 150,
            'resetsAt': 2000000000,
          },
          'secondary': {'windowDurationMins': 10080, 'usedPercent': -1},
        },
      };
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(find.text('5 hours · 0% remaining'), findsOneWidget);
      expect(find.text('Weekly · 100% remaining'), findsOneWidget);
      expect(find.textContaining('Resets'), findsOneWidget);
    },
  );

  test(
    'preferences notify and survive a reload without storing session data',
    () async {
      final prefs = await Preferences.load();
      var changes = 0;
      prefs.addListener(() => changes++);
      expect(prefs.themeMode, ThemeMode.system);
      expect(prefs.language, isIn(['zh', 'en']));
      final language = prefs.language == 'zh' ? 'en' : 'zh';
      await prefs.setLanguage(language);
      await prefs.setThemeMode(ThemeMode.dark);
      await prefs.setFontSize(18);
      await prefs.setNotifications(!prefs.notifications);
      await prefs.setSubmitOnEnter(!prefs.submitOnEnter);
      await prefs.setShowFullAccess(false);
      expect(changes, 6);
      final restored = await Preferences.load();
      expect(restored.language, language);
      expect(restored.themeMode, ThemeMode.dark);
      expect(restored.fontSize, 18);
      expect(restored.notifications, prefs.notifications);
      expect(restored.submitOnEnter, prefs.submitOnEnter);
      expect(restored.showFullAccess, false);
      await restored.setFontSize(10000);
      expect(restored.fontSize, 24);
      await restored.setFontSize(double.nan);
      expect(restored.fontSize.isFinite, true);
      expect((await SharedPreferences.getInstance()).getKeys(), hasLength(6));
    },
  );
}
