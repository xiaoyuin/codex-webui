import 'package:codex_webui/transcript.dart';
import 'package:codex_webui/diagram.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

void main() {
  test(
    'supports Mermaid, Mermaid flowchart fences, and classic flowchart.js; refuses active links and external controls',
    () {
      expect(
        diagramKind('mermaid', 'sequenceDiagram\nA->>B: hello'),
        'mermaid',
      );
      expect(diagramKind('FLOWCHART', 'flowchart LR\n A --> B'), 'mermaid');
      expect(
        diagramKind('flowchart', 'st=>start: Begin\ne=>end: Done\nst->e'),
        'classic',
      );
      expect(
        diagramKind('flow', 'st=>start: Begin\ne=>end: Done\nst->e'),
        'classic',
      );
      expect(diagramKind('dart', 'flowchart TD\nA-->B'), isNull);
      for (final content in [
        '%%{init: {}}%%\ngraph LR\nA-->B',
        'graph LR\nclick A callback',
        'graph LR\nA[<img src="https://x">]',
        '---\nconfig: {}\n---\ngraph LR\nA-->B',
        'x' * 50000,
      ]) {
        expect(diagramKind('mermaid', content), isNull);
      }
    },
  );
  testWidgets('diagram preview and source toggle; ordinary code untouched', (
    t,
  ) async {
    final api = Scenario();
    addTearDown(api.bus.close);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Transcript(
            api: api,
            thread: Scenario.main,
            turns: [
              {
                'id': 't',
                'items': [
                  {
                    'id': 'r',
                    'type': 'agentMessage',
                    'text':
                        '```mermaid\ngraph TD\nA-->B\n```\n\n```dart\nprint(1);\n```',
                  },
                ],
              },
            ],
          ),
        ),
      ),
    );
    expect(find.byType(Diagram), findsOneWidget);
    expect(find.text('dart'), findsOneWidget);
    expect(find.text('Mermaid'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.tap(find.byTooltip('查看源码'));
    await t.pump();
    expect(find.text('mermaid'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
