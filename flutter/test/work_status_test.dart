import 'package:codex_webui/session.dart';
import 'package:codex_webui/work_status.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

void main() {
  test(
    'reply deltas keep the writing label only until item completion',
    () async {
      final api = Scenario();
      final session = Session(api, {});
      addTearDown(() async {
        session.dispose();
        await api.bus.close();
      });
      await session.load();
      await session.open(Scenario.main);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'live', 'status': 'inProgress'},
      });
      const turn = {'threadId': 'a', 'turnId': 'live'};
      const message = {
        'id': 'reply',
        'type': 'agentMessage',
        'phase': 'commentary',
      };
      String? label() => workLabel(session.turns, session.turn, english: true);
      void delta(String text) => api.notify('item/agentMessage/delta', {
        ...turn,
        'itemId': 'reply',
        'delta': text,
      });
      api.notify('item/started', {
        ...turn,
        'item': {...message, 'status': 'inProgress'},
      });
      expect(label(), 'Writing a reply');
      delta('Hel');
      expect(label(), 'Writing a reply');
      delta('lo');
      expect(label(), 'Writing a reply');
      final reply = rows(session.turns.last['items']).single;
      expect(reply['text'], 'Hello');
      expect(reply['phase'], 'commentary');
      api.notify('item/completed', {
        ...turn,
        'item': {...message, 'text': 'Hello'},
      });
      expect(session.turn, 'live');
      expect(label(), isNull);
      delta('late');
      expect(label(), isNull);
      api.notify('item/agentMessage/delta', {
        ...turn,
        'itemId': 'next',
        'delta': 'new reply',
      });
      expect(label(), 'Writing a reply');
      api.notify('item/completed', {
        ...turn,
        'item': rows(session.turns.last['items']).last,
      });
      expect(label(), isNull);
    },
  );

  test(
    'status derives from the current action only; no arbitrary shell or arguments',
    () {
      String? describe(Map<String, dynamic> item) => workLabel(
        [
          {
            'id': 'a',
            'items': [item],
          },
        ],
        'a',
        english: false,
      );
      expect(
        describe({
          'type': 'commandExecution',
          'status': 'inProgress',
          'command': 'flutter test test/example.dart',
        }),
        '正在运行测试',
      );
      expect(
        describe({
          'type': 'commandExecution',
          'status': 'completed',
          'command': 'flutter test',
        }),
        isNull,
      );
      expect(
        describe({
          'type': 'commandExecution',
          'status': 'inProgress',
          'command': 'cat /work/src/main.dart',
        }),
        '正在读取 main.dart',
      );
      expect(
        describe({
          'type': 'commandExecution',
          'status': 'inProgress',
          'command': 'curl -H private https://example.org',
        }),
        '正在运行命令',
      );
      expect(
        workLabel(
          [
            {
              'id': 'b',
              'items': [
                {'type': 'webSearch', 'status': 'inProgress'},
              ],
            },
          ],
          'a',
          english: false,
        ),
        isNull,
      );
    },
  );
  testWidgets(
    'quiet animated text, same size across phases, reduced motion stops the effect',
    (t) async {
      Future<void> show(bool reduced, String text) async {
        await t.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(disableAnimations: reduced),
              child: Scaffold(
                body: SizedBox(width: 155, child: WorkStatus(text)),
              ),
            ),
          ),
        );
      }

      await show(false, 'Working');
      final size = t.getSize(find.byType(WorkStatus));
      expect(find.byType(ShaderMask), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await t.pump(const Duration(milliseconds: 800));
      await show(
        false,
        'Running an extremely long command that cannot possibly fit',
      );
      expect(t.getSize(find.byType(WorkStatus)), size);
      expect(t.takeException(), isNull);
      await show(true, 'Working');
      expect(find.byType(ShaderMask), findsNothing);
      await t.pumpAndSettle();
      expect(find.text('Working'), findsOneWidget);
    },
  );
}
