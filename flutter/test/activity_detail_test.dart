import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/transcript.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

Obj command(String id, String command, {String status = 'completed'}) => {
  'id': id,
  'type': 'commandExecution',
  'command': command,
  'status': status,
  'aggregatedOutput': 'output for $id',
};

void main() {
  late Scenario api;
  setUp(() => api = Scenario());
  tearDown(() => api.bus.close());
  Widget chat(
    List<Obj> items, {
    String detail = 'standard',
    bool english = false,
    String thread = 'a',
    String turn = 't',
  }) => MaterialApp(
    home: Scaffold(
      body: Transcript(
        api: api,
        thread: {'id': thread},
        turns: [
          {'id': turn, 'items': items},
        ],
        detail: detail,
        english: english,
      ),
    ),
  );

  testWidgets('only a tap reveals thought summaries, even while streaming', (
    t,
  ) async {
    Widget frame(String state, String summary) => chat([
      {
        'type': 'reasoning',
        'id': 'r',
        'summary': [summary],
        'status': state,
      },
      if (state == 'completed') command('cmd', 'pwd'),
    ]);
    await t.pumpWidget(frame('inProgress', 'draft'));
    expect(find.text('draft'), findsNothing);
    await t.tap(find.textContaining('思考'));
    await t.pump();
    expect(find.text('draft'), findsOneWidget);
    await t.pumpWidget(frame('completed', 'reviewed'));
    expect(find.text('reviewed'), findsOneWidget);
    expect(find.textContaining('output for cmd'), findsNothing);
    await t.tap(find.textContaining('思考'));
    await t.pumpWidget(frame('inProgress', 'revision'));
    expect(find.text('revision'), findsNothing);
  });

  testWidgets('an empty thought finishing cannot reset a later tool', (
    t,
  ) async {
    Widget frame(String state) => chat([
      {'type': 'reasoning', 'id': 'empty', 'status': state},
      command('job', 'make'),
    ]);
    await t.pumpWidget(frame('running'));
    await t.tap(find.textContaining('make'));
    await t.pump();
    expect(find.textContaining('output for job'), findsOneWidget);
    await t.pumpWidget(frame('completed'));
    expect(find.textContaining('output for job'), findsOneWidget);
  });

  for (final collapse in [false, true]) {
    testWidgets(
      'compact group stays ${collapse ? 'closed' : 'open'} when an empty thought ends',
      (t) async {
        Widget frame(String state, {String turn = 't'}) => chat(
          [
            {'type': 'reasoning', 'id': 'empty', 'status': state},
            command('job', 'make'),
            {
              'type': 'agentMessage',
              'id': 'break',
              'phase': 'commentary',
              'text': 'progress',
            },
            command('other', 'pwd'),
          ],
          detail: 'compact',
          turn: turn,
        );
        await t.pumpWidget(frame('running'));
        final group = find.textContaining('2 项活动');
        await t.tap(group);
        await t.pump();
        expect(find.textContaining('make'), findsOneWidget);
        if (collapse) {
          await t.tap(find.textContaining('make'));
          await t.pump();
          await t.tap(group);
          await t.pump();
        }
        await t.pumpWidget(frame('completed'));
        expect(
          find.textContaining('make'),
          collapse ? findsNothing : findsOneWidget,
        );
        expect(find.textContaining('output for job'), findsNothing);
        expect(find.textContaining('pwd'), findsNothing);
        await t.pumpWidget(frame('completed', turn: 'other'));
        expect(find.textContaining('make'), findsNothing);
      },
    );
  }

  testWidgets('standard groups adjacent exploration, not the whole timeline', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(280, 700));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final read = command('read', 'cat ${'long/' * 15}notes.md');
    Widget frame(List<Obj> events) => chat([
      {'type': 'agentMessage', 'phase': 'commentary', 'text': 'progress'},
      read,
      ...events,
      {'type': 'agentMessage', 'text': 'finished'},
    ]);
    await t.pumpWidget(frame([]));
    final before = t.getTopLeft(find.text('progress'));
    final search = command('search', 'rg target lib', status: 'running');
    await t.pumpWidget(frame([search]));
    expect(find.textContaining('1 次读取 · 1 次搜索'), findsOneWidget);
    expect(find.textContaining('notes.md'), findsNothing);
    expect(t.getTopLeft(find.text('progress')), before);
    await t.pumpWidget(
      frame([
        {...search, 'status': 'completed'},
      ]),
    );
    expect(t.getTopLeft(find.text('progress')), before);
    await t.pumpWidget(
      frame([
        search,
        command('build', 'flutter test'),
        command('tail', 'cat end.txt'),
      ]),
    );
    expect(find.text('已读取  end.txt'), findsOneWidget);
    expect(find.textContaining('flutter test'), findsOneWidget);
    expect(find.text('finished'), findsOneWidget);
    await t.tap(find.textContaining('1 次读取'));
    await t.pump();
    await t.tap(find.textContaining('notes.md'));
    await t.pump();
    expect(find.textContaining('cat long/'), findsOneWidget);
    expect(find.textContaining('output for read'), findsNothing);
    expect(find.textContaining('target'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'compact keeps one summary through completion; details are opt-in',
    (t) async {
      final items = [
        command('a', 'cat one'),
        command('b', 'rg foo', status: 'failed'),
        command('c', 'pwd', status: 'running'),
      ];
      await t.pumpWidget(chat([items.first], detail: 'compact'));
      expect(find.textContaining('1 项活动'), findsOneWidget);
      expect(find.textContaining('cat one'), findsNothing);
      await t.pumpWidget(chat(items, detail: 'compact'));
      expect(find.textContaining('3 项活动 · 1 失败'), findsOneWidget);
      expect(find.textContaining('foo'), findsNothing);
      expect(find.textContaining('pwd'), findsNothing);
      await t.tap(find.textContaining('3 项活动'));
      await t.pump();
      expect(find.textContaining('output for b'), findsNothing);
      await t.tap(find.textContaining('rg foo'));
      await t.pump();
      await t.pumpWidget(
        chat([...items.take(2), command('c', 'pwd')], detail: 'compact'),
      );
      expect(find.textContaining('output for b'), findsOneWidget);
      expect(find.textContaining('output for c'), findsNothing);
      expect(find.text('已读取  one'), findsOneWidget);
    },
  );

  testWidgets(
    'detailed lists every action and keeps metadata and output lazy',
    (t) async {
      final tool = <String, dynamic>{
        'type': 'mcpToolCall',
        'tool': 'lookup',
        'arguments': {'key': 'sample'},
        'result': 'matched',
      };
      final items = [
        command('a', 'cat one'),
        command('b', 'rg target'),
        {'id': 'web', 'type': 'webSearch', 'query': 'a very long query'},
        {...tool, 'id': 'l'},
        {...tool, 'id': 'r'},
      ];
      await t.pumpWidget(chat(items, detail: 'detailed', english: true));
      expect(find.text('Read  one'), findsOneWidget);
      expect(find.text('Searched  target'), findsOneWidget);
      expect(find.textContaining('lookup'), findsNWidgets(2));
      expect(find.textContaining('sample'), findsNothing);
      expect(find.text('matched'), findsNothing);
      await t.tap(find.textContaining('lookup').first);
      await t.pump();
      expect(find.text('Arguments'), findsOneWidget);
      expect(find.textContaining('sample'), findsOneWidget);
      expect(find.text('matched'), findsOneWidget);
      await t.tap(find.textContaining('a very long query'));
      await t.pump();
      expect(find.text('a very long query'), findsOneWidget);
      await t.pumpWidget(chat(items, english: true));
      expect(find.textContaining('1 read · 2 searches'), findsOneWidget);
      expect(find.textContaining('2 calls'), findsOneWidget);
    },
  );

  testWidgets(
    'structured exploration keeps paths and queries, not file contents',
    (t) async {
      await t.pumpWidget(
        chat([
          {
            'type': 'commandExecution',
            'id': 'read',
            'commandActions': [
              {'type': 'read', 'name': 'README', 'path': '/work/README'},
            ],
            'aggregatedOutput': 'file body',
          },
          {
            'type': 'webSearch',
            'id': 'web',
            'action': {
              'type': 'search',
              'queries': ['apple', 'orange'],
            },
          },
        ]),
      );
      expect(find.textContaining('1 次读取 · 1 次搜索'), findsOneWidget);
      await t.tap(find.textContaining('1 次读取'));
      await t.pump();
      await t.tap(find.textContaining('README'));
      await t.pump();
      expect(find.textContaining('/work/README'), findsOneWidget);
      expect(find.textContaining('file body'), findsNothing);
      await t.tap(find.textContaining('apple'));
      await t.pump();
      expect(find.textContaining('orange'), findsOneWidget);
    },
  );

  testWidgets(
    'show all survives output deltas and single to grouped promotion',
    (t) async {
      final log = 'prefix${'x' * 40000}tail';
      Widget frame(String delta, {bool grouped = false}) => chat([
        {
          ...command('job', 'make', status: 'running'),
          'aggregatedOutput': '$log$delta',
        },
        if (grouped) command('other', 'make test'),
      ], english: true);
      await t.pumpWidget(frame(''));
      await t.tap(find.textContaining('make'));
      await t.pump();
      await t.tap(find.text('Show all'));
      await t.pumpWidget(frame('updated'));
      expect(find.textContaining('${log}updated'), findsOneWidget);
      await t.pumpWidget(frame('finished', grouped: true));
      expect(find.textContaining('${log}finished'), findsOneWidget);
      expect(find.textContaining('output for other'), findsNothing);
    },
  );

  testWidgets(
    'open command survives grouping, failure, next action and recycling',
    (t) async {
      final first = command('one', 'make', status: 'running');
      final second = command('two', 'make test', status: 'running');
      final items = [
        {...first, 'status': 'failed', 'exitCode': 1},
        second,
      ];
      await t.pumpWidget(chat([first]));
      await t.tap(find.textContaining('make'));
      await t.pump();
      await t.pumpWidget(chat(items));
      expect(find.textContaining('output for one'), findsOneWidget);
      expect(find.textContaining('output for two'), findsNothing);
      expect(find.text('退出码 1'), findsOneWidget);
      expect(find.textContaining('2 条命令'), findsOneWidget);
      await t.tap(find.textContaining('2 条命令'));
      await t.pumpWidget(chat([...items, command('three', 'pwd')]));
      expect(find.textContaining('output for one'), findsNothing);
      expect(find.textContaining('1 失败'), findsOneWidget);
      await t.tap(find.textContaining('3 条命令'));
      await t.pump();
      expect(find.textContaining('output for one'), findsOneWidget);
      await t.pumpWidget(chat(items, thread: 'other'));
      expect(find.textContaining('output for one'), findsNothing);
      await t.pumpWidget(chat(items, turn: 'other'));
      expect(find.textContaining('output for one'), findsNothing);
      await t.pumpWidget(chat(items));
      expect(find.textContaining('output for one'), findsOneWidget);
    },
  );
}
