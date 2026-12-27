import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_webui/main.dart';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/connections.dart';
import 'package:codex_webui/reading_history.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/transcript.dart';
import 'package:codex_webui/workspace.dart';
import 'login_flow_test.dart' show LocalServer;
import 'scenario.dart';

Obj _line(int i) => {
  'id': 'turn$i',
  'items': [
    {'id': 'm$i', 'type': 'agentMessage', 'text': 'line$i'},
  ],
};

class _PagedServer extends LocalServer {
  _PagedServer() : super(Uri.parse('https://example.org'));
  final cursors = <String?>[];

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method != 'thread/turns/list') return super.call(method, params);
    final cursor = params['cursor'] as String?;
    cursors.add(cursor);
    final top = int.parse(cursor ?? '77');
    final bottom = (top - (params['limit'] as int)).clamp(0, top);
    return {
      'data': [for (var i = top - 1; i >= bottom; i--) _line(i)],
      if (bottom > 0) 'nextCursor': '$bottom',
    };
  }
}

class _MissingServer extends LocalServer {
  _MissingServer() : super(Uri.parse('https://example.org'));
  String code = 'thread_not_found';
  int reads = 0;
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'thread/list' && reads == 0) {
      return {
        'data': [Scenario.other],
      };
    }
    if (method == 'thread/read' && params['threadId'] == 'a') {
      reads++;
      throw RpcFailure({'code': code, 'error': 'Thread not found'});
    }
    return super.call(method, params);
  }
}

void main() {
  test(
    'a thread read error alone cannot evict saved text or disconnect the library',
    () async {
      final api = _MissingServer()..code = 'permission_denied';
      final cache = ReadingHistory(
        read: (_) async => null,
        write: (_, _) async {},
        remove: (_) async {},
      );
      cache.saveIndex([Scenario.main]);
      cache.saveThread('a', [_line(1)]);
      final s = Session(api, {}, historyCache: cache);
      addTearDown(api.bus.close);
      addTearDown(s.dispose);
      expect(await s.restoreLibrary(), isTrue);
      await s.open(s.threads.single);
      await s.connectLibrary(() async {});
      expect(s.offline, isFalse);
      expect(s.readingCopy, isTrue);
      expect(s.error, isNotNull);
      expect((await cache.thread('a')).single['id'], 'turn1');
      await expectLater(s.send('blocked'), throwsStateError);
      await s.open(Scenario.other);
      expect(s.readingCopy, isFalse);
    },
  );
  testWidgets(
    'deleted cached selection cannot strand the library or leak a draft',
    (t) async {
      final api = _MissingServer();
      SharedPreferences.setMockInitialValues({
        'thread:${api.base.origin}': 'a',
      });
      final disk = <String, Obj>{};
      final cache = ReadingHistory(
        read: (k) async => disk[k],
        write: (k, v) async {
          disk[k] = v;
        },
        remove: (k) async {
          disk.remove(k);
        },
      );
      cache.saveIndex([Scenario.main, Scenario.other]);
      cache.saveThread('a', [_line(1)]);
      await cache.flush();
      final s = Session(api, {}, historyCache: cache);
      expect(await s.restoreLibrary(), isTrue);
      final drafts = {'@new': 'new draft', 'b': 'other draft'};
      await t.pumpWidget(
        MaterialApp(
          home: Workspace(session: s, accountDrafts: drafts),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('line1'), findsOneWidget);
      final draft = find.byKey(const Key('draft'));
      await t.enterText(draft, 'offline draft');
      var activated = false;
      await s.connectLibrary(() async {
        activated = true;
      });
      await t.pumpAndSettle();
      expect(s.offline, isFalse);
      expect(activated, isTrue);
      await s.flushHistory();
      expect(disk, isNot(contains('thread:a')));
      expect(rows(disk['index']!['threads']).map((r) => r['id']), ['b']);
      expect(find.text('line1'), findsNothing);
      await s.sync();
      await t.pump(const Duration(seconds: 5));
      expect(api.reads, 1);
      expect(s.threads.map((r) => r['id']), ['b'], reason: 'stale sidebar');
      expect(rows(disk['index']!['threads']).map((r) => r['id']), ['b']);
      await expectLater(s.send('offline draft'), throwsStateError);
      await t.tap(find.text('检查项目布局').first);
      await t.pumpAndSettle();
      expect(s.id, 'b');
      expect(s.readingCopy, isFalse);
      expect(t.widget<TextField>(draft).controller!.text, 'other draft');
      expect(drafts['@new'], 'new draft');
      expect(drafts['b'], 'other draft');
      expect(drafts['a'], 'offline draft');
      await t.pumpWidget(const SizedBox());
      s.dispose();
      await api.bus.close();
    },
  );
  testWidgets('reconnect bridges multiple pages without moving the reader', (
    t,
  ) async {
    final api = _PagedServer();
    final cache = ReadingHistory(
      read: (_) async => null,
      write: (_, _) async {},
      remove: (_) async {},
    );
    cache.saveIndex([Scenario.main]);
    cache.saveThread('a', [for (var i = 12; i < 52; i++) _line(i)]);
    final s = Session(api, {}, historyCache: cache);
    final scroll = ScrollController();
    expect(await s.restoreLibrary(), isTrue);
    await s.open(s.threads.single);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: s,
            builder: (_, _) => Transcript(
              api: api,
              thread: s.current!,
              turns: s.turns,
              scroll: scroll,
              earlier: s.older == null ? null : s.earlier,
            ),
          ),
        ),
      ),
    );
    scroll.jumpTo(610);
    await t.pumpAndSettle();
    final visibleLine = t.widgetList<Text>(find.byType(Text)).firstWhere((w) {
      if (w.data?.startsWith('line') != true) return false;
      final y = t.getTopLeft(find.byWidget(w)).dy;
      return y > 100 && y < 500;
    });
    final anchor = find.text(visibleLine.data!);
    final y = t.getTopLeft(anchor).dy;
    expect(y, inInclusiveRange(0, 600));
    await s.connectLibrary(() async {});
    await t.pump();
    expect(anchor, findsOneWidget);
    expect(t.getTopLeft(anchor).dy, closeTo(y, .01));
    expect(s.readingCopy, isFalse);
    expect(api.cursors, [null, '65', '53']);
    expect(s.older, '41');
    void checkOrder(int first) => expect(s.turns.map((v) => v['id']), [
      for (var i = first; i < 77; i++) 'turn$i',
    ]);
    checkOrder(12);
    for (final first in [12, 12, 5, 0]) {
      await s.earlier();
      await t.pump();
      checkOrder(first);
      expect(t.getTopLeft(anchor).dy, closeTo(y, .01));
    }
    expect(s.older, isNull);
    await t.pumpWidget(const SizedBox());
    scroll.dispose();
    s.dispose();
    await api.bus.close();
  });
  test(
    'a gap beyond the page budget fills between cached and live turns',
    () async {
      final api = _PagedServer();
      final cache = ReadingHistory(
        read: (_) async => null,
        write: (_, _) async {},
        remove: (_) async {},
      );
      cache.saveIndex([Scenario.main]);
      cache.saveThread('a', [_line(2), _line(3)]);
      final s = Session(api, {}, historyCache: cache);
      addTearDown(api.bus.close);
      addTearDown(s.dispose);
      expect(await s.restoreLibrary(), isTrue);
      await s.open(s.threads.single);
      await s.connectLibrary(() async {});
      for (final next in ['17', '5']) {
        expect(s.older, next);
        expect(s.turns.map((v) => v['id']), [
          'turn2',
          'turn3',
          for (var i = int.parse(next); i < 77; i++) 'turn$i',
        ]);
        await s.earlier();
      }
      expect(s.older, isNull);
      expect(s.turns.map((v) => v['id']), [
        for (var i = 0; i < 77; i++) 'turn$i',
      ]);
    },
  );
  testWidgets(
    'show encrypted reading copy before connect; live data replaces it without a resume',
    (t) async {
      final site = Uri.parse('https://example.org');
      SharedPreferences.setMockInitialValues({
        'lastOrigin': site.origin,
        'thread:${site.origin}': 'a',
      });
      final prefs = await Preferences.load();
      await prefs.setLanguage('zh');
      final book = await Connections.load();
      final wait = Completer<void>();
      final server = LocalServer(site, block: wait);
      final disk = <String, Obj>{
        'index': {
          'threads': [Scenario.main, Scenario.other],
        },
        'thread:a': {
          'id': 'a',
          'turns': [
            {
              'id': 't',
              'items': [
                {'type': 'agentMessage', 'text': '上次已读到的正文'},
              ],
            },
          ],
        },
        'thread:b': {
          'id': 'b',
          'turns': [
            {
              'id': 'other',
              'items': [
                {'type': 'agentMessage', 'text': '另一份本地记录'},
              ],
            },
          ],
        },
      };
      await t.pumpWidget(
        MaterialApp(
          home: Login(
            prefs: prefs,
            book: book,
            createBridge: (_) => server,
            openHistory: (_, _) async => ReadingHistory(
              read: (k) async => disk[k],
              write: (k, v) async {
                disk[k] = v;
              },
              remove: (k) async {
                disk.remove(k);
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('上次已读到的正文'), findsOneWidget);
      expect(server.log, isEmpty);
      await t.tap(find.text('检查项目布局').first);
      await t.pumpAndSettle();
      expect(find.text('另一份本地记录'), findsOneWidget);
      expect(server.log, isEmpty);
      wait.complete();
      await t.pumpAndSettle();
      expect(find.text('检查已完成。'), findsOneWidget);
      expect(find.text('另一份本地记录'), findsNothing);
      expect(server.log.where((r) => r.$1 == 'thread/resume'), isEmpty);
      expect(
        server.log.where((r) => r.$1 == 'thread/read').last.$2['threadId'],
        'b',
      );
      await t.pumpWidget(const SizedBox());
      await t.pump();
      await server.bus.close();
    },
  );
}
