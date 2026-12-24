import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/bridge.dart';

void main() {
  test(
    'challenge -> Access -> app sign-in -> WebSocket -> renewal, no mutation replay',
    () async {
      final dir = await Directory.systemTemp.createTemp('webui-tls-');
      addTearDown(() => dir.delete(recursive: true));
      final cert = '${dir.path}/server.pem', key = '${dir.path}/key.pem';
      final config = File('${dir.path}/localhost.cnf');
      await config.writeAsString(
        '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=IP:127.0.0.1\nbasicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature,keyEncipherment\n',
      );
      final p = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-days',
        '1',
        '-config',
        config.path,
        '-out',
        cert,
        '-keyout',
        key,
      ]);
      expect(p.exitCode, 0);
      final tls = SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key);
      final trust = SecurityContext()..setTrustedCertificates(cert);
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        tls,
      );
      addTearDown(() => server.close(force: true));
      var version = 1,
          auth = 0,
          passwords = 0,
          mutations = 0,
          upgrades = 0,
          appVersion = 1,
          restores = 0;
      WebSocket? peer;
      final site = endpoint('https://127.0.0.1:${server.port}');
      server.listen((r) async {
        expect(r.headers.value('origin'), site.origin);
        final names = {for (final c in r.cookies) c.name: c.value};
        final access = names['CF_Authorization'] == 'test-v$version',
            app = names['codex_webui_session'] == 'test-app-$appVersion';
        if (r.uri.path == '/api/review/patch') mutations++;
        if (!access) {
          await r.drain<void>();
          await r.response.redirect(
            Uri.parse(
              'https://fixture.cloudflareaccess.com/cdn-cgi/access/login/fixture',
            ),
          );
          return;
        }
        if (r.uri.path == '/api/auth/login') {
          passwords++;
          expect(r.method, 'POST');
          await r.drain<void>();
          r.response.cookies.add(
            Cookie('codex_webui_session', 'test-app-$appVersion')
              ..httpOnly = true
              ..secure = true,
          );
          r.response.write('{}');
        } else if (r.uri.path == '/ws') {
          expect(app, true);
          upgrades++;
          final ws = peer = await WebSocketTransformer.upgrade(r);
          ws.add('{"type":"bridge/status","status":"connected"}');
          ws.listen((raw) {
            final m = jsonDecode(raw);
            ws.add(
              jsonEncode({
                'id': m['id'],
                'type': 'rpc/result',
                'result': {'method': m['method']},
              }),
            );
          }, onDone: () => ws.close());
          return;
        } else {
          r.response.write(jsonEncode({'authenticated': app}));
        }
        await r.response.close();
      });
      final client = HttpClient(context: trust)..findProxy = (_) => 'DIRECT';
      await HttpOverrides.runZoned(() async {
        final b = Bridge(
          site,
          storedPassword: () async {
            restores++;
            return 'fixture-only';
          },
          authorize: (target, interactive) async {
            expect(target.origin, site.origin);
            if (!interactive) return null;
            auth++;
            return 'test-v$version';
          },
        );
        try {
          await b.connect('fixture-only');
          expect([auth, passwords, upgrades], [1, 1, 1]);
          expect((await b.call('thread/list'))['method'], 'thread/list');
          version++;
          await expectLater(
            b.postJson('/api/review/patch', {}),
            throwsFormatException,
          );
          expect([auth, mutations], [2, 1]);
          final disconnected = b.events.firstWhere(
            (e) => e['type'] == 'offline',
          );
          await peer!.close();
          await disconnected.timeout(const Duration(seconds: 3));
          version++;
          await b.reconnect();
          expect([auth, passwords, upgrades, mutations], [3, 1, 2, 1]);
          expect((await b.config())['authenticated'], true);
          expect(restores, 0);
          final lost = b.events.firstWhere((e) => e['type'] == 'offline');
          appVersion++;
          await peer!.close();
          await lost.timeout(const Duration(seconds: 3));
          await Future.wait([b.reconnect(), b.reconnect()]);
          expect(
            [auth, passwords, restores, mutations, upgrades],
            [3, 2, 1, 1, 3],
          );
          expect((await b.config())['authenticated'], true);
        } finally {
          b.close();
        }
      }, createHttpClient: (_) => client);
    },
    skip: Platform.isWindows ? 'requires openssl command' : false,
  );
}
