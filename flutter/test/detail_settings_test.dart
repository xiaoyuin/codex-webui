import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/transcript.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'scenario.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'standard by default, remembers the three tiers and rejects invalid values',
    () async {
      SharedPreferences.setMockInitialValues({
        'codex.ui.conversationDetail': 'bogus',
      });
      final p = await Preferences.load();
      addTearDown(p.dispose);
      expect(p.conversationDetail, 'standard');
      for (final level in ['compact', 'detailed', 'standard']) {
        await p.setConversationDetail(level);
        final restored = await Preferences.load();
        expect(restored.conversationDetail, level);
        restored.dispose();
      }
      expect(() => p.setConversationDetail('anything'), throwsArgumentError);
    },
  );
  testWidgets(
    'an unfinished answer never shows worked footer or final copy buttons',
    (t) async {
      final api = Scenario();
      addTearDown(api.bus.close);
      Future<void> frame(String status) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Transcript(
                thread: Scenario.main,
                api: api,
                turns: [
                  {
                    'id': 'task',
                    'status': status,
                    'items': [
                      {
                        'id': 'test',
                        'type': 'commandExecution',
                        'command': 'flutter test',
                        'status': 'completed',
                      },
                      {'id': 'a', 'type': 'agentMessage', 'text': 'hello'},
                    ],
                  },
                ],
              ),
            ),
          ),
        );
      }

      await frame('inProgress');
      expect(find.text('hello'), findsOneWidget);
      expect(find.text('已工作'), findsNothing);
      expect(find.byTooltip('复制消息'), findsNothing);
      await frame('completed');
      expect(find.text('已工作'), findsOneWidget);
      expect(find.byTooltip('复制消息'), findsOneWidget);
    },
  );
}
