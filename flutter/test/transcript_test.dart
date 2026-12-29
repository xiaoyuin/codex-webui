import 'dart:convert';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/transcript.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart' show Math, MathStyle;
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

Widget chat(
  List<Obj> turns, {
  Channel? api,
  ValueChanged<String>? onAgent,
  ValueChanged<String>? onFile,
  ValueChanged<String>? onQuote,
  List<Obj> agents = const [],
}) => MaterialApp(
  home: Scaffold(
    body: Transcript(
      api: api ?? Scenario(),
      thread: Scenario.main,
      turns: turns,
      agents: agents,
      onAgent: onAgent,
      onFile: onFile,
      onQuote: onQuote,
    ),
  ),
);

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgaPj/HwAEggJ/59habAAAAABJRU5ErkJggg==';

class _ImageApi extends Scenario implements Bridge {
  final images = <(String, String, String)>[];
  @override
  Future<Uint8List> image(String id, String cwd, String path) async {
    images.add((id, cwd, path));
    return base64Decode(_png);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('uploaded file and image references are not chat prose', (
    t,
  ) async {
    final api = _ImageApi();
    await t.pumpWidget(
      chat([
        {
          'id': 't',
          'items': [
            {
              'type': 'userMessage',
              'content': [
                {
                  'type': 'text',
                  'text':
                      'Read this\nAttached file: "/work/tmp/attachment-xyz/photo.png"\nAttached file: "/work/tmp/attachment-987/report.pdf"',
                },
                {
                  'type': 'localImage',
                  'path': '/work/tmp/attachment-abc/second.jpg',
                },
              ],
            },
            {
              'type': 'userMessage',
              'content': [
                {
                  'type': 'text',
                  'text': 'Attached file: "/ordinary/manual.txt"',
                },
              ],
            },
          ],
        },
      ], api: api),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('/tmp/attachment-'), findsNothing);
    expect(find.text('Read this'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('Attached file: "/ordinary/manual.txt"'), findsOneWidget);
    expect(
      api.images.map((x) => x.$3),
      containsAll([
        '/work/tmp/attachment-xyz/photo.png',
        '/work/tmp/attachment-abc/second.jpg',
      ]),
    );
    await api.bus.close();
  });
  testWidgets('selection menu quotes just the selected text', (tester) async {
    final quotes = <String>[];
    await tester.pumpWidget(
      chat([
        {
          'id': 'q',
          'items': [
            {'type': 'agentMessage', 'text': 'quote this snippet'},
          ],
        },
      ], onQuote: quotes.add),
    );
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(
      tester.getTopLeft(find.text('quote this snippet')) + const Offset(18, 12),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(find.text('引用所选内容'), findsOneWidget);
    await tester.tap(find.text('引用所选内容'));
    await tester.pumpAndSettle();
    expect(quotes, ['quote']);
  });
  testWidgets(
    'agent snapshot can settle spawn, but never overwrites a newer event',
    (tester) async {
      final api = Scenario();
      Widget page(bool updated) => chat(
        [
          {
            'id': 't',
            'items': [
              {
                'type': 'collabAgentToolCall',
                'tool': 'spawnAgent',
                'receiverThreadIds': ['c'],
                'status': 'completed',
              },
              if (updated)
                {
                  'type': 'collabAgentToolCall',
                  'tool': 'wait',
                  'agentsStates': {
                    'c': {
                      'status': 'errored',
                      'message':
                          'failure<oai-mem-citation>private</oai-mem-citation>',
                    },
                  },
                },
            ],
          },
        ],
        agents: [Scenario.child],
        api: api,
      );
      await tester.pumpWidget(page(false));
      await tester.tap(find.text('1 个子 Agent · 1 运行中'));
      await tester.pumpAndSettle();
      expect(find.text('1 个子 Agent · 1 已完成'), findsOneWidget);
      await tester.pumpWidget(page(true));
      await tester.pumpAndSettle();
      expect(find.text('1 个子 Agent · 1 失败'), findsOneWidget);
      expect(find.text('failure'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(api.log, hasLength(1));
    },
  );
  testWidgets(
    'narrow width: list, formula in a table, nested quote, inactive links',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final api = _ImageApi();
      await tester.pumpWidget(
        chat([
          {
            'items': [
              {
                'type': 'agentMessage',
                'text':
                    '3. item\n4. second\n\n> nested\n\n| Expr | Link |\n| --- | --- |\n'
                    r'| $x^2$ | [doc](file:///work/note.txt) |'
                    '\n\n![bad](javascript:bad) ![unsafe](//example.invalid/a.png)\n\n`**不该加粗**`',
              },
            ],
          },
        ], api: api),
      );
      await tester.pumpAndSettle();
      expect(find.text('3.  '), findsOneWidget);
      expect(find.text('nested'), findsOneWidget);
      expect(find.byType(Math), findsOneWidget);
      expect(find.text('**不该加粗**'), findsOneWidget);
      expect(api.images, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'unrelated refresh reuses formulas and keeps the latest callback',
    (tester) async {
      final api = Scenario(), files = <String>[];
      final turns = <Obj>[
        {
          'id': 'stable',
          'items': [
            {
              'type': 'agentMessage',
              'text': r'\(x\) [note](file:///work/note.txt)',
            },
          ],
        },
      ];
      await tester.pumpWidget(
        chat(turns, api: api, onFile: (_) => fail('stale callback')),
      );
      final math = tester.widget<Math>(find.byType(Math));
      await tester.pumpWidget(chat(turns, api: api, onFile: files.add));
      expect(tester.widget<Math>(find.byType(Math)), same(math));
      await tester.tap(find.text('note'));
      expect(files, ['/work/note.txt']);
    },
  );
  testWidgets(
    'long tool logs start with bounded preview; full output is opt-in',
    (tester) async {
      final body = 'prefix${'a' * 42000}tail';
      await tester.pumpWidget(
        chat([
          {
            'id': 'large',
            'items': [
              {
                'type': 'commandExecution',
                'command': 'build',
                'aggregatedOutput': body,
              },
            ],
          },
        ]),
      );
      await tester.tap(find.textContaining('build'));
      await tester.pumpAndSettle();
      expect(find.textContaining('prefix'), findsOneWidget);
      expect(find.textContaining(body), findsNothing);
      await tester.tap(find.text('显示全部'));
      await tester.pumpAndSettle();
      expect(find.textContaining(body), findsOneWidget);
    },
  );
  testWidgets(
    'coalesces streamed items without hiding distinct phases; simple reads omit file contents',
    (tester) async {
      await tester.pumpWidget(
        chat([
          {
            'id': 't',
            'items': [
              {'id': 'msg_1', 'type': 'agentMessage', 'text': 'answer'},
              {'id': 'item-1', 'type': 'agentMessage', 'text': 'answer'},
              {
                'id': 'item-2',
                'type': 'agentMessage',
                'phase': 'commentary',
                'text': 'answer',
              },
              {
                'id': 'read',
                'type': 'commandExecution',
                'command': 'cat config.md',
                'aggregatedOutput': 'do not repeat',
              },
              {
                'id': 'r',
                'type': 'reasoning',
                'status': 'inProgress',
                'summary': ['reviewed'],
              },
              {
                'id': 'r',
                'type': 'reasoning',
                'status': 'completed',
                'summary': [],
              },
              {
                'id': 'run',
                'type': 'commandExecution',
                'command': 'ls | wc -l',
                'status': 'inProgress',
              },
              {
                'id': 'run',
                'type': 'commandExecution',
                'command': 'ls | wc -l',
                'status': 'completed',
                'aggregatedOutput': 'items counted',
              },
            ],
          },
        ]),
      );
      expect(find.text('answer'), findsNWidgets(2));
      expect(find.text('已读取  config.md'), findsOneWidget);
      expect(find.textContaining('do not repeat'), findsNothing);
      expect(find.text('reviewed'), findsNothing);
      await tester.tap(find.text('思考'));
      await tester.pumpAndSettle();
      expect(find.text('reviewed'), findsOneWidget);
      await tester.tap(find.textContaining('ls | wc'));
      await tester.pumpAndSettle();
      expect(find.textContaining('items counted'), findsOneWidget);
    },
  );
  testWidgets(
    'local and generated images deduplicate references; remote images never auto-load',
    (tester) async {
      final api = _ImageApi();
      await tester.pumpWidget(
        chat([
          {
            'id': 'images',
            'items': [
              {
                'type': 'imageGeneration',
                'result': _png,
                'savedPath': '/work/unneeded.png',
              },
              {'type': 'imageGeneration', 'status': 'inProgress'},
              {'type': 'imageGeneration', 'status': 'failed'},
              {'type': 'imageGeneration', 'savedPath': '/work/saved.png'},
              {
                'type': 'imageView',
                'imagePaths': ['/work/seen.webp', '/work/seen.webp'],
              },
              {
                'type': 'userMessage',
                'content': [
                  {
                    'type': 'text',
                    'text': 'Attached file: "/work/tmp/attachment-ab/pic.png"',
                  },
                ],
              },
              {
                'type': 'agentMessage',
                'cwd': '/work',
                'content': [
                  {
                    'type': 'text',
                    'text':
                        '![screen](sandbox:/work/app.png) ![remote](https://example.invalid/remote.jpg)',
                  },
                  {'type': 'image', 'path': '/work/app.png'},
                  {
                    'type': 'output_image',
                    'image_url': {'url': '/work/b.png'},
                  },
                ],
              },
            ],
          },
        ], api: api),
      );
      await tester.pumpAndSettle();
      expect(find.text('正在生成图片…'), findsOneWidget);
      expect(find.text('图片生成失败'), findsOneWidget);
      expect(api.images.map((v) => v.$3), isNot(contains('/work/seen.webp')));
      await tester.ensureVisible(find.text('查看图片'));
      await tester.tap(find.text('查看图片'));
      await tester.pumpAndSettle();
      expect(
        api.images.map((v) => v.$3),
        unorderedEquals([
          '/work/saved.png',
          '/work/seen.webp',
          '/work/tmp/attachment-ab/pic.png',
          '/work/app.png',
          '/work/b.png',
        ]),
      );
      expect(api.images.where((v) => v.$3 == '/work/app.png').single, (
        'a',
        '/work',
        '/work/app.png',
      ));
      expect(find.byType(Image), findsNWidgets(6));
      expect(find.textContaining('remote'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(find.byType(Image).last);
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
    },
  );
  testWidgets('files and quote stay in-app; web links require confirmation', (
    tester,
  ) async {
    final files = <String>[], quotes = <String>[];
    const message =
        '[app.js](/work/app.js:186-199) [report](sandbox:/work/report%20one.pdf) [docs](https://example.invalid/docs) [unsafe](javascript:alert(1))\n\n:codex-file-citation{path="/work/旅行 计划.xlsx" purpose="output"}';
    await tester.pumpWidget(
      chat(
        [
          {
            'id': 'l',
            'items': [
              {
                'type': 'agentMessage',
                'text': '$message\n<oai-mem-citation>private',
              },
            ],
          },
        ],
        onFile: files.add,
        onQuote: quotes.add,
      ),
    );
    expect(files, isEmpty);
    expect(quotes, isEmpty);
    expect(find.textContaining('example.invalid'), findsNothing);
    for (final label in ['app.js', 'report', '旅行 计划.xlsx']) {
      await tester.tap(find.text(label));
    }
    expect(files, ['/work/app.js', '/work/report one.pdf', '/work/旅行 计划.xlsx']);
    await tester.tap(find.byTooltip('引用'));
    expect(quotes, [message]);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    expect(find.text('https://example.invalid/docs'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('javascript:'), findsNothing);
  });
  testWidgets(
    'GFM blocks, CJK, structured text, inline and display math stay out of code',
    (tester) async {
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        chat([
          {
            'id': 'm',
            'items': [
              {
                'type': 'agentMessage',
                'content': [
                  {'text': '## Title\n\n原**“重点”**后文\n\n> quote\n\n'},
                  {
                    'value':
                        '| Key | Value |\n| --- | ---: |\n| test | ok |\n\n',
                  },
                  {
                    'content':
                        r'Inline $E=mc^2$, \(a\), $5 and $10. `\(x\)`'
                        '\n\n'
                        r'$$\int_0^1 x^2 dx$$'
                        '\n\n'
                        r'\['
                        '\n'
                        r'\rho=\frac{|I|}{I_{\mathrm{lim}}}'
                        '\n'
                        r'\]'
                        '\n\n',
                  },
                  '```ts\nconst x = 1 < 2; // '
                      r'\[y\]'
                      '\n```\n<oai-mem-citation>SECRET</oai-mem-citation>',
                ],
              },
            ],
          },
        ]),
      );
      expect(find.text('Title'), findsOneWidget);
      expect(find.text('原“重点”后文'), findsOneWidget);
      expect(find.text('quote'), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(find.textContaining('SECRET'), findsNothing);
      expect(find.textContaining(r'$5 and $10'), findsOneWidget);
      expect(find.textContaining(r'\(x\)'), findsOneWidget);
      expect(
        tester.widgetList<Math>(find.byType(Math)).map((w) => w.mathStyle),
        [MathStyle.text, MathStyle.text, MathStyle.display, MathStyle.display],
      );
      final code = tester.widget<Text>(find.textContaining('const x'));
      expect((code.textSpan! as TextSpan).children!.length, greaterThan(1));
      await tester.tap(find.byTooltip('复制代码'));
      await tester.pump();
      expect(copied, r'const x = 1 < 2; // \[y\]');
    },
  );
  testWidgets(
    'activity groups keep commands, tool output and file diffs lazy and distinct',
    (tester) async {
      final files = <String>[];
      await tester.pumpWidget(
        chat([
          {
            'id': 't',
            'durationMs': 67000,
            'items': [
              {'type': 'agentMessage', 'text': 'finished'},
              {
                'type': 'commandExecution',
                'commandActions': [
                  {'command': 'test foo'},
                ],
                'output': {'aggregatedOutput': 'missing foo', 'exitCode': 1},
                'status': 'failed',
              },
              {
                'type': 'dynamicToolCall',
                'tool': 'lookup',
                'contentItems': [
                  {'type': 'inputText', 'text': 'found'},
                ],
              },
              {
                'type': 'fileChange',
                'changes': [
                  {
                    'filePath': 'lib/foo.dart',
                    'kind': {'type': 'update'},
                    'unified_diff': '@@ -1 +1 @@\n-old\n+new',
                  },
                ],
              },
            ],
          },
        ], onFile: files.add),
      );
      expect(find.text('已工作 1m 7s'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('finished')).dy,
        greaterThan(tester.getTopLeft(find.text('已工作 1m 7s')).dy),
      );
      expect(find.textContaining('终端  失败  test foo'), findsOneWidget);
      expect(find.text('found'), findsNothing);
      expect(find.textContaining('-old\n+new'), findsNothing);
      expect(find.textContaining('missing foo'), findsNothing);
      await tester.tap(find.textContaining('test foo'));
      await tester.pumpAndSettle();
      expect(find.textContaining('missing foo'), findsOneWidget);
      expect(find.text('退出码 1'), findsOneWidget);
      await tester.tap(find.textContaining('lookup'));
      await tester.pumpAndSettle();
      expect(find.text('found'), findsOneWidget);
      await tester.tap(find.textContaining('文件修改').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('-old\n+new'), findsOneWidget);
      await tester.tap(find.text('lib/foo.dart'));
      expect(files, ['lib/foo.dart']);
    },
  );
  testWidgets('reasoning, plan and MCP tool details, errors and compaction', (
    tester,
  ) async {
    await tester.pumpWidget(
      chat([
        {
          'id': 't',
          'error': {'message': 'broken'},
          'items': [
            {'type': 'contextCompaction'},
            {'type': 'reasoning', 'summary': []},
            {
              'type': 'reasoning',
              'status': 'inProgress',
              'content': ['**running**'],
            },
            {'type': 'plan', 'text': '- next step', 'status': 'inProgress'},
            {
              'type': 'mcpToolCall',
              'server': 'mock',
              'tool': 'get',
              'result': {'ok': true},
            },
          ],
        },
      ]),
    );
    expect(find.text('上下文已压缩'), findsOneWidget);
    expect(find.text('running'), findsNothing);
    expect(find.textContaining('思考'), findsOneWidget);
    await tester.tap(find.textContaining('思考'));
    await tester.pumpAndSettle();
    expect(find.text('running'), findsOneWidget);
    expect(find.text('本轮失败：broken'), findsOneWidget);
    await tester.tap(find.textContaining('计划').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('next step'), findsOneWidget);
    await tester.tap(find.textContaining('mock'));
    await tester.pumpAndSettle();
    expect(find.textContaining('"ok": true'), findsOneWidget);
  });
  testWidgets('loads missing child summary only on expand and opens its id', (
    tester,
  ) async {
    final api = Scenario(), opened = <String>[];
    await tester.pumpWidget(
      chat(
        [
          {
            'id': 'workers',
            'items': [
              {
                'type': 'subAgentActivity',
                'agentThreadId': 'c',
                'kind': 'completed',
              },
            ],
          },
        ],
        api: api,
        agents: [Scenario.child],
        onAgent: opened.add,
      ),
    );
    expect(api.log, isEmpty);
    await tester.tap(find.text('1 个子 Agent · 1 已完成'));
    await tester.pumpAndSettle();
    expect(find.text('核对手机聊天页面布局'), findsOneWidget);
    expect(find.text('已确认输入框与消息没有重叠。'), findsOneWidget);
    expect(api.log.single.$2['threadId'], 'c');
    await tester.tap(find.text('Lin'));
    expect(opened, ['c']);
  });
  testWidgets('merges workers per turn and ignores repeated waits and self', (
    tester,
  ) async {
    const wait = {
      'type': 'collabAgentToolCall',
      'tool': 'wait',
      'status': 'completed',
      'receiverThreadIds': ['c'],
    };
    await tester.pumpWidget(
      chat([
        {
          'id': 'one',
          'items': [
            {
              'type': 'collabAgentToolCall',
              'tool': 'spawnAgent',
              'prompt': 'check data',
              'agentPath': 'root/test_helper',
              'receiverThreadIds': ['c', 'a'],
              'senderThreadId': 'a',
            },
            wait,
            wait,
            {
              'type': 'collabAgentToolCall',
              'agentsStates': {
                'c': {'status': 'completed', 'message': 'data OK'},
              },
            },
            wait,
          ],
        },
        {
          'id': 'two',
          'items': [
            {
              'type': 'subAgentActivity',
              'agentThreadId': 'c',
              'kind': 'started',
            },
            wait,
          ],
        },
      ]),
    );
    expect(find.text('1 个子 Agent · 1 运行中'), findsOneWidget);
    expect(find.text('check data'), findsNothing);
    await tester.tap(find.text('1 个子 Agent · 1 已完成'));
    await tester.pumpAndSettle();
    for (final label in ['test helper', 'check data', 'data OK', '已完成']) {
      expect(find.text(label), findsOneWidget);
    }
  });
}
