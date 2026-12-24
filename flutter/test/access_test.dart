import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/access.dart';

void main() {
  test('sign-in completes only at exact HTTPS application return path', () {
    final site = endpoint('https://app.example');
    expect(
      isAccessReturn(site, Uri.parse('https://app.example/api/auth/status')),
      true,
    );
    for (final other in [
      'https://team.cloudflareaccess.com/api/auth/status',
      'https://app.example.evil.com/api/auth/status',
      'https://app.example:8443/api/auth/status',
      'http://app.example/api/auth/status',
      'https://app.example/cdn-cgi/access/login',
    ]) {
      expect(isAccessReturn(site, Uri.parse(other)), false);
    }
    expect(allowedLogin(site, Uri.parse('file:///etc/passwd')), false);
    expect(allowedLogin(site, Uri.parse('https://unknown.example')), false);
    expect(
      allowedLogin(
        site,
        Uri.parse('https://team.cloudflareaccess.com/cdn-cgi/access/login/'),
      ),
      true,
    );
    expect(
      sessionKey(site),
      isNot(sessionKey(Uri.parse('https://app.example:8443'))),
    );
  });
  test(
    'only an HTTPS Access challenge can open the dedicated sign-in flow',
    () {
      final site = Uri.parse('https://chat.example');
      expect(
        accessRedirect(
          site,
          'https://team.cloudflareaccess.com/cdn-cgi/access/login/chat.example',
        ),
        isTrue,
      );
      for (final url in [
        'https://badcloudflareaccess.com/cdn-cgi/access/login/',
        'https://team.cloudflareaccess.com.evil.test/cdn-cgi/access/login/',
        'https://team.cloudflareaccess.com/other',
        'http://team.cloudflareaccess.com/cdn-cgi/access/login/',
        'https://a@team.cloudflareaccess.com/cdn-cgi/access/login/',
      ]) {
        expect(accessRedirect(site, url), isFalse);
      }
    },
  );
  test(
    'application session is restored for this origin and expires independently',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final login = [];
      final saved = <String, String>{};
      final uri = endpoint('http://127.0.0.1:${server.port}');
      server.listen((r) async {
        if (r.uri.path == '/ws') {
          final ws = await WebSocketTransformer.upgrade(r);
          ws.add('{"type":"bridge/status","status":"connected"}');
          ws.listen((_) {}, onDone: () => ws.close());
          return;
        }
        if (r.uri.path == '/api/auth/login') {
          login.add(r.method);
          await r.drain<void>();
          r.response.cookies.add(
            Cookie('codex_webui_session', 'fixture-session')..httpOnly = true,
          );
          r.response.cookies.add(Cookie('irrelevant', 'omit'));
          r.response.write('{}');
        } else {
          expect(r.cookies.any((c) => c.name == 'irrelevant'), false);
          r.response.write(
            jsonEncode({
              'authenticated': r.cookies.any(
                (c) => c.name == 'codex_webui_session',
              ),
            }),
          );
        }
        await r.response.close();
      });
      Bridge create() => Bridge(
        uri,
        restore: () async => saved[uri.origin],
        remember: (value) async {
          saved[uri.origin] = value;
        },
      );
      final a = create();
      await a.connect('only for test');
      a.close();
      final b = create();
      addTearDown(b.close);
      await b.connect('');
      expect(login.length, 1);
      expect(saved.values.single, 'fixture-session');
    },
  );
}
