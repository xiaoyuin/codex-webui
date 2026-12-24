import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/alerts.dart';

void main() {
  test('only successful background completions notify once', () {
    final seen = CompletionFilter();
    const event = {'id': 'a', 'status': 'completed'};
    expect(seen.accept(event, enabled: true, foreground: true), false);
    expect(
      seen.accept(
        {'id': 'b', 'status': 'failed'},
        enabled: true,
        foreground: false,
      ),
      false,
    );
    expect(
      seen.accept(
        {'id': 'c', 'status': 'interrupted'},
        enabled: true,
        foreground: false,
      ),
      false,
    );
    expect(
      seen.accept(
        {'id': 'd', 'status': 'completed'},
        enabled: false,
        foreground: false,
      ),
      false,
    );
    expect(
      seen.accept(
        {'id': 'e', 'status': 'completed'},
        enabled: true,
        foreground: false,
      ),
      true,
    );
    expect(
      seen.accept(
        {'id': 'e', 'status': 'completed'},
        enabled: true,
        foreground: false,
      ),
      false,
    );
  });
}
