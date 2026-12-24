import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/live_items.dart';
import 'package:codex_webui/session.dart';
import 'scenario.dart';

void main() {
  test(
    'incremental item and rename events stay in the matching main thread',
    () async {
      final api = Scenario();
      final s = Session(api, {});
      addTearDown(() async {
        s.dispose();
        await api.bus.close();
      });
      await s.load();
      await s.open(Scenario.main);
      api.notify('thread/name/updated', {'threadId': 'a', 'name': 'Renamed'});
      expect(s.current!['name'], 'Renamed');
      api.notify('thread/started', {
        'thread': {'id': 'k', 'name': 'Created'},
      });
      expect(s.threads.where((e) => e['id'] == 'k').length, 1);
      api.notify('thread/started', {
        'thread': {'id': 'sub', 'parentThreadId': 'a'},
      });
      expect(s.threads.any((e) => e['id'] == 'sub'), false);
      api.notify('turn/started', {
        'threadId': 'a',
        'turn': {'id': 'live', 'status': 'inProgress'},
      });
      for (final id in ['a', 'b']) {
        api.notify('item/commandExecution/outputDelta', {
          'threadId': id,
          'turnId': 'live',
          'itemId': 'one',
          'delta': 'hello $id',
        });
      }
      expect(rows(s.turns.last['items']).single['aggregatedOutput'], 'hello a');
    },
  );
  test(
    'reasoning delta keeps parts distinct, command output is not assistant prose',
    () {
      final a = liveItem(
        'item/reasoning/summaryPartAdded',
        {'summaryIndex': 0},
        null,
        'a',
      );
      final b = liveItem(
        'item/reasoning/summaryTextDelta',
        {'summaryIndex': 0, 'delta': 'first'},
        a,
        'a',
      );
      final c = liveItem(
        'item/reasoning/summaryTextDelta',
        {'summaryIndex': 1, 'delta': 'second'},
        b,
        'a',
      );
      expect(c['summary'], ['first', 'second']);
      expect(b['summary'], ['first']);
      final cmd = liveItem(
        'item/commandExecution/outputDelta',
        {'delta': 'ok'},
        {'type': 'commandExecution', 'command': 'date', 'id': 'exec'},
        'exec',
      );
      expect(cmd['aggregatedOutput'], 'ok');
      expect(cmd['command'], 'date');
      final updated = liveItem(
        'item/fileChange/patchUpdated',
        {
          'changes': [
            {'path': 'file'},
          ],
        },
        null,
        'edit',
      );
      expect(updated['type'], 'fileChange');
      expect(updated['changes'], hasLength(1));
    },
  );
  test('survives unknown or extremely sparse data without inflating lists', () {
    final result = liveItem(
      'item/reasoning/textDelta',
      {'contentIndex': 999999999, 'delta': 'text'},
      null,
      'id',
    );
    expect(result['content'] ?? [], isEmpty);
  });
}
