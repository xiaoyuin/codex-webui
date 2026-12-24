import 'dart:async';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:flutter_test/flutter_test.dart' hide group;
import 'scenario.dart';

class Native extends Scenario {
  final handlers = <String, FutureOr<Obj> Function(Obj)>{};
  List<Obj> calls(String method) => [
    for (final e in log)
      if (e.$1 == method) e.$2,
  ];
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    final f = handlers[method];
    if (f == null) return super.call(method, params);
    log.add((method, params));
    return f(params);
  }
}

class ReconnectDouble extends Native implements Bridge {
  int attempts = 0;
  Completer<void> ready = Completer<void>();
  @override
  Future<void> reconnect() {
    attempts++;
    return ready.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Native api;
  late Session s;
  setUp(() {
    api = Native();
    s = Session(api, {'home': '/example'});
  });
  tearDown(() async {
    s.dispose();
    await api.bus.close();
  });
  test('resume follows native model without writing stale defaults', () async {
    api.handlers['thread/resume'] = (_) => {
      'thread': Scenario.main,
      'model': 'new-model',
      'reasoningEffort': 'low',
    };
    await s.open(Scenario.main);
    await s.send('once');
    expect(s.model, 'new-model');
    expect(s.effort, 'low');
    final body = api.calls('turn/start').single;
    expect(body.containsKey('model'), false);
    expect(body.containsKey('effort'), false);
  });
  test('selectModel overrides only this conversation', () async {
    await s.open(Scenario.main);
    s.selectModel('chosen', 'medium');
    await s.send('one');
    expect(api.calls('turn/start').single, containsPair('model', 'chosen'));
    expect(api.calls('turn/start').single['effort'], 'medium');
    await s.open(Scenario.other);
    expect(s.model, isNull);
    expect(s.effort, isNull);
  });
  test(
    'native archive search is cursor bounded, isolated and read only',
    () async {
      await s.load();
      api.handlers['thread/list'] = (p) => {
        'data': [
          {'id': p['cursor'] ?? 'first'},
        ],
        'nextCursor': 'older',
      };
      final result = await s.searchThreads('  hello  ', archived: true);
      expect(result.map((t) => t['id']), ['first', 'older']);
      expect(
        api.calls('thread/list').last,
        containsPair('searchTerm', 'hello'),
      );
      expect(api.calls('thread/list').last['archived'], true);
      expect(s.threads.first, Scenario.main);
      api.handlers['thread/read'] = (_) => {
        'thread': {'id': 'first'},
      };
      await s.open(result.first);
      await expectLater(s.send('no'), throwsStateError);
      await expectLater(s.compact(), throwsStateError);
      await expectLater(s.setAccess('full-access'), throwsStateError);
      expect(api.calls('thread/resume'), isEmpty);
      expect(api.calls('host/access/confirm'), isEmpty);
      expect(api.calls('thread/compact/start'), isEmpty);
    },
  );
  test(
    'delete only an idle root; successful removal clears selection and badges',
    () async {
      await s.load();
      await s.open(Scenario.other);
      api.handlers['thread/delete'] = (_) => {};
      await expectLater(s.deleteThread(Scenario.child), throwsStateError);
      await expectLater(
        s.deleteThread({
          'id': 'a',
          'status': {'type': 'active'},
        }),
        throwsStateError,
      );
      await s.deleteThread(Scenario.other);
      expect(api.calls('thread/delete').single, {'threadId': 'b'});
      expect(s.id, isNull);
      expect(s.threads, [Scenario.main]);
      expect(s.unread('b'), false);
    },
  );
  test(
    'create project uses native idempotency key and keeps original project for start',
    () async {
      api.handlers['host/project/create'] = (_) => Scenario.project;
      final created = await s.createProject(' Orchard ');
      final args = api.calls('host/project/create').single;
      expect(args['name'], 'Orchard');
      expect(
        args['key'],
        matches(
          RegExp(
            r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
          ),
        ),
      );
      expect(s.projects.single, created);
      s.project = created;
      await s.send('start');
      expect(api.calls('thread/start').single['selectedProjectId'], 'p');
      expect(group(s.current!), 'p');
      expect(group({'workspaceKind': 'projectless', 'projectId': 'p'}), isNull);
    },
  );
  test(
    'thread paging includes distant unread and failed; refresh retains depth',
    () async {
      api.handlers['thread/list'] = (p) => p['cursor'] == null
          ? {
              'data': [Scenario.main],
              'nextCursor': '2',
            }
          : {
              'data': [
                Scenario.other,
                {
                  'id': 'lost',
                  'status': {'type': 'systemError'},
                },
                {'id': 'plain'},
              ],
              'readStates': {
                'b': {
                  'revision': 'b1',
                  'firstUnread': {'turnId': 't'},
                },
              },
              'nextCursor': '2',
            };
      await s.load();
      expect(s.unread('b'), true);
      expect(s.failures, contains('lost'));
      expect(s.threads.map((t) => t['id']), ['a', 'b', 'lost']);
      expect(s.cursor, '2');
      await s.load(more: true);
      expect(s.cursor, isNull);
      await s.load();
      expect(s.threads.last['id'], 'plain');
    },
  );
  test(
    'read-state notifications outrank in-flight lists; repaint required before ack',
    () async {
      await s.load();
      await s.open(Scenario.other);
      final late = Completer<Obj>();
      api.handlers['thread/list'] = (_) => late.future;
      final load = s.load();
      api.notify('thread/readState/changed', {
        'threadId': 'b',
        'readState': {
          'revision': 'fresh',
          'firstUnread': {'turnId': 't'},
        },
      });
      late.complete({
        'data': [Scenario.other],
        'readStates': {
          'b': {'revision': 'old', 'firstUnread': null},
        },
      });
      await load;
      expect(s.receipts['b']!['revision'], 'fresh');
      await s.acknowledge();
      expect(api.calls('thread/readState/update'), isEmpty);
      await s.refresh();
      await s.acknowledge();
      expect(
        api.calls('thread/readState/update').single['expectedRevision'],
        'fresh',
      );
    },
  );
  testWidgets(
    'poll live external work without writer, then reconcile missed completion',
    (tester) async {
      final session = Session(api, {});
      var live = true;
      api.handlers['host/thread/live'] = (_) => {
        'active': live,
        if (live)
          'turn': {
            'id': 'foreign',
            'status': 'inProgress',
            'items': [
              {'id': 'x', 'type': 'agentMessage', 'text': 'live answer'},
            ],
          },
      };
      await session.open(Scenario.other);
      try {
        expect(session.turn, 'foreign');
        expect(session.turns.last['items'].toString(), contains('live answer'));
        await session.stop();
        await expectLater(session.send('steer'), throwsStateError);
        expect(api.calls('turn/interrupt'), isEmpty);
        expect(api.calls('turn/steer'), isEmpty);
        expect(api.calls('thread/resume'), isEmpty);
        live = false;
        api.handlers['thread/turns/list'] = (_) => {
          'data': [
            {'id': 'foreign', 'status': 'failed'},
          ],
        };
        await tester.pump(const Duration(seconds: 1));
        expect(session.turn, isNull);
        expect(session.failures, contains('b'));
      } finally {
        session.dispose();
      }
    },
  );
  test(
    'disconnect invalidates a late resume and all observed approvals',
    () async {
      await s.open(Scenario.main);
      final held = Completer<Obj>();
      api.handlers['thread/resume'] = (_) => held.future;
      final sending = s.send('once');
      api.bus.add({'type': 'offline'});
      held.complete({'thread': Scenario.main});
      await expectLater(sending, throwsStateError);
      expect(s.sending, false);
      expect(api.calls('turn/start'), isEmpty);
      await s.sync();
      expect(api.calls('thread/resume'), hasLength(1));
      expect(api.calls('turn/start'), isEmpty);
    },
  );
  test(
    'turn ownership requires the exact id and thread; stale deltas cannot steal it',
    () async {
      await s.open(Scenario.main);
      api.notify('turn/completed', {
        'threadId': 'b',
        'turn': {'id': 'live', 'status': 'completed'},
      });
      await s.send('start');
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'stale'},
      });
      api.notify('item/agentMessage/delta', {
        'threadId': 'a',
        'turnId': 'stale',
        'itemId': 'x',
        'delta': 'wrong',
      });
      expect(s.turn, 'live');
      expect(s.turns.toString(), isNot(contains('wrong')));
      await s.stop();
      expect(api.calls('turn/interrupt').single['turnId'], 'live');
      api.notify('error', {
        'threadId': 'a',
        'turnId': 'live',
        'willRetry': true,
      });
      expect(s.retry, isNotNull);
      api.notify('item/agentMessage/delta', {
        'threadId': 'a',
        'turnId': 'live',
        'itemId': 'y',
        'delta': 'ok',
      });
      expect(s.retry, isNull);
      api.notify('error', {
        'threadId': 'a',
        'turnId': 'live',
        'willRetry': false,
        'error': {'message': 'failed'},
      });
      expect(s.failures, contains('a'));
      expect(s.turn, isNull);
      expect(s.turns.last['status'], 'failed');
    },
  );
  testWidgets(
    'compact ack waits for correlated start and completion, then expires if no start',
    (tester) async {
      await s.open(Scenario.main);
      await s.compact();
      expect(s.compacting, true);
      await s.refresh();
      expect(s.compacting, true);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'summary'},
      });
      await s.stop();
      expect(api.calls('turn/interrupt').single['turnId'], 'summary');
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'old', 'status': 'completed'},
      });
      expect(s.compacting, true);
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'summary', 'status': 'failed'},
      });
      expect(s.compacting, false);
      expect(s.error, contains('压缩'));
      await s.compact();
      await tester.pump(const Duration(seconds: 31));
      expect(s.compacting, false);
      expect(api.calls('thread/compact/start'), hasLength(2));
      s.fresh();
    },
  );
  test(
    'only verified live review restores writer ownership, validate applied or deferred changes',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          'id': 'a',
          'webAccessMode': 'default',
          'webLiveReview': {
            'turnId': 'r',
            'reviewer': 'auto_review',
            'full': false,
          },
        },
      };
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'r', 'status': 'inProgress'},
        ],
      };
      await s.open(Scenario.main);
      expect(s.access, 'guardian-approvals');
      await s.send('append');
      expect(api.calls('turn/steer').single['expectedTurnId'], 'r');
      api.handlers['host/reviewer/set'] = (p) => {...p, 'status': 'saved'};
      await expectLater(s.setAccess('default'), throwsStateError);
      expect(s.access, 'guardian-approvals');
      api.handlers['host/reviewer/set'] = (p) => {...p, 'status': 'applied'};
      await s.setAccess('default');
      expect(s.access, 'default');
      api.handlers['host/access/confirm'] = (p) => {
        'threadId': 'wrong',
        'mode': 'full-access',
        'status': 'deferred',
      };
      await expectLater(s.setAccess('full-access'), throwsStateError);
      expect(s.access, 'default');
    },
  );
  test(
    'stale pending list cannot resurrect resolved approval or cross thread IDs',
    () async {
      await s.open(Scenario.main);
      final held = Completer<Obj>();
      api.handlers['host/pending'] = (_) => held.future;
      final read = s.loadPending();
      final request = {
        'id': 42,
        'params': {'threadId': 'a'},
      };
      api.bus.add({'type': 'codex/request', 'payload': request});
      api.notify('serverRequest/resolved', {'threadId': 'b', 'requestId': 42});
      expect(s.pending.single, request);
      api.notify('serverRequest/resolved', {'threadId': 'a', 'requestId': 42});
      held.complete({
        'data': [request],
      });
      await read;
      expect(s.pending, isEmpty);
    },
  );
  test(
    'missed outcomes reconcile on older pages and newer events beat stale summaries',
    () async {
      api.handlers['thread/list'] = (p) => p['cursor'] == null
          ? {
              'data': [Scenario.main],
              'nextCursor': 'old',
            }
          : {
              'data': [
                {
                  'id': 'b',
                  'status': {'type': 'idle'},
                },
              ],
            };
      api.notify('turn/started', {
        'threadId': 'b',
        'turn': {'id': 'lost'},
      });
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'lost', 'status': 'failed'},
        ],
      };
      await s.load();
      expect(s.running, isNot(contains('b')));
      expect(s.failures, contains('b'));
      expect(s.threads.last['id'], 'b');
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'next', 'status': 'completed'},
        ],
      };
      await s.load();
      expect(s.failures, isNot(contains('b')));
      final held = Completer<Obj>();
      api.handlers['thread/list'] = (_) => held.future;
      final late = s.load();
      api.notify('thread/status/changed', {
        'threadId': 'a',
        'status': {'type': 'active'},
      });
      held.complete({
        'data': [
          {
            'id': 'a',
            'status': {'type': 'systemError'},
          },
        ],
      });
      await late;
      expect(s.running, contains('a'));
      expect(s.failures, isNot(contains('a')));
      api.notify('thread/closed', {'threadId': 'a'});
      expect(s.running, isNot(contains('a')));
    },
  );
  test(
    'resume refuses workspace drift or an intervening turn before starting',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {...Scenario.main, 'cwd': '/original', 'projectId': 'p'},
      };
      await s.open(Scenario.main);
      api.handlers['thread/resume'] = (_) => {
        'thread': {
          ...Scenario.main,
          'cwd': '/elsewhere',
          'projectId': 'different',
        },
      };
      await expectLater(s.send('wrong project'), throwsStateError);
      final held = Completer<Obj>();
      api.handlers['thread/resume'] = (_) => held.future;
      final send = s.send('race');
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'outside'},
      });
      held.complete({'thread': Scenario.main});
      await expectLater(send, throwsStateError);
      expect(api.calls('turn/start'), isEmpty);
      expect(api.calls('thread/resume').first.containsKey('cwd'), false);
    },
  );
  test(
    'sync refreshes metadata without rewriting newer approval and revokes vanished ownership',
    () async {
      await s.open(Scenario.main);
      await s.send('start');
      final held = Completer<Obj>();
      final reading = Completer<void>();
      api.handlers['thread/read'] = (_) {
        reading.complete();
        return held.future;
      };
      final sync = s.sync();
      await Future<void>.delayed(Duration.zero);
      expect(reading.isCompleted, true);
      api.bus.add({
        'type': 'host/reviewer/changed',
        'threadId': 'a',
        'reviewer': 'auto_review',
      });
      held.complete({
        'thread': {
          'id': 'a',
          'webAccessMode': 'default',
          'status': {'type': 'idle'},
          'model': 'v2',
          'reasoningEffort': 'low',
        },
      });
      await sync;
      expect(s.access, 'guardian-approvals');
      expect(s.model, 'v2');
      expect(s.turn, isNull);
      expect(s.running, isNot(contains('a')));
      await s.stop();
      expect(api.calls('turn/interrupt'), isEmpty);
    },
  );
  test(
    'late failed reads and older agent results cannot overwrite current generation',
    () async {
      final first = Completer<Obj>();
      api.handlers['thread/read'] = (p) =>
          p['threadId'] == 'a' ? first.future : {'thread': Scenario.other};
      final stale = s.guard(() => s.open(Scenario.main));
      await s.open(Scenario.other);
      first.completeError(Exception('stale'));
      await stale;
      expect(s.error, isNull);
      final agents = Completer<Obj>();
      api.handlers['host/agents'] = (_) => agents.future;
      final old = s.loadAgents();
      api.handlers['host/agents'] = (_) => {
        'data': [
          {'id': 'new', 'parentThreadId': 'b'},
        ],
      };
      await s.loadAgents();
      agents.complete({'data': []});
      await old;
      expect(s.agents.single['id'], 'new');
    },
  );
  testWidgets(
    'unchanged polling does not erase approvals, repaint stale receipts or replace newer deltas',
    (tester) async {
      await s.load();
      await s.open(Scenario.other);
      api.bus.add({
        'type': 'codex/request',
        'payload': {
          'id': 1,
          'params': {'threadId': 'b'},
        },
      });
      await tester.pump(const Duration(seconds: 3));
      expect(s.pending, hasLength(1));
      api.notify('serverRequest/resolved', {'requestId': 1});
      api.notify('thread/readState/changed', {
        'threadId': 'b',
        'readState': {
          'revision': 'unpainted',
          'firstUnread': {'turnId': 'future'},
        },
      });
      await tester.pump(const Duration(seconds: 3));
      await s.acknowledge();
      expect(api.calls('thread/readState/update'), isEmpty);
      api.notify('turn/started', {
        'threadId': 'b',
        'turn': {'id': 'future'},
      });
      api.notify('item/agentMessage/delta', {
        'threadId': 'b',
        'turnId': 'future',
        'itemId': 'x',
        'delta': 'long answer',
      });
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {
          'id': 'future',
          'items': [
            {'id': 'x', 'type': 'agentMessage', 'text': 'long'},
          ],
        },
      };
      await tester.pump(const Duration(seconds: 1));
      expect(s.turns.last.toString(), contains('long answer'));
      api.bus.add({'type': 'offline'});
    },
  );
  testWidgets(
    'sidebar polling updates native summaries without replay, stops offline',
    (tester) async {
      await s.load();
      await s.open(Scenario.main);
      api.handlers['thread/list'] = (_) => {
        'data': [
          {'id': 'a', 'model': 'later', 'name': 'renamed'},
        ],
      };
      await tester.pump(const Duration(seconds: 16));
      expect(s.model, 'later');
      expect(s.effort, isNull);
      expect(s.current!['name'], 'renamed');
      expect(group(s.current!), 'p');
      api.bus.add({'type': 'offline'});
      final count = api.log.length;
      await tester.pump(const Duration(seconds: 16));
      expect(api.log.length, count);
      expect(api.calls('thread/resume'), isEmpty);
    },
  );
  test(
    'opening thread falls back to full history when turns endpoint is unavailable',
    () async {
      api.handlers['thread/read'] = (p) => {
        'thread': {
          'id': 'a',
          if (p['includeTurns'] == true)
            'turns': [
              {'id': 'older', 'status': 'completed'},
            ],
        },
      };
      api.handlers['thread/turns/list'] = (_) =>
          throw Exception('not available');
      await s.open(Scenario.main);
      expect(s.turns.single['id'], 'older');
      expect(api.calls('thread/resume'), isEmpty);
    },
  );
  test(
    'a completed start reply never leaves a phantom writer or enables interrupt',
    () async {
      await s.open(Scenario.main);
      api.handlers['turn/start'] = (_) => {
        'turn': {
          'id': 'instant',
          'status': 'failed',
          'error': {'message': 'denied'},
        },
      };
      await s.send('start');
      expect(s.turn, isNull);
      expect(s.failures, contains('a'));
      await s.stop();
      expect(api.calls('turn/interrupt'), isEmpty);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'instant'},
      });
      expect(s.turn, isNull);
    },
  );
  test(
    'stream before metadata keeps live last and historical turns cannot restart',
    () async {
      final held = Completer<Obj>();
      api.handlers['thread/read'] = (_) => held.future;
      final opening = s.open(Scenario.main);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'live', 'status': 'inProgress'},
      });
      held.complete({'thread': Scenario.main});
      await opening;
      expect(s.turns.map((t) => t['id']), ['t', 'compact', 'live']);
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'live', 'status': 'completed'},
      });
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 't'},
      });
      expect(s.turn, isNull);
      expect(s.running, isNot(contains('a')));
    },
  );
  test(
    'closed writer cannot be revived by an old live snapshot; matching result still reconciles',
    () async {
      await s.open(Scenario.main);
      await s.send('go');
      api.notify('thread/closed', {'threadId': 'a'});
      api.handlers['host/thread/live'] = (_) => {
        'active': true,
        'turn': {'id': 'live', 'status': 'inProgress'},
      };
      await s.refresh();
      expect(s.turn, isNull);
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {'id': 'live', 'status': 'failed'},
      });
      expect(s.failures, contains('a'));
    },
  );
  test(
    'active metadata and approval prevent starting over an old idle transcript',
    () async {
      api.handlers['thread/read'] = (_) => {
        'thread': {
          'id': 'b',
          'status': {'type': 'active'},
        },
      };
      await s.open(Scenario.other);
      expect(s.running, contains('b'));
      await expectLater(s.send('not now'), throwsStateError);
      expect(api.calls('thread/resume'), isEmpty);
      api.notify('thread/status/changed', {
        'threadId': 'b',
        'status': {'type': 'idle'},
      });
      expect(s.running, isNot(contains('b')));
    },
  );
  test(
    'reconnecting after disconnect performs reads only; late reconnect cannot revive a disposed session',
    () async {
      final bridge = ReconnectDouble();
      final session = Session(bridge, {});
      await session.open(Scenario.main);
      await session.send('once');
      bridge.bus.add({'type': 'offline'});
      final first = session.reconnect();
      final duplicate = session.reconnect();
      bridge.ready.complete();
      await Future.wait([first, duplicate]);
      expect(bridge.attempts, 1);
      expect(bridge.calls('turn/start'), hasLength(1));
      expect(bridge.calls('thread/resume'), hasLength(1));
      bridge.bus.add({'type': 'offline'});
      bridge.ready = Completer<void>();
      final late = session.reconnect();
      session.dispose();
      bridge.ready.complete();
      await late;
      expect(session.offline, true);
      await bridge.bus.close();
    },
  );
  test(
    'read-only sync does not forget a writer already confirmed by turn/start when metadata is sparse',
    () async {
      await s.open(Scenario.main);
      await s.send('start');
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'live', 'status': 'inProgress'},
        ],
      };
      await s.sync();
      await s.stop();
      expect(api.calls('turn/interrupt').single['turnId'], 'live');
      await s.open(Scenario.main);
      await s.stop();
      expect(api.calls('turn/interrupt'), hasLength(1));
    },
  );
  test(
    'metadata failure leaves no writable selection and no polling target',
    () async {
      api.handlers['thread/read'] = (_) => throw Exception('missing');
      await s.guard(() => s.open(Scenario.main));
      expect(s.error, contains('missing'));
      expect(s.id, isNull);
      expect(s.loading, false);
      expect(api.calls('thread/resume'), isEmpty);
    },
  );
  test(
    'absence of new revisions never lets an earlier page erase the latest outcome',
    () async {
      api.handlers['thread/turns/list'] = (_) => {
        'data': [
          {'id': 'old', 'status': 'completed'},
        ],
      };
      await s.open(Scenario.other);
      api.notify('turn/started', {
        'threadId': 'b',
        'turn': {'id': 'recent'},
      });
      api.notify('turn/completed', {
        'threadId': 'b',
        'turn': {'id': 'recent', 'status': 'failed'},
      });
      await s.refresh();
      expect(s.failures, contains('b'));
      await s.open(Scenario.main);
      await s.load();
      expect(s.failures, contains('b'));
    },
  );
  test(
    'suspended external turn can be released by fresh idle metadata on reopening',
    () async {
      await s.open(Scenario.main);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'older'},
      });
      await s.open(Scenario.other);
      api.handlers['thread/read'] = (_) => {
        'thread': {
          'id': 'a',
          'status': {'type': 'idle'},
        },
      };
      await s.open(Scenario.main);
      expect(s.running, isNot(contains('a')));
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'next'},
      });
      expect(s.turn, 'next');
    },
  );
}
