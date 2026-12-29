import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/session.dart' show Session;
import 'package:codex_webui/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scenario.dart';
import 'session_extra_test.dart' show Native;

class _Loopback extends HttpOverrides {}

void main() {
  late Native api;
  late Session s;
  final draft = find.byKey(const Key('draft'));
  const full = {
    ...Scenario.main,
    'webAccessMode': 'full-access',
    'webFullConfirmationRequired': true,
  };

  setUp(() {
    api = Native();
    s = Session(api, {});
  });
  tearDown(() async {
    s.dispose();
    await api.bus.close();
  });

  Future<void> compose(WidgetTester t) async {
    await s.open(Scenario.main);
    await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
    await t.enterText(draft, 'next task');
    await t.pump();
  }

  Future<void> tap(WidgetTester t, Finder button) async {
    await t.tap(button);
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
  }

  Future<void> openShield(WidgetTester t) async {
    await tap(t, find.byTooltip('完全访问'));
    await tap(t, find.widgetWithText(ListTile, '完全访问'));
  }

  Future<void> refreshAfterIdle() async {
    api.notify('thread/status/changed', {
      'threadId': 'a',
      'status': {'type': 'idle'},
    });
    await s.refresh();
    expect(s.externalTurn, isFalse);
  }

  void ownedTurn({bool expired = false}) {
    api.handlers['thread/read'] = (_) => {
      'thread': {
        ...full,
        'webFullConfirmationRequired': expired,
        'desktopQueueAvailable': true,
        'webLiveReview': {'turnId': 'owned', 'full': true},
      },
    };
    api.handlers['host/thread/live'] = (_) => {
      'active': true,
      'turn': {'id': 'owned'},
    };
  }

  testWidgets('WebUI owner steers the exact turn then shows Stop', (t) async {
    ownedTurn();
    await compose(t);
    try {
      expect(s.ownsTurn, isTrue);
      expect(s.needsFullConfirmation, isFalse);
      expect(find.text('下一轮'), findsNothing);
      await tap(t, find.byTooltip('追加指令'));
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.calls('turn/steer').single, {
        'threadId': 'a',
        'expectedTurnId': 'owned',
        'input': [
          {'type': 'text', 'text': 'next task'},
        ],
      });
      expect(find.text('next task'), findsNothing);
      await tap(t, find.byTooltip('停止'));
      expect(api.calls('turn/interrupt').single['turnId'], 'owned');
      expect(api.calls('host/access/confirm'), isEmpty);
      expect(api.calls('host/queue/add'), isEmpty);
      expect(api.calls('thread/resume'), isEmpty);
      expect(api.calls('turn/start'), isEmpty);
    } finally {
      s.fresh();
    }
  });

  testWidgets('pending approval blocks Steer by tap and Enter', (t) async {
    ownedTurn();
    api.handlers['host/pending'] = (_) => {
      'data': [
        {
          'id': 1,
          'method': 'item/commandExecution/requestApproval',
          'params': {'threadId': 'a', 'turnId': 'owned'},
        },
      ],
    };
    await compose(t);
    try {
      expect(s.pending, isNotEmpty);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(api.calls('turn/steer'), isEmpty);
      await tap(t, find.byTooltip('追加指令'));
      expect(api.calls('turn/steer'), isEmpty);
      expect(api.calls('host/queue/add'), isEmpty);
      expect(find.text('next task'), findsOneWidget);
    } finally {
      s.fresh();
    }
  });

  testWidgets('expired Steer cannot start a new turn before repaint', (
    t,
  ) async {
    ownedTurn();
    await compose(t);
    try {
      final steer = t.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.subdirectory_arrow_left),
      );
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'owned', 'status': 'completed'},
      });
      expect(s.turn, isNull);
      steer.onPressed!();
      await t.pump();
      expect(api.calls('thread/resume'), isEmpty);
      expect(api.calls('turn/start'), isEmpty);
      expect(api.calls('turn/steer'), isEmpty);
      expect(api.calls('host/queue/add'), isEmpty);
      expect(find.text('next task'), findsOneWidget);
    } finally {
      s.fresh();
    }
  });

  testWidgets(
    'expired full access keeps the Steer draft until shield approval',
    (t) async {
      ownedTurn();
      await compose(t);
      try {
        ownedTurn(expired: true);
        api.bus.add({
          'type': 'host/access/changed',
          'threadId': 'a',
          'turnId': 'owned',
          'mode': 'full-access',
          'webFullConfirmationRequired': true,
        });
        await t.pump();
        expect(s.needsFullConfirmation, isTrue);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await tap(t, find.byTooltip('追加指令'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.textContaining('盾牌'), findsOneWidget);
        expect(find.text('next task'), findsOneWidget);
        expect(api.calls('host/access/confirm'), isEmpty);
        expect(api.calls('turn/steer'), isEmpty);
        expect(api.calls('host/queue/add'), isEmpty);
        await tap(t, find.byIcon(Icons.shield_outlined));
        await tap(t, find.widgetWithText(ListTile, '完全访问'));
        expect(find.text('为此会话开启完全访问？'), findsOneWidget);
        await tap(t, find.text('取消'));
        expect(s.needsFullConfirmation, isTrue);
        expect(api.calls('host/access/confirm'), isEmpty);
        expect(find.text('next task'), findsOneWidget);
      } finally {
        s.fresh();
      }
    },
  );

  testWidgets('rejected Steer never falls back to the queue', (t) async {
    ownedTurn();
    api.handlers['turn/steer'] = (_) => throw Exception('thread_active_writer');
    await compose(t);
    try {
      await tap(t, find.byTooltip('追加指令'));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('next task'), findsOneWidget);
      expect(api.calls('turn/steer'), hasLength(1));
      expect(api.calls('thread/resume'), isEmpty);
      expect(api.calls('turn/start'), isEmpty);
      expect(api.calls('host/queue/add'), isEmpty);
    } finally {
      s.fresh();
    }
  });

  testWidgets('narrow external chat shows Queue; stale tap cannot send', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 600);
    addTearDown(t.view.reset);
    SharedPreferences.setMockInitialValues({'codex.ui.language': 'en'});
    final prefs = await Preferences.load();
    addTearDown(prefs.dispose);
    api.handlers['thread/read'] = (_) => {
      'thread': {
        ...Scenario.main,
        'desktopQueueAvailable': true,
        'webExternalActive': true,
      },
    };
    await s.open(Scenario.main);
    await t.pumpWidget(
      MaterialApp(
        home: Workspace(session: s, prefs: prefs),
      ),
    );
    try {
      await t.enterText(draft, 'next task');
      await t.pump();
      expect(find.byTooltip('Send'), findsNothing);
      expect(find.byTooltip('Steer'), findsNothing);
      final queue = t.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Queue'),
      );
      api.notify('thread/status/changed', {
        'threadId': 'a',
        'status': {'type': 'idle'},
      });
      expect(s.externalTurn, isFalse);
      queue.onPressed!();
      await t.pump();
      expect(find.byTooltip('Send'), findsOneWidget);
      expect(find.text('next task'), findsOneWidget);
      expect(api.calls('thread/resume'), isEmpty);
      expect(api.calls('host/queue/add'), isEmpty);
    } finally {
      s.fresh();
    }
  });

  testWidgets('resume conflict keeps the draft until an explicit next-turn tap', (
    t,
  ) async {
    api.handlers['thread/read'] = (_) => {
      'thread': {...Scenario.main, 'desktopQueueAvailable': true},
    };
    api.handlers['thread/resume'] = (_) =>
        throw Exception('-32600: thread a already has an active writer');
    api.handlers['host/queue/add'] = (p) => {
      'threadId': 'a',
      'status': 'queued',
      'queuedSubmissionId': 'q1',
      'clientUserMessageId': p['clientUserMessageId'],
    };
    await compose(t);
    try {
      await tap(t, find.byTooltip('发送'));
      expect(s.externalTurn, isTrue);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byTooltip('发送'), findsNothing);
      expect(find.byTooltip('追加指令'), findsNothing);
      expect(find.text('下一轮'), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(find.text('next task'), findsOneWidget);
      expect(api.calls('host/queue/add'), isEmpty);
      await tap(t, find.text('下一轮'));
      expect(find.byType(AlertDialog), findsNothing);
      expect(api.calls('turn/steer'), isEmpty);
      final p = api.calls('host/queue/add').single;
      final uuid = p['clientUserMessageId'];
      expect(
        uuid,
        matches(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      );
      expect(p, {
        'threadId': 'a',
        'text': 'next task',
        'accessMode': 'default',
        'confirmed': true,
        'clientUserMessageId': uuid,
      });
      expect(api.calls('thread/resume'), hasLength(1));
      expect(api.calls('turn/start'), isEmpty);
      expect(find.text('next task'), findsNothing);
      expect(find.textContaining('已排队'), findsOneWidget);
      expect(s.turn, isNull);
    } finally {
      s.fresh();
    }
  });

  testWidgets(
    'desktop live text can queue, not steer or stop; lower access targets next turn',
    (t) async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...full, 'desktopQueueAvailable': true},
      };
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'desktop'},
      };
      api.handlers['host/reviewer/set'] = (p) => {...p, 'status': 'saved'};
      api.handlers['host/queue/add'] = (p) => {
        ...p,
        'status': 'queued',
        'queuedSubmissionId': 'next',
      };
      await compose(t);
      try {
        expect(s.ownsTurn, isFalse);
        await s.stop();
        expect(find.byTooltip('追加指令'), findsNothing);
        await tap(t, find.byTooltip('完全访问'));
        await tap(t, find.text('自动审核'));
        expect(api.calls('host/reviewer/set').single, {
          'threadId': 'a',
          'turnId': null,
          'reviewer': 'auto_review',
        });
        expect(s.needsFullConfirmation, isFalse);
        expect(find.byTooltip('发送'), findsNothing);
        expect(find.text('下一轮'), findsOneWidget);
        await t.showKeyboard(draft);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await t.pump();
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('next task'), findsOneWidget);
        expect(api.calls('host/queue/add'), isEmpty);
        await tap(t, find.text('下一轮'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(
          api.calls('host/queue/add').single['accessMode'],
          'guardian-approvals',
        );
        expect(api.calls('host/access/confirm'), isEmpty);
        expect(api.calls('turn/steer'), isEmpty);
        expect(api.calls('turn/interrupt'), isEmpty);
        expect(api.calls('thread/resume'), isEmpty);
        expect(s.turn, 'desktop');
        expect(find.byTooltip('停止'), findsNothing);
      } finally {
        s.fresh();
      }
    },
  );

  testWidgets('polling marks external turns read-only until they finish', (
    t,
  ) async {
    await compose(t);
    try {
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'desktop'},
      };
      await t.pump(const Duration(milliseconds: 2400));
      expect(s.turn, 'desktop');
      expect(s.ownsTurn, isFalse);
      expect(s.externalTurn, isTrue);
      expect(find.byTooltip('追加指令'), findsNothing);
      expect(find.byTooltip('发送'), findsNothing);
      expect(find.text('下一轮'), findsNothing);
      expect(t.widget<TextField>(draft).decoration!.hintText, '其他客户端正在执行此轮');
      api.handlers['host/thread/live'] = (_) => {'active': false};
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'desktop', 'status': 'completed'},
        ],
      };
      await t.pump(const Duration(milliseconds: 800));
      expect(s.turn, isNull);
      expect(s.externalTurn, isFalse);
      expect(t.widget<TextField>(draft).decoration!.hintText, '继续提问…');
      await tap(t, find.byTooltip('发送'));
      expect(api.calls('turn/start'), hasLength(1));
      expect(api.calls('turn/steer'), isEmpty);
    } finally {
      s.fresh();
    }
  });

  test(
    'external metadata without history cannot resume; matched owner retains live controls',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...Scenario.main,
          'desktopQueueAvailable': true,
          'webExternalActive': true,
        },
      };
      await s.open(Scenario.main);
      var prompts = 0;
      await s.send(
        'please wait',
        confirmQueue: () async {
          prompts++;
          return false;
        },
      );
      expect(prompts, 1);
      expect(api.calls('thread/resume'), isEmpty);
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...Scenario.main,
          'desktopQueueAvailable': true,
          'webExternalActive': true,
          'webLiveReview': {'turnId': 'local', 'reviewer': 'user'},
        },
      };
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'local'},
      };
      await s.open(Scenario.main);
      await s.send(
        'more',
        confirmQueue: () async {
          prompts++;
          return false;
        },
      );
      await s.stop();
      expect(api.calls('turn/steer').single['expectedTurnId'], 'local');
      expect(api.calls('turn/interrupt').single['turnId'], 'local');
      expect(prompts, 1);
    },
  );

  testWidgets(
    'queue_not_submitted keeps the draft available for manual send after refresh',
    (t) async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...Scenario.main, 'desktopQueueAvailable': true},
      };
      api.handlers['thread/resume'] = (_) =>
          throw Exception('thread_active_writer');
      api.handlers['host/queue/add'] = (_) => throw RpcFailure({
        'code': 'queue_not_submitted',
        'error': 'Refresh before sending again',
      });
      await compose(t);
      try {
        await tap(t, find.byTooltip('发送'));
        await tap(t, find.text('下一轮'));
        expect(find.text('next task'), findsOneWidget);
        expect(find.textContaining('已排队'), findsNothing);
        expect(s.error, 'Refresh before sending again');
        api.handlers.remove('thread/resume');
        await refreshAfterIdle();
        await t.pump();
        expect(find.text('next task'), findsOneWidget);
        expect(api.calls('turn/start'), isEmpty);
        await tap(t, find.byTooltip('发送'));
        expect(api.calls('turn/start').single['input'], [
          {'type': 'text', 'text': 'next task'},
        ]);
        expect(api.calls('host/queue/add'), hasLength(1));
      } finally {
        s.fresh();
      }
    },
  );

  for (final problem in [
    'threadId',
    'status',
    'queuedSubmissionId',
    'clientUserMessageId',
    'timeout',
    'disconnect',
    'missing receipt',
    'unrelated RPC code',
  ]) {
    testWidgets(
      'ambiguous queue $problem keeps the draft and blocks blind retry',
      (t) async {
        api.handlers['thread/read'] = (_) => {
          'thread': {...Scenario.main, 'desktopQueueAvailable': true},
        };
        api.handlers['thread/resume'] = (_) =>
            throw Exception('thread_active_writer');
        api.handlers['host/queue/add'] = (p) {
          if (problem == 'timeout') throw TimeoutException('unknown');
          if (problem == 'disconnect') throw const SocketException('offline');
          if (problem == 'missing receipt') return {};
          if (problem == 'unrelated RPC code') {
            throw RpcFailure({
              'code': 'codex_error',
              'error': 'queue_not_submitted',
            });
          }
          return {
            ...p,
            'status': 'queued',
            'queuedSubmissionId': 'q',
            problem: ' ',
          };
        };
        await compose(t);
        try {
          await tap(t, find.byTooltip('发送'));
          await tap(t, find.text('下一轮'));
          expect(find.text('next task'), findsOneWidget);
          expect(find.textContaining('已排队'), findsNothing);
          expect(s.error, contains('核对'));
          await tap(t, find.text('下一轮'));
          expect(api.calls('host/queue/add'), hasLength(1));
          await refreshAfterIdle();
          await t.pump();
          await tap(t, find.byTooltip('发送'));
          expect(find.byType(AlertDialog), findsNothing);
          expect(api.calls('thread/resume'), hasLength(1));
          expect(api.calls('host/queue/add'), hasLength(1));
          expect(api.calls('turn/start'), isEmpty);
        } finally {
          s.fresh();
        }
      },
    );
  }

  test(
    'queue guards are rechecked after a prompt without switching to direct send',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...Scenario.main, 'desktopQueueAvailable': true},
      };
      api.handlers['thread/resume'] = (_) =>
          throw Exception('thread_active_writer');
      for (final invalidate in <void Function()>[
        () => s.loading = true,
        () => s.offline = true,
        () => s.current = {...Scenario.main, 'desktopQueueAvailable': false},
        () => api.bus.add({
          'type': 'host/access/changed',
          'threadId': 'a',
          'mode': 'full-access',
        }),
        s.fresh,
      ]) {
        await s.open(Scenario.main);
        await s.send(
          'hello',
          confirmQueue: () async {
            invalidate();
            return true;
          },
        );
        s.offline = false;
      }
      expect(api.calls('host/queue/add'), isEmpty);
      expect(api.calls('turn/start'), isEmpty);
    },
  );

  test(
    'only a definite resume conflict on a capable chat can offer text queueing',
    () async {
      var prompts = 0;
      Future<bool> confirm() async {
        prompts++;
        return false;
      }

      api.handlers['thread/read'] = (_) => {
        'thread': {...Scenario.main, 'desktopQueueAvailable': true},
      };
      await s.open(Scenario.main);
      for (final error in [
        TimeoutException('-32600 already has an active writer'),
        Exception('unknown'),
        Exception('-32600: invalid params'),
        Exception('thread-store conflict'),
      ]) {
        api.handlers['thread/resume'] = (_) => throw error;
        await expectLater(
          s.send('x', confirmQueue: confirm),
          throwsA(same(error)),
        );
      }
      final conflict = Exception('thread_active_writer');
      api.handlers['thread/resume'] = (_) => throw conflict;
      await expectLater(
        s.send('x', files: ['file'], confirmQueue: confirm),
        throwsA(same(conflict)),
      );
      await expectLater(
        s.send('x', images: ['image'], confirmQueue: confirm),
        throwsA(same(conflict)),
      );
      for (final text in ['/init', '!command']) {
        await expectLater(
          s.send(text, confirmQueue: confirm),
          throwsA(same(conflict)),
        );
      }
      api.handlers.remove('thread/resume');
      api.handlers['turn/start'] = (_) => throw conflict;
      await expectLater(
        s.send('x', confirmQueue: confirm),
        throwsA(same(conflict)),
      );
      api.handlers['thread/read'] = (_) => {'thread': Scenario.main};
      await s.open(Scenario.main);
      api.handlers['thread/resume'] = (_) => throw conflict;
      await expectLater(
        s.send('x', confirmQueue: confirm),
        throwsA(same(conflict)),
      );
      expect(prompts, 0);
      expect(api.calls('host/queue/add'), isEmpty);
    },
  );

  test(
    'an unambiguous active-writer message from an older bridge is recognized',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...Scenario.main, 'desktopQueueAvailable': true},
      };
      api.handlers['thread/resume'] = (_) =>
          throw Exception('thread a already has an active writer');
      await s.open(Scenario.main);
      var prompts = 0;
      await s.send(
        'hi',
        confirmQueue: () async {
          prompts++;
          return false;
        },
      );
      expect(prompts, 1);
      expect(api.calls('host/queue/add'), isEmpty);
    },
  );

  test(
    'bridge retains the correlated writer code even when the text is generic',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          if (request.uri.path != '/ws') {
            request.response.write(jsonEncode({'authenticated': true}));
            await request.response.close();
            return;
          }
          final ws = await WebSocketTransformer.upgrade(request);
          ws.add(jsonEncode({'type': 'bridge/status', 'status': 'connected'}));
          await for (final data in ws) {
            final message = jsonDecode(data);
            ws.add(
              jsonEncode({
                'type': 'rpc/error',
                'id': message['id'],
                'code': 'thread_active_writer',
                'error': 'Conflict',
              }),
            );
          }
        });
        final bridge = Bridge(endpoint('http://127.0.0.1:${server.port}'));
        addTearDown(bridge.close);
        await bridge.connect('');
        final session = Session(bridge, {})
          ..current = {...Scenario.main, 'desktopQueueAvailable': true};
        addTearDown(session.dispose);
        var prompts = 0;
        await session.send(
          'hi',
          confirmQueue: () async {
            prompts++;
            return false;
          },
        );
        expect(prompts, 1);
      }, _Loopback());
    },
  );

  test(
    'stale capability and unconfirmed full cannot queue or start a writer',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...full, 'desktopQueueAvailable': true},
      };
      await s.open(Scenario.main);
      var prompts = 0;
      Future<bool> confirm() async {
        prompts++;
        return true;
      }

      await expectLater(s.send('x', confirmQueue: confirm), throwsStateError);
      expect(api.calls('thread/resume'), isEmpty);
      api.handlers['host/reviewer/set'] = (p) => {...p, 'status': 'saved'};
      await s.setAccess('default');
      expect(s.current!['webFullConfirmationRequired'], isFalse);
      api.handlers['thread/read'] = (_) => {'thread': Scenario.main};
      await s.sync();
      api.handlers['thread/resume'] = (_) =>
          throw Exception('thread_active_writer');
      await expectLater(s.send('x', confirmQueue: confirm), throwsException);
      expect(prompts, 0);
      expect(api.calls('host/queue/add'), isEmpty);
    },
  );

  test('a fresh external owner revokes stale local controls', () async {
    await s.open(Scenario.main);
    await s.send('start');
    expect(s.ownsTurn, isTrue);
    api.handlers['thread/read'] = (_) => {
      'thread': {
        ...Scenario.main,
        'desktopQueueAvailable': true,
        'webExternalActive': true,
      },
    };
    api.handlers['host/thread/live'] = (_) => {
      'active': true,
      'turn': {'id': 'live'},
    };
    await s.sync();
    await s.stop();
    await s.send('more', confirmQueue: () async => false);
    expect(api.calls('turn/interrupt'), isEmpty);
    expect(api.calls('turn/steer'), isEmpty);
    expect(s.ownsTurn, isFalse);
  });

  test(
    'an external turn without history blocks compact and clears on idle',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...Scenario.main,
          'webExternalActive': true,
          'desktopQueueAvailable': true,
        },
      };
      await s.open(Scenario.main);
      await expectLater(
        s.send('/compact', confirmQueue: () async => true),
        throwsStateError,
      );
      expect(api.calls('host/queue/add'), isEmpty);
      expect(api.calls('thread/compact/start'), isEmpty);
      api.notify('thread/status/changed', {
        'threadId': 'a',
        'status': {'type': 'idle'},
      });
      expect(s.externalTurn, isFalse);
    },
  );

  testWidgets(
    'full confirmation from a reopened page cannot send to its replacement',
    (t) async {
      api.handlers['thread/read'] = (_) => {'thread': full};
      final held = Completer<Obj>();
      api.handlers['host/access/confirm'] = (_) => held.future;
      await compose(t);
      try {
        await openShield(t);
        await tap(t, find.text('开启完全访问'));
        api.handlers['thread/read'] = (_) => {
          'thread': {...full, 'webFullConfirmationRequired': false},
        };
        await s.open(Scenario.main);
        held.complete({
          'threadId': 'a',
          'mode': 'full-access',
          'status': 'saved',
        });
        await t.pump();
        expect(api.calls('thread/resume'), isEmpty);
        expect(find.text('next task'), findsOneWidget);
      } finally {
        s.fresh();
      }
    },
  );

  test(
    'file references remain drafts and completed desktop work releases the composer',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...Scenario.main,
          'webExternalActive': true,
          'desktopQueueAvailable': true,
        },
      };
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'desktop'},
      };
      await s.open(Scenario.main);
      var prompts = 0;
      await expectLater(
        s.send(
          'note\nAttached file: "/example/file"',
          confirmQueue: () async {
            prompts++;
            return false;
          },
        ),
        throwsStateError,
      );
      expect(prompts, 0);
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'desktop', 'status': 'completed'},
      });
      expect(s.externalTurn, isFalse);
      await s.send('now idle');
      expect(api.calls('turn/start'), hasLength(1));
    },
  );

  test(
    'a poll during compaction does not give stop control over an unrelated desktop turn',
    () async {
      await s.open(Scenario.main);
      await s.compact();
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'foreign'},
      };
      await s.refresh();
      await s.stop();
      expect(api.calls('turn/interrupt'), isEmpty);
    },
  );

  testWidgets(
    'full queue waits for explicit shield authorization and a matching receipt',
    (t) async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...full,
          'webExternalActive': true,
          'desktopQueueAvailable': true,
        },
      };
      api.handlers['host/access/confirm'] = (_) => {
        'threadId': 'wrong',
        'mode': 'full-access',
        'status': 'saved',
      };
      api.handlers['host/queue/add'] = (p) => {
        ...p,
        'queuedSubmissionId': 'q',
        'status': 'queued',
      };
      await compose(t);
      try {
        await tap(t, find.text('下一轮'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(find.textContaining('盾牌'), findsOneWidget);
        expect(api.calls('host/access/confirm'), isEmpty);
        expect(api.calls('host/queue/add'), isEmpty);
        expect(find.text('next task'), findsOneWidget);
        await tap(t, find.byTooltip('完全访问'));
        await tap(t, find.widgetWithText(ListTile, '完全访问'));
        await tap(t, find.text('开启完全访问'));
        expect(api.calls('host/queue/add'), isEmpty);
        expect(find.text('next task'), findsOneWidget);
        expect(s.needsFullConfirmation, isTrue);
        api.handlers['host/access/confirm'] = (_) => {
          'threadId': 'a',
          'mode': 'full-access',
          'status': 'deferred',
        };
        await tap(t, find.byTooltip('完全访问'));
        await tap(t, find.widgetWithText(ListTile, '完全访问'));
        await tap(t, find.text('开启完全访问'));
        expect(s.needsFullConfirmation, isFalse);
        expect(api.calls('host/queue/add'), isEmpty);
        await tap(t, find.text('下一轮'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(api.calls('host/queue/add').single['accessMode'], 'full-access');
        expect(api.calls('thread/resume'), isEmpty);
        expect(api.calls('turn/start'), isEmpty);
      } finally {
        s.fresh();
      }
    },
  );

  testWidgets(
    'native full is visible but only explicit approval allows remote sends',
    (t) async {
      api.handlers['thread/read'] = (_) => {'thread': full};
      api.handlers['host/access/confirm'] = (p) => {
        'threadId': p['threadId'],
        'mode': 'full-access',
        'status': 'saved',
      };
      api.handlers['thread/resume'] = (_) => {
        'thread': Scenario.main,
        'mode': 'full-access',
      };
      await compose(t);
      try {
        expect(find.byTooltip('完全访问'), findsOneWidget);
        expect(api.calls('host/access/confirm'), isEmpty);
        await tap(t, find.byTooltip('发送'));
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        expect(find.byType(AlertDialog), findsNothing);
        expect(api.calls('host/access/confirm'), isEmpty);
        expect(find.text('next task'), findsOneWidget);
        await openShield(t);
        expect(find.text('为此会话开启完全访问？'), findsOneWidget);
        expect(api.calls('thread/resume'), isEmpty);
        await tap(t, find.text('取消'));
        expect(find.text('next task'), findsOneWidget);
        expect(api.calls('host/access/confirm'), isEmpty);
        await expectLater(s.send('bypass'), throwsStateError);
        await openShield(t);
        await tap(t, find.text('开启完全访问'));
        expect(api.calls('host/access/confirm').single, {
          'threadId': 'a',
          'confirmed': true,
        });
        expect(api.calls('turn/start'), isEmpty);
        await tap(t, find.byTooltip('发送'));
        expect(find.byType(AlertDialog), findsNothing);
        expect(api.calls('turn/start').single['accessMode'], 'full-access');
        await s.send('follow-up');
        expect(api.calls('turn/steer'), hasLength(1));
        expect(api.calls('host/access/confirm'), hasLength(1));
      } finally {
        s.fresh();
      }
    },
  );

  for (final next in ['default', 'guardian-approvals']) {
    test(
      'explicit $next wins over sync started during reviewer selection',
      () async {
        api.handlers['thread/read'] = (_) => {'thread': full};
        await s.open(Scenario.main);
        final choice = Completer<Obj>(), read = Completer<Obj>();
        api.handlers['host/reviewer/set'] = (_) => choice.future;
        final change = s.setAccess(next);
        final started = Completer<void>();
        api.handlers['thread/read'] = (_) {
          started.complete();
          return read.future;
        };
        final sync = s.sync();
        await started.future;
        choice.complete({
          ...api.calls('host/reviewer/set').single,
          'status': 'saved',
        });
        await change;
        read.complete({'thread': full});
        await sync;
        expect(s.access, next);
        expect(s.needsFullConfirmation, isFalse);
        expect(api.calls('host/access/confirm'), isEmpty);
      },
    );
  }

  test(
    'selected native mode beats stale reviewer; obsolete turn events cannot elevate',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          ...Scenario.main,
          'webAccessMode': 'guardian-approvals',
          'webReviewer': 'user',
        },
      };
      await s.open(Scenario.main);
      expect(s.access, 'guardian-approvals');
      api.bus.add({
        'type': 'host/access/changed',
        'threadId': 'a',
        'turnId': 'obsolete',
        'mode': 'full-access',
      });
      expect(s.access, 'guardian-approvals');
      api.bus.add({
        'type': 'host/access/changed',
        'threadId': 'a',
        'mode': 'full-access',
        'webFullConfirmationRequired': true,
      });
      expect(s.needsFullConfirmation, isTrue);
      await expectLater(s.send('must confirm'), throwsStateError);
      expect(api.calls('thread/resume'), isEmpty);
    },
  );

  testWidgets('a choice changed during the full prompt cannot be overwritten', (
    t,
  ) async {
    api.handlers['thread/read'] = (_) => {'thread': full};
    await compose(t);
    try {
      await openShield(t);
      api.bus.add({
        'type': 'host/reviewer/changed',
        'threadId': 'a',
        'reviewer': 'user',
      });
      await tap(t, find.text('开启完全访问'));
      expect(s.access, 'default');
      expect(api.calls('host/access/confirm'), isEmpty);
      expect(api.calls('thread/resume'), isEmpty);
      expect(find.text('next task'), findsOneWidget);
    } finally {
      s.fresh();
    }
  });
}
