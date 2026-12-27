import 'dart:async';
import 'dart:convert';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/reading_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

class _TestApi extends Scenario {
  Completer<Obj>? gate;
  bool empty = false;
  bool paged = false;
  Completer<Obj>? aux;
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'host/agents' && aux != null) return aux!.future;
    if (method == 'thread/list' && paged) {
      return params['cursor'] == null
          ? {
              'data': [Scenario.main],
              'nextCursor': 'second',
            }
          : {
              'data': [Scenario.other],
            };
    }
    if (method == 'thread/delete') return {};
    if (method == 'thread/read' && gate != null && params['threadId'] == 'a') {
      return gate!.future;
    }
    if (method == 'thread/turns/list' && empty) return {'data': []};
    return super.call(method, params);
  }
}

void main() {
  late _TestApi api;
  late Map<String, Obj> disk;
  late Session s;
  ReadingHistory book() => ReadingHistory(
    read: (k) async => disk[k],
    write: (k, v) async {
      disk[k] = v;
    },
    remove: (k) async {
      disk.remove(k);
    },
  );
  setUp(() {
    api = _TestApi();
    disk = {};
    s = Session(api, {}, historyCache: book());
  });
  tearDown(() async {
    s.dispose();
    await api.bus.close();
  });
  Future<void> seed() async {
    await s.load();
    await s.open(Scenario.main);
    await s.flushHistory();
    expect(disk['thread:a'], isNotNull);
    expect(disk['index'], isNotNull);
  }

  test(
    'offline restart can read previously opened chats without any RPC or cached authority',
    () async {
      await seed();
      s.dispose();
      api.log.clear();
      s = Session(api, {}, historyCache: book());
      expect(await s.restoreLibrary(), true);
      await s.open(s.threads.firstWhere((t) => t['id'] == 'a'));
      expect(s.offline, true);
      expect(s.id, 'a');
      expect(jsonEncode(s.turns), contains('检查已完成'));
      expect(s.ownsTurn, false);
      expect(s.paintedRevision, null);
      expect(s.access, 'default');
      await s.acknowledge();
      await expectLater(s.send('no'), throwsStateError);
      expect(api.log, isEmpty);
      expect((await s.searchThreads('发布')).single['id'], 'a');
      expect(api.log, isEmpty);
    },
  );
  test(
    'warm reopen displays history before RPC and replaces a stale page, including an empty server result',
    () async {
      await seed();
      api.gate = Completer<Obj>();
      api.empty = true;
      final pending = s.open(Scenario.main);
      await Future<void>.delayed(Duration.zero);
      expect(s.readingCopy, true);
      expect(s.loading, true);
      expect(s.turns, isNotEmpty);
      expect(s.paintedRevision, isNull);
      api.gate!.complete({'thread': Scenario.main});
      await pending;
      expect(s.turns, isEmpty);
      expect(s.readingCopy, false);
    },
  );
  test(
    'cached text survives timeouts as read-only and cannot acknowledge old messages',
    () async {
      await seed();
      api.gate = Completer<Obj>();
      final pending = s.open(Scenario.main);
      await Future<void>.delayed(Duration.zero);
      api.gate!.completeError(TimeoutException('unavailable'));
      await pending;
      expect(s.id, 'a');
      expect(s.turns, isNotEmpty);
      expect(s.readingCopy, true);
      expect(s.paintedRevision, isNull);
      await expectLater(s.send('not confirmed'), throwsStateError);
    },
  );
  test(
    'later events persist, but tool output, pending state and grants are never cached',
    () async {
      await seed();
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'new', 'status': 'inProgress'},
      });
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {
          'id': 'new',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'text': 'visible message'},
            {
              'type': 'commandExecution',
              'aggregatedOutput': 'private shell output',
            },
          ],
        },
      });
      await s.flushHistory();
      expect(jsonEncode(disk), contains('visible message'));
      expect(jsonEncode(disk), isNot(contains('private shell output')));
      expect(jsonEncode(disk), isNot(contains('approvalPolicy')));
    },
  );
  testWidgets('poll-only desktop replies survive flush and offline restart', (
    tester,
  ) async {
    // Create the cache's write queue in the widget test's clock zone.
    s.dispose();
    s = Session(api, {}, historyCache: book());
    await seed();
    api.hold = Completer<Obj>()
      ..complete({
        'data': [
          {
            'id': 'desktop',
            'status': 'completed',
            'items': [
              {'type': 'agentMessage', 'text': 'desktop reply'},
              {
                'type': 'commandExecution',
                'aggregatedOutput': 'private output',
              },
            ],
          },
        ],
      });
    await tester.pump(const Duration(milliseconds: 2400));
    expect(s.turns.last['id'], 'desktop');
    await s.flushHistory();
    final saved = disk['thread:a'];
    await tester.pump(const Duration(milliseconds: 2400));
    await s.flushHistory();
    expect(disk['thread:a'], same(saved), reason: 'unchanged poll');
    expect(jsonEncode(saved), isNot(contains('private output')));
    s.dispose();
    s = Session(api, {}, historyCache: book());
    expect(await s.restoreLibrary(), isTrue);
    await s.open(s.threads.firstWhere((t) => t['id'] == 'a'));
    expect(jsonEncode(s.turns), contains('desktop reply'));
  });
  test('deleting a chat drops both index row and per-thread history', () async {
    await seed();
    await s.deleteThread(Scenario.main);
    await s.flushHistory();
    expect(disk.containsKey('thread:a'), false);
    expect(jsonEncode(disk['index']), isNot(contains('核对发布清单')));
  });
  test('late cache cannot cross thread boundaries', () async {
    final block = Completer<Obj?>();
    s.dispose();
    s = Session(
      api,
      {},
      historyCache: ReadingHistory(
        read: (k) async => k == 'thread:a' ? block.future : null,
        write: (_, _) async {},
        remove: (_) async {},
      ),
    );
    api.gate = Completer<Obj>();
    final waiting = s.open(Scenario.main);
    await s.open(Scenario.other);
    block.complete({
      'id': 'a',
      'turns': [
        {'id': 'wrong', 'items': []},
      ],
    });
    api.gate!.complete({'thread': Scenario.main});
    await waiting;
    expect(s.id, 'b');
    expect(jsonEncode(s.turns), isNot(contains('wrong')));
  });
  test('later delta wins over slow first page on cached reopen', () async {
    await seed();
    api.hold = Completer<Obj>();
    final pending = s.open(Scenario.main);
    await Future<void>.delayed(Duration.zero);
    expect(s.readingCopy, true);
    api.notify('turn/started', {
      'threadId': 'a',
      'turn': {'id': 'live', 'status': 'inProgress'},
    });
    api.notify('item/agentMessage/delta', {
      'threadId': 'a',
      'turnId': 'live',
      'itemId': 'message',
      'delta': 'streamed after cache',
    });
    api.hold!.complete({
      'data': [
        {
          'id': 't',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'text': 'server page'},
          ],
        },
      ],
    });
    await pending;
    expect(jsonEncode(s.turns), contains('streamed after cache'));
    expect(jsonEncode(s.turns), contains('server page'));
    expect(s.turns.last['id'], 'live');
  });
  test(
    'an unadvanced gap cursor is not proof that the cached prefix is gone',
    () async {
      await seed();
      api.hold = Completer<Obj>()
        ..complete({
          'data': [
            {
              'id': 'newest',
              'items': [
                {'type': 'agentMessage', 'text': 'new answer'},
              ],
            },
          ],
          'nextCursor': 'gap',
        });
      await s.open(Scenario.main);
      expect(s.turns.map((t) => t['id']), ['t', 'newest']);
      expect(s.older, 'gap');
      await s.earlier();
      expect(s.turns.map((t) => t['id']), ['t', 'newest']);
      expect(s.older, 'gap');
      api.hold = Completer<Obj>()
        ..complete({
          'data': [
            {'id': 'between', 'items': []},
            {'id': 't', 'items': []},
          ],
        });
      await s.earlier();
      expect(s.turns.map((t) => t['id']), ['t', 'between', 'newest']);
      expect(s.older, isNull);
    },
  );
  test(
    'short refresh keeps previously loaded older turns until authoritative replacement',
    () async {
      await seed();
      final store = book();
      store.saveThread('a', [
        {
          'id': 'old',
          'items': [
            {'type': 'agentMessage', 'text': 'old reading point'},
          ],
        },
        ...s.turns,
      ]);
      await store.flush();
      s.dispose();
      s = Session(api, {}, historyCache: book());
      api.hold = Completer<Obj>();
      final pending = s.open(Scenario.main);
      await Future<void>.delayed(Duration.zero);
      expect(jsonEncode(s.turns), contains('old reading point'));
      api.hold!.complete({
        'data': [
          {
            'id': 't',
            'status': 'completed',
            'items': [
              {'type': 'agentMessage', 'text': 'server page'},
            ],
          },
        ],
        'nextCursor': 'earlier',
      });
      await pending;
      expect(jsonEncode(s.turns), contains('old reading point'));
      expect(s.older, 'earlier');
      expect(jsonEncode(s.turns), contains('server page'));
    },
  );
  test(
    'a new chat and paged sidebar stay available after a cold start',
    () async {
      await seed();
      await s.send('one');
      api.notify('turn/completed', {
        'threadId': 'a',
        'turn': {
          'id': 'live',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'text': 'reply'},
          ],
        },
      });
      s.fresh();
      await s.send('start another');
      api.notify('turn/completed', {
        'threadId': 'new',
        'turn': {
          'id': 'live',
          'status': 'completed',
          'items': [
            {'type': 'agentMessage', 'text': 'new reply'},
          ],
        },
      });
      await s.flushHistory();
      expect(jsonEncode(disk['index']), contains('"id":"new"'));
      expect(jsonEncode(disk['thread:new']), contains('new reply'));
    },
  );
  test('a delayed read cannot resurrect a deleted cached thread', () async {
    await seed();
    final c = Completer<Obj?>();
    final saved = disk['thread:a'];
    final lib = ReadingHistory(
      read: (_) => c.future,
      write: (_, _) async {},
      remove: (_) async {},
    );
    final read = lib.thread('a');
    await lib.evict('a');
    c.complete(saved);
    expect(await read, isEmpty);
    lib.close();
  });
  test(
    'cached messages can still be read after an unrelated background event',
    () async {
      await seed();
      api.gate = Completer<Obj>();
      final pending = s.open(Scenario.main);
      await Future<void>.delayed(Duration.zero);
      api.notify('thread/started', {'thread': Scenario.other});
      expect(s.readingCopy, true);
      api.gate!.complete({'thread': Scenario.main});
      await pending;
      expect(s.readingCopy, false);
    },
  );
  test(
    'a cold reader can reach older saved threads even after a partial live sidebar scan',
    () async {
      await seed();
      final h = book();
      h.saveIndex([Scenario.main, Scenario.other]);
      await h.flush();
      h.saveIndex([Scenario.main], partial: true);
      await h.flush();
      expect((await h.library()).map((x) => x['id']), contains('b'));
      h.close();
    },
  );
  test(
    'a late cache read cannot replace a verified empty page while loading other tools',
    () async {
      final read = Completer<Obj?>();
      s.dispose();
      s = Session(
        api,
        {},
        historyCache: ReadingHistory(
          read: (_) => read.future,
          write: (_, _) async {},
          remove: (_) async {},
        ),
      );
      api.empty = true;
      api.aux = Completer<Obj>();
      final pending = s.open(Scenario.main);
      await Future<void>.delayed(Duration.zero);
      read.complete({
        'id': 'a',
        'turns': [
          {'id': 'stale', 'items': []},
        ],
      });
      await Future<void>.delayed(Duration.zero);
      api.aux!.complete({'data': []});
      await pending;
      expect(s.turns, isEmpty);
      expect(s.readingCopy, false);
    },
  );
  test(
    'sidebar scan caches older summaries even if not painted in first page',
    () async {
      api.paged = true;
      await s.load();
      expect(s.threads.map((r) => r['id']), ['a']);
      await s.flushHistory();
      expect(jsonEncode(disk['index']), contains('检查项目布局'));
    },
  );
  test(
    'cached reader keeps only text and filename, not server upload paths or image URLs',
    () async {
      final h = book();
      h.saveThread('a', [
        {
          'id': 't',
          'items': [
            {
              'type': 'userMessage',
              'content': [
                {
                  'type': 'text',
                  'text':
                      'example\nAttached file: "/work/tmp/attachment-abc/report.pdf"',
                },
                {'type': 'image', 'url': 'data:image/png;base64,private'},
              ],
            },
          ],
        },
      ]);
      await h.flush();
      expect(jsonEncode(disk), contains('report.pdf'));
      expect(jsonEncode(disk), isNot(contains('/work/tmp/')));
      expect(jsonEncode(disk), isNot(contains('base64,')));
      h.close();
    },
  );
}
