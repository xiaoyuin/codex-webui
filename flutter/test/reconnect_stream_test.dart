import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart' show Session;
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

class _StreamingBridge extends Scenario implements Bridge {
  String? during;
  void Function()? onRead;
  bool missingHistory = false;

  @override
  Future<void> reconnect() async {}

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (during != null && params['threadId'] == 'a') {
      if (method == during) {
        notify('item/agentMessage/delta', {
          'threadId': 'a',
          'turnId': 'live',
          'itemId': 'message',
          'delta': 'streamed',
        });
        onRead?.call();
      }
      if (method == 'thread/read') {
        return {
          'thread': {
            'id': 'a',
            'status': 'active',
            'webReviewer': 'auto_review',
            'webLiveReview': {'turnId': 'live', 'reviewer': 'auto_review'},
          },
        };
      }
      if (method == 'thread/turns/list') {
        if (missingHistory) return {'data': []};
        return {
          'data': [
            {'id': 'live', 'status': 'inProgress', 'items': []},
          ],
        };
      }
    }
    return super.call(method, params);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _StreamingBridge api;
  late Session session;

  Future<void> disconnect() async {
    api = _StreamingBridge();
    session = Session(api, {});
    await session.open(Scenario.main);
    await session.send('start');
    api.notify('turn/started', {
      'threadId': 'a',
      'turn': {'id': 'live', 'status': 'inProgress'},
    });
    expect(session.ownsTurn, isTrue);
    api.bus.add({'type': 'offline'});
    expect(session.ownsTurn, isFalse);
  }

  Future<void> close() async {
    session.dispose();
    await api.bus.close();
  }

  group('streaming reconnect', () {
    setUp(disconnect);
    tearDown(close);

    for (final method in ['thread/read', 'thread/turns/list']) {
      test('delta during $method preserves steering and stop', () async {
        api.during = method;
        await session.reconnect();
        expect(session.error, isNull);
        final row = session.turns.singleWhere((t) => t['id'] == 'live');
        expect(row['items'].single['text'], 'streamed');
        expect(session.turn, 'live');
        expect(session.ownsTurn, isTrue);
        expect(session.access, 'guardian-approvals');
        api.notify('item/agentMessage/delta', {
          'threadId': 'a',
          'turnId': 'live',
          'itemId': 'message',
          'delta': ' more',
        });
        expect(session.turns.last['items'].single['text'], 'streamed more');
        await session.send('steer');
        expect(api.log.last.$1, 'turn/steer');
        expect(api.log.last.$2['expectedTurnId'], 'live');
        await session.stop();
        expect(api.log.last.$1, 'turn/interrupt');
        expect(api.log.last.$2, {'threadId': 'a', 'turnId': 'live'});
        expect(api.log.where((e) => e.$1 == 'turn/start'), hasLength(1));
      });
    }

    test('a newer review choice wins without losing ownership', () async {
      api.during = 'thread/read';
      api.onRead = () => api.bus.add({
        'type': 'host/reviewer/changed',
        'threadId': 'a',
        'reviewer': 'user',
      });
      await session.reconnect();
      expect(session.ownsTurn, isTrue);
      expect(session.access, 'default');
    });

    test('a replacement turn cannot inherit access or ownership', () async {
      api.during = 'thread/turns/list';
      api.onRead = () {
        api.notify('turn/completed', {
          'threadId': 'a',
          'turn': {'id': 'live', 'status': 'completed'},
        });
        api.notify('turn/started', {
          'threadId': 'a',
          'turn': {'id': 'replacement', 'status': 'inProgress'},
        });
      };
      await session.reconnect();
      expect(session.turn, 'replacement');
      expect(session.ownsTurn, isFalse);
      expect(session.access, 'default');
      await session.stop();
      expect(api.log.where((e) => e.$1 == 'turn/interrupt'), isEmpty);
    });

    test('a different thread reusing the turn ID stays read-only', () async {
      api.during = 'thread/turns/list';
      late Future<void> opened;
      api.onRead = () {
        opened = session.open(Scenario.other);
        api.notify('turn/started', {
          'threadId': 'b',
          'turn': {'id': 'live', 'status': 'inProgress'},
        });
      };
      await session.reconnect();
      await opened;
      expect(session.id, 'b');
      expect(session.turn, 'live');
      expect(session.ownsTurn, isFalse);
      expect(session.access, 'default');
    });
  });

  for (final method in ['host/thread/live', 'thread/turns/list']) {
    testWidgets('continuous output during $method confirms delayed ownership', (
      tester,
    ) async {
      await disconnect();
      try {
        api.during = 'thread/read';
        api.missingHistory = true;
        await session.reconnect();
        expect(session.ownsTurn, isFalse);
        api.missingHistory = false;
        api.during = method;
        await tester.pump(const Duration(seconds: 3));
        expect(session.ownsTurn, isTrue);
        expect(
          session.turns.last['items'].single['text'],
          startsWith('streamedstreamed'),
        );
        await session.stop();
        expect(api.log.last.$2, {'threadId': 'a', 'turnId': 'live'});
      } finally {
        await close();
      }
    });
  }
  testWidgets('a later poll can confirm the streamed turn', (tester) async {
    await disconnect();
    try {
      api.during = 'thread/read';
      api.missingHistory = true;
      await session.reconnect();
      expect(session.ownsTurn, isFalse);
      api.missingHistory = false;
      await tester.pump(const Duration(seconds: 3));
      expect(session.turn, 'live');
      expect(session.ownsTurn, isTrue);
    } finally {
      await close();
    }
  });
}
