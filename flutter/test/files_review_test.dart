import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/files_review.dart';
import 'package:codex_webui/files_review/diff.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

class Fixture implements Channel, WebApi {
  final posts = <(String, Obj)>[];
  final gets = <(String, Obj)>[];
  final downloads = <(String, Obj)>[];
  Future<Obj> Function(Obj)? post;
  Future<Obj> Function(Obj)? get;
  Uint8List data = Uint8List(0);
  Completer<Uint8List>? pending;
  @override
  Future<Obj> postJson(String path, Obj body) async {
    posts.add((path, body));
    return post != null
        ? post!(body)
        : {'ok': true, 'action': body['action'], 'root': '/demo'};
  }

  @override
  Future<Obj> getJson(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    gets.add((path, query));
    return get != null ? get!(query) : {'folders': [], 'files': []};
  }

  @override
  Future<Uint8List> download(String path, Map<String, String> query) async {
    downloads.add((path, query));
    return pending == null ? data : pending!.future;
  }

  final bus = StreamController<Obj>.broadcast(sync: true);
  final calls = <(String, Obj)>[];
  Obj history = {'data': []};
  @override
  Stream<Obj> get events => bus.stream;
  @override
  void answer(int id, Obj result) => throw UnimplementedError();
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    calls.add((method, params));
    return history;
  }
}

Obj turn(
  String id,
  String path, [
  String diff = '@@ -1 +1 @@\n-before\n+after',
]) => {
  'id': id,
  'status': 'completed',
  'items': [
    {
      'type': 'fileChange',
      'changes': [
        {'path': path, 'diff': diff},
      ],
    },
  ],
};

void main() {
  late Fixture api;
  late Session s;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    api = Fixture();
    s = Session(api, {})..current = {'id': 'A', 'cwd': '/demo'};
  });
  tearDown(() {
    s.dispose();
    api.bus.close();
  });
  Future<void> show(WidgetTester t, Widget pane) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SizedBox(width: 340, child: pane)),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  void file(String name, List<int> bytes) {
    api.data = Uint8List.fromList(bytes);
    api.get = (_) async => {
      'folders': [],
      'files': [
        {'name': name, 'path': '/demo/$name'},
      ],
    };
  }

  test('file changes preserve paths, signs, hunks and split alignment', () {
    final diff = TurnDiff.fromChanges([
      {
        'path': 'src/a b',
        'diff':
            '@@ -1,2 +1,3 @@\r\n-old\r\n+new\r\n+extra\r\n same\r\n@@ -5 +6 @@\n--- old\n+++ new',
      },
      {
        'kind': {'type': 'delete'},
        'filePath': 'gone',
        'unified_diff': '@@ -1 +0,0 @@\n-last\n\\ No newline at end of file',
      },
      {'path': 'empty', 'kind': 'add'},
    ]);
    expect(diff.files.map((f) => f.path), ['src/a b', 'gone', 'empty']);
    expect((diff.added, diff.deleted), (3, 3));
    final first = diff.files.first;
    expect(first.hunks.length, 2);
    expect(first.hunks.first.split, [
      ('-old', '+new'),
      (null, '+extra'),
      (' same', ' same'),
    ]);
    expect(first.hunks.last.lines, ['--- old', '+++ new']);
    expect(diff.files.last.kind, 'add');
  });
  test('native and plain multi-file patches retain all paths and metadata', () {
    final d = TurnDiff.native(
      '--- a/one\n+++ b/one\n@@ -1 +1 @@\n-x\n+y\n--- a/two\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone\ndiff --git a/z b/z\nnew file mode 100644\n--- /dev/null\n+++ b/z\n@@ -0,0 +1 @@\n+new\n',
    );
    expect(d.files.map((v) => (v.path, v.kind)), [
      ('one', 'update'),
      ('two', 'delete'),
      ('z', 'add'),
    ]);
    expect((d.added, d.deleted), (2, 2));
    expect(TurnDiff.native('not a diff').files, isEmpty);
  });
  testWidgets(
    'review follows the latest changed turn with interactive diff controls',
    (t) async {
      s.turns = [
        turn('old', 'older.txt'),
        turn('now', 'src/new.dart'),
        {'id': 'end', 'items': []},
      ];
      await show(t, ReviewPane(session: s));
      expect(find.text('src/new.dart'), findsOneWidget);
      expect(find.text('older.txt'), findsNothing);
      expect(find.text('+1'), findsNWidgets(2));
      expect(find.text('−1'), findsNWidgets(2));
      expect(find.text('+after'), findsOneWidget);
      await tap(t, find.byTooltip('收起全部'));
      expect(find.text('+after'), findsNothing);
      await tap(t, find.text('src/new.dart'));
      await tap(t, find.byTooltip('并排对比'));
      expect(
        t.getTopLeft(find.text('-before')).dy,
        t.getTopLeft(find.text('+after')).dy,
      );
      await tap(t, find.byTooltip('启用自动换行'));
      expect(find.byTooltip('关闭自动换行'), findsOneWidget);
      await tap(t, find.byTooltip('选择轮次'));
      await tap(t, find.textContaining('old').last);
      expect(find.text('older.txt'), findsOneWidget);
    },
  );
  testWidgets(
    'review handles live diffs only for the current thread, refreshes and pages',
    (t) async {
      s.older = 'earlier';
      await show(t, ReviewPane(session: s));
      expect(find.text('暂无变更'), findsOneWidget);
      api.history = {
        'data': [turn('loaded', 'history.txt')],
      };
      await tap(t, find.byTooltip('加载更早的轮次'));
      expect(api.calls.single.$2['cursor'], 'earlier');
      expect(find.text('history.txt'), findsOneWidget);
      api.history = {
        'data': [turn('current', 'a.dart')],
      };
      await tap(t, find.byTooltip('刷新变更'));
      expect(api.calls.last.$1, 'thread/turns/list');
      expect(find.text('a.dart'), findsOneWidget);
      void notify(String thread, String file) => api.bus.add({
        'type': 'codex/notification',
        'payload': {
          'method': 'turn/diff/updated',
          'params': {
            'threadId': thread,
            'turnId': 'current',
            'diff': '--- a/$file\n+++ b/$file\n@@ -1 +1 @@\n-prev\n+next',
          },
        },
      });
      notify('A', 'live.dart');
      notify('B', 'wrong.dart');
      await t.pumpAndSettle();
      expect(find.text('live.dart'), findsOneWidget);
      expect(find.text('wrong.dart'), findsNothing);
      s.fresh();
      await t.pumpAndSettle();
      expect(find.text('live.dart'), findsNothing);
      expect(find.text('请先选择对话'), findsOneWidget);
    },
  );
  testWidgets(
    'file tree uses the selected workspace, lazily loads once, and refreshes from root',
    (t) async {
      s.current = null;
      s.project = {'path': '/demo'};
      api.get = (q) async => q['path'] == '/demo'
          ? {
              'folders': [
                {'name': 'src', 'path': '/demo/src'},
              ],
              'files': [],
            }
          : {
              'folders': [],
              'files': [
                {'name': 'λ #.dart', 'path': '/demo/src/λ #.dart'},
              ],
            };
      await show(t, FilesPane(session: s));
      expect(api.gets.single.$1, '/api/folders');
      expect(api.gets.single.$2, {'workspaceRoot': '/demo', 'path': '/demo'});
      expect(find.text('λ #.dart'), findsNothing);
      await tap(t, find.text('src'));
      expect(api.gets.last.$2, {'workspaceRoot': '/demo', 'path': '/demo/src'});
      expect(find.text('λ #.dart'), findsOneWidget);
      await tap(t, find.text('src'));
      await tap(t, find.text('src'));
      expect(api.gets, hasLength(2));
      await tap(t, find.byTooltip('刷新文件'));
      expect(api.gets, hasLength(3));
      expect(api.gets.last.$2['path'], '/demo');
      s.current = {'id': 'other', 'cwd': '/not-used', 'projectless': true};
      s.emit();
      await t.pumpAndSettle();
      expect(find.text('此对话没有项目文件夹'), findsOneWidget);
      expect(api.gets, hasLength(3));
    },
  );
  testWidgets(
    'stale responses cannot replace a new workspace; retry recovers',
    (t) async {
      final lateReply = Completer<Obj>();
      api.get = (q) async => q['path'] == '/demo'
          ? lateReply.future
          : throw const FormatException('No access');
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: FilesPane(session: s)),
        ),
      );
      await t.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      s.current = {'id': 'B', 'cwd': '/other'};
      s.emit();
      await t.pumpAndSettle();
      lateReply.complete({
        'folders': [
          {'name': 'old', 'path': '/demo/old'},
        ],
      });
      await t.pumpAndSettle();
      expect(find.text('old'), findsNothing);
      expect(find.textContaining('No access'), findsOneWidget);
      api.get = null;
      await tap(t, find.text('重试'));
      expect(find.text('此文件夹为空'), findsOneWidget);
    },
  );
  testWidgets(
    'undo and reapply require consent and post only identifiers; state survives reopening',
    (t) async {
      s.turns = [turn('t', 'note.txt')];
      await show(t, ReviewPane(session: s));
      await tap(t, find.byTooltip('撤销更改'));
      expect(api.posts, isEmpty);
      expect(find.textContaining('/demo'), findsOneWidget);
      await tap(t, find.text('取消'));
      expect(api.posts, isEmpty);
      await tap(t, find.byTooltip('撤销更改'));
      await tap(t, find.text('确认撤销'));
      expect(api.posts.single.$1, '/api/review/patch');
      expect(api.posts.single.$2, {
        'turnId': 't',
        'threadId': 'A',
        'action': 'undo',
      });
      await show(t, const SizedBox());
      await show(t, ReviewPane(session: s));
      await tap(t, find.byTooltip('重新应用更改'));
      expect(api.posts, hasLength(1));
      await tap(t, find.text('确认重新应用'));
      expect(api.posts.last.$2, {
        'turnId': 't',
        'threadId': 'A',
        'action': 'reapply',
      });
      expect(find.byTooltip('撤销更改'), findsOneWidget);
    },
  );
  testWidgets(
    'preview uses authenticated raw path and saves full bytes only on explicit choice',
    (t) async {
      const name = '例 #.txt';
      file(name, utf8.encode('预览内容'));
      final saved = <String, List<int>>{};
      await show(
        t,
        FilesPane(
          session: s,
          saveFile: (name, bytes) async {
            saved[name] = bytes;
            return true;
          },
        ),
      );
      await tap(t, find.text(name));
      expect(api.downloads.single.$1, '/api/files/download');
      expect(api.downloads.single.$2, {'cwd': '/demo', 'path': '/demo/$name'});
      expect(find.text('预览内容'), findsOneWidget);
      expect(saved, isEmpty);
      await tap(t, find.byTooltip('下载文件').last);
      expect(saved[name], api.data);
      expect(api.downloads, hasLength(1));
      await tap(t, find.byTooltip('关闭预览'));
      expect(find.text('预览内容'), findsNothing);
    },
  );
  testWidgets(
    'preview distinguishes empty, binary, image and Markdown without external loads',
    (t) async {
      file('test.bin', []);
      await show(t, FilesPane(session: s));
      await tap(t, find.text('test.bin'));
      expect(find.text('此文件为空'), findsOneWidget);
      api.data = Uint8List.fromList([1, 0, 255]);
      await tap(t, find.byTooltip('刷新预览'));
      expect(find.textContaining('二进制'), findsOneWidget);
      await tap(t, find.byTooltip('关闭预览'));
      file('example.md', utf8.encode('# Title\n\n**body**'));
      await tap(t, find.byTooltip('刷新文件'));
      await tap(t, find.text('example.md'));
      expect(find.text('Title', findRichText: true), findsOneWidget);
      await tap(t, find.byTooltip('关闭预览'));
      file(
        'pixel.png',
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        ),
      );
      await tap(t, find.byTooltip('刷新文件'));
      await tap(t, find.text('pixel.png'));
      expect(find.byType(Image), findsOneWidget);
    },
  );
  testWidgets('512 KiB preview never truncates the downloaded file', (t) async {
    file('long.txt', utf8.encode('${'a\n' * (256 * 1024)}tail'));
    int? size;
    await show(
      t,
      FilesPane(
        session: s,
        saveFile: (_, bytes) async {
          size = bytes.length;
          return true;
        },
      ),
    );
    await tap(t, find.text('long.txt'));
    expect(find.textContaining('512 KiB'), findsOneWidget);
    expect(find.textContaining('tail'), findsNothing);
    await tap(t, find.byTooltip('下载文件'));
    expect(size, api.data.length);
  });
  testWidgets(
    'patch controls are disabled for read-only, busy, failed or unactionable turns',
    (t) async {
      s.turns = [turn('t', 'file.txt')];
      s.offline = true;
      await show(t, ReviewPane(session: s));
      Future<void> check() async {
        s.emit();
        await t.pump();
        expect(
          t
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == '撤销更改',
                ),
              )
              .onPressed,
          isNull,
        );
      }

      await check();
      s.offline = false;
      s.current!['archived'] = true;
      await check();
      s.current!.remove('archived');
      s.turn = 'running';
      await check();
      s.turn = null;
      s.turns.first['status'] = 'failed';
      await check();
      s.turns = [turn('t', 'empty.txt', '')];
      await check();
      expect(find.text('修改 · 无可用差异'), findsOneWidget);
      expect(
        t
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '并排对比',
              ),
            )
            .onPressed,
        isNull,
      );
      s.turns = [turn('t', '../unsafe')];
      await check();
      expect(api.posts, isEmpty);
    },
  );
  testWidgets(
    'stale confirmation, rejected requests and double submission are safe',
    (t) async {
      s.turns = [turn('t', 'file.txt')];
      await show(t, ReviewPane(session: s));
      await tap(t, find.byTooltip('撤销更改'));
      s.turns = [turn('t', 'file.txt', '@@ -1 +1 @@\n-one\n+two')];
      s.emit();
      await tap(t, find.text('确认撤销'));
      expect(api.posts, isEmpty);
      final post = Completer<Obj>();
      api.post = (_) => post.future;
      await tap(t, find.byTooltip('撤销更改'));
      await t.tap(find.text('确认撤销'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(api.posts, hasLength(1));
      expect(
        t
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '撤销更改',
              ),
            )
            .onPressed,
        isNull,
      );
      post.completeError(const FormatException('patch rejected'));
      await t.pumpAndSettle();
      expect(find.text('patch rejected'), findsOneWidget);
      expect(find.byTooltip('重新应用更改'), findsNothing);
      await tap(t, find.byTooltip('撤销更改'));
      s.current = {'id': 'B', 'cwd': '/other'};
      s.emit();
      await t.pump();
      await tap(t, find.text('确认撤销'));
      expect(api.posts, hasLength(1));
    },
  );
  testWidgets(
    'a fresh snapshot supersedes an outdated streaming patch; native diff wins over partial patches',
    (t) async {
      s.turns = [turn('t', 'prior')];
      await show(t, ReviewPane(session: s));
      void stream(String method, Obj data) => api.bus.add({
        'type': 'codex/notification',
        'payload': {
          'method': method,
          'params': {'threadId': 'A', 'turnId': 't', ...data},
        },
      });
      stream('turn/diff/updated', {
        'diff': '--- a/full\n+++ b/full\n@@ -1 +1 @@\n-prev\n+next',
      });
      stream('item/fileChange/patchUpdated', {
        'changes': [
          {'path': 'part', 'diff': '@@ -1 +1 @@\n-c\n+d'},
        ],
      });
      await t.pumpAndSettle();
      expect(find.text('full'), findsOneWidget);
      api.history = {
        'data': [turn('t', 'snapshot')],
      };
      await tap(t, find.byTooltip('刷新变更'));
      expect(find.text('snapshot'), findsOneWidget);
      expect(find.text('full'), findsNothing);
      s.fresh();
      await t.pump();
    },
  );
  testWidgets(
    'file tree ignores paths outside the listed folder, handles direct save cancellation and errors',
    (t) async {
      api.get = (_) async => {
        'folders': [],
        'files': [
          {'name': 'x', 'path': '/other/x'},
          {'name': 'safe', 'path': '/demo/safe'},
        ],
      };
      int saves = 0;
      await show(
        t,
        FilesPane(
          session: s,
          saveFile: (_, bytes) async {
            saves++;
            if (saves == 1) return false;
            throw const FormatException('disk full');
          },
        ),
      );
      expect(find.text('x'), findsNothing);
      await tap(t, find.byTooltip('下载文件'));
      expect(saves, 1);
      expect(find.textContaining('已保存'), findsNothing);
      await tap(t, find.byTooltip('下载文件'));
      expect(find.textContaining('disk full'), findsOneWidget);
    },
  );
  testWidgets(
    'only review display options persist, never file names, thread or patch content',
    (t) async {
      s.turns = [turn('t', 'private.txt')];
      await show(t, ReviewPane(session: s));
      for (final option in ['并排对比', '启用自动换行', '收起全部']) {
        await tap(t, find.byTooltip(option));
      }
      await show(t, const SizedBox());
      await show(t, ReviewPane(session: s));
      expect(find.byTooltip('统一视图'), findsOneWidget);
      expect(find.byTooltip('关闭自动换行'), findsOneWidget);
      expect(find.byTooltip('展开全部'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), {'codex.ui.review'});
      expect(prefs.getStringList('codex.ui.review'), [
        'split',
        'wrap',
        'collapsed',
      ]);
    },
  );
  testWidgets(
    'without a diff, list the latest change per file across the workspace',
    (t) async {
      s.turns = [
        turn('a', 'earlier', ''),
        turn('b', 'second', ''),
        turn('c', 'second', ''),
      ];
      await show(t, ReviewPane(session: s));
      expect(find.text('earlier'), findsOneWidget);
      expect(find.text('second'), findsOneWidget);
      expect(find.text('2 个文件已更改'), findsOneWidget);
      s.turns.insert(0, turn('diff', 'with-diff'));
      s.emit();
      await t.pumpAndSettle();
      expect(find.text('with-diff'), findsOneWidget);
      expect(find.text('second'), findsNothing);
    },
  );
  testWidgets(
    'a stream update cannot authorize a patch if history changed behind the confirmation',
    (t) async {
      s.turns = [turn('t', 'file.txt')];
      await show(t, ReviewPane(session: s));
      api.bus.add({
        'type': 'codex/notification',
        'payload': {
          'method': 'turn/diff/updated',
          'params': {
            'threadId': 'A',
            'turnId': 't',
            'diff':
                '--- a/file.txt\n+++ b/file.txt\n@@ -1 +1 @@\n-before\n+after',
          },
        },
      });
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('撤销更改'));
      s.turns = [turn('t', 'new.txt')];
      s.emit();
      await tap(t, find.text('确认撤销'));
      expect(api.posts, isEmpty);
      expect(find.text('new.txt'), findsOneWidget);
    },
  );
  testWidgets(
    'preview recovers from errors, discards late data, and fits long file names',
    (t) async {
      final name = '${'x' * 230}.dart';
      file(name, utf8.encode('fresh'));
      api.pending = Completer<Uint8List>();
      await show(
        t,
        SizedBox(width: 280, height: 250, child: FilesPane(session: s)),
      );
      await t.tap(find.text(name));
      await t.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      final old = api.pending!;
      api.pending = Completer<Uint8List>();
      await t.tap(find.byTooltip('刷新预览'));
      await t.pump();
      api.pending!.completeError(const FormatException('preview error'));
      await t.pumpAndSettle();
      expect(find.textContaining('preview error'), findsOneWidget);
      api.pending = null;
      await tap(t, find.byTooltip('刷新预览'));
      old.complete(Uint8List.fromList(utf8.encode('stale')));
      await t.pumpAndSettle();
      expect(find.text('fresh'), findsOneWidget);
      expect(find.text('stale'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'embedded turn diffs display without items; invalid acknowledgements never toggle the action',
    (t) async {
      s.turns = [
        {
          'id': 't',
          'status': 'completed',
          'diff': '--- a/test\n+++ b/test\n@@ -1 +1 @@\n-old\n+new',
        },
      ];
      api.post = (_) async => {'ok': true, 'action': 'reapply'};
      await show(t, ReviewPane(session: s));
      expect(find.text('+new'), findsOneWidget);
      expect(
        t
            .widget<IconButton>(
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '撤销更改',
              ),
            )
            .onPressed,
        isNull,
      );
      s.turns = [turn('t', 'test')];
      s.emit();
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('撤销更改'));
      await tap(t, find.text('确认撤销'));
      expect(find.textContaining('未确认'), findsOneWidget);
      expect(find.byTooltip('重新应用更改'), findsNothing);
      expect(api.posts, hasLength(1));
    },
  );
  testWidgets(
    'native turn review can be reopened and never appears on a different thread',
    (t) async {
      s.turns = [
        {'id': 'stream', 'status': 'completed', 'items': []},
      ];
      await show(t, ReviewPane(session: s));
      api.bus.add({
        'type': 'codex/notification',
        'payload': {
          'method': 'turn/diff/updated',
          'params': {
            'threadId': 'A',
            'turnId': 'stream',
            'diff': '--- a/live.txt\n+++ b/live.txt\n@@ -1 +1 @@\n-old\n+new',
          },
        },
      });
      await t.pumpAndSettle();
      expect(find.text('live.txt'), findsOneWidget);
      await show(t, const SizedBox());
      await show(t, ReviewPane(session: s));
      expect(find.text('live.txt'), findsOneWidget);
      s.current = {'id': 'B', 'cwd': '/demo'};
      s.emit();
      await t.pumpAndSettle();
      expect(find.text('live.txt'), findsNothing);
    },
  );
} // tests
