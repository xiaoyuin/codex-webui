import 'package:codex_webui/file_actions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('chat file link resolves inside the active workspace only', () {
    expect(
      fileReference('/project', 'lib/app.dart:32:1'),
      '/project/lib/app.dart',
    );
    expect(fileReference('/project', '/project/a.md#L8'), '/project/a.md');
    for (final path in [
      '/projectZ/x',
      'https://file.test',
      '../secret',
      '/other/x',
      'file:///other',
      'sub/../secret',
      '',
    ]) {
      expect(fileReference('/project', path), isNull);
    }
  });
  test('download names cannot inject a destination', () {
    expect(exportName('../bad/name.md'), 'name.md');
    expect(exportName('..'), 'download');
    expect(exportName('a\\b.md'), 'b.md');
  });
}
