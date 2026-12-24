import 'package:flutter_test/flutter_test.dart' hide completion;
import 'package:codex_webui/commands.dart';

void main() {
  test(
    'catalog, contextual search and editing ranges match the web client',
    () {
      expect(commandMatches('/co', 3, active: false), isEmpty);
      expect(commandMatches('/co', 3, active: true).single, 'compact');
      expect(commandMatches(' /', 2, active: true).length, 8);
      expect(commandMatches('abc /', 5, active: true), isEmpty);
      expect(completion('before @src after', 11)?.query, 'src');
      expect(completion('mail@x', 6), isNull);
      expect(completion('x @', 3)?.start, 2);
      expect(completion('/compact and', 12), isNull);
    },
  );
  test('selection of an approval cannot widen the offered scope', () {
    expect(
      approvalChoices({
        'method': 'item/commandExecution/requestApproval',
        'params': {
          'availableDecisions': ['decline'],
        },
      }).values.single,
      {'decision': 'decline'},
    );
    final p = {
      'network': {'enabled': true},
    };
    final options = approvalChoices({
      'method': 'item/permissions/requestApproval',
      'params': {'permissions': p},
    });
    expect(options['仅允许本次'], {
      'permissions': p,
      'scope': 'turn',
      'strictAutoReview': false,
    });
    expect(options['本会话允许']?['scope'], 'session');
    expect(options['拒绝'], {'permissions': {}, 'scope': 'turn'});
    expect(approvalChoices({'method': 'other', 'params': {}}), isEmpty);
  });
}
