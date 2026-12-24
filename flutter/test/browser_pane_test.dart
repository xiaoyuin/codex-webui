import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/browser_pane.dart';

void main() {
  test('browser accepts web URLs, no file or credential URLs', () {
    expect(browserTarget('example.org')?.scheme, 'https');
    expect(browserTarget('localhost:3000')?.scheme, 'http');
    for (final u in [
      'file:///tmp/test',
      'javascript:foo',
      'https://x:y@example.org',
      'data:,text',
      '',
      'about:blank',
      '//bad',
    ]) {
      expect(browserTarget(u), isNull, reason: u);
    }
  });
}
