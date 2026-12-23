import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/session.dart';
import 'scenario.dart';

void main() {
  late Scenario api;
  late Session s;
  setUp(() async {
    api = Scenario();
    s = Session(api, {'home': '/example', 'defaultCwd': '/example/Orchard'});
    await s.load();
  });
  test(
    'stale events cannot replace an active turn or steal its stop button',
    () async {
      await s.open(Scenario.main);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'current'},
      });
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'old', 'status': 'failed'},
      });
      expect(s.turn, 'current');
      expect(s.running.contains('a'), true);
      expect(s.failures.contains('a'), false);
    },
  );
  test('an invalid compact cannot silently consume the draft', () async {
    await expectLater(s.send('/compact'), throwsA(isA<StateError>()));
    expect(api.log.any((e) => e.$1 == 'thread/compact/start'), false);
  });
  test(
    'per-thread access changes are scoped and never carried to a new thread',
    () async {
      await s.open(Scenario.main);
      api.bus.add({
        'type': 'host/access/changed',
        'threadId': 'b',
        'mode': 'full-access',
      });
      expect(s.access, 'default');
      api.bus.add({
        'type': 'host/access/changed',
        'threadId': 'a',
        'mode': 'full-access',
      });
      expect(s.access, 'full-access');
      s.fresh();
      expect(s.access, 'default');
    },
  );
  tearDown(() {
    s.dispose();
    api.bus.close();
  });
  test(
    'history reads past compaction without a writer and keeps project identity',
    () async {
      await s.open(Scenario.main);
      expect(s.turns.map((e) => e['id']), ['t', 'compact']);
      expect(s.effort, 'high');
      expect(s.unread('b'), true);
      expect(s.unread('a'), false);
      expect(api.log.any((e) => e.$1 == 'thread/resume'), false);
    },
  );
  test('stale navigation cannot replace the new active conversation', () async {
    api.hold = Completer();
    final first = s.open(Scenario.main);
    await Future<void>.delayed(Duration.zero);
    await s.open(Scenario.other);
    api.hold!.complete({'data': []});
    await first;
    expect(s.id, 'b');
    expect(s.turns, isNotEmpty);
  });
  test(
    'resume only for sending, stream by turn and interrupt the current turn',
    () async {
      await s.open(Scenario.main);
      await s.send('hello');
      expect(api.log.where((e) => e.$1 == 'thread/resume').length, 1);
      void event(String thread) => api.notify('turn/started', {
        'threadId': thread,
        'turn': {'id': 'live', 'status': 'inProgress'},
      });
      event('a');
      api.notify('item/agentMessage/delta', {
        'threadId': 'c',
        'turnId': 'live',
        'itemId': 'x',
        'delta': 'foreign',
      });
      api.notify('item/agentMessage/delta', {
        'threadId': 'a',
        'turnId': 'live',
        'itemId': 'x',
        'delta': 'answer',
      });
      expect(s.turns.toString(), contains('answer'));
      expect(s.turns.toString(), isNot(contains('foreign')));
      await s.stop();
      expect(api.log.last.$1, 'turn/interrupt');
      expect(api.log.last.$2, {'threadId': 'a', 'turnId': 'live'});
    },
  );
  test('uncertain send never replays on refresh', () async {
    await s.open(Scenario.main);
    api.failSend = true;
    await expectLater(s.send('once'), throwsA(isA<TimeoutException>()));
    await s.load();
    expect(api.log.where((e) => e.$1 == 'turn/start').length, 1);
  });
  test(
    'new standalone conversation uses home; steer is not a second start',
    () async {
      s.project = null;
      await s.send('start');
      expect(
        api.log.firstWhere((e) => e.$1 == 'thread/start').$2['cwd'],
        '/example',
      );
      api.notify('turn/started', {
        'threadId': 'new',
        'turn': {'id': 'live'},
      });
      await s.send('more');
      expect(api.log.last.$1, 'turn/steer');
      expect(api.log.last.$2['expectedTurnId'], 'live');
    },
  );
}
