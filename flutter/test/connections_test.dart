import 'package:flutter_inappwebview/flutter_inappwebview.dart' as web;
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/connections.dart';
import 'package:codex_webui/access.dart';

class MemoryVault implements Vault {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  test(
    'only the selected site’s unexpired grant avoids a second browser visit',
    () {
      final target = endpoint('https://chat.example.org');
      web.Cookie grant(
        String domain, {
        int? expires,
        String name = 'CF_Authorization',
        bool secure = true,
      }) => web.Cookie(
        name: name,
        value: 'test-only',
        domain: domain,
        path: '/',
        isSecure: secure,
        expiresDate: expires,
      );
      for (final c in [
        grant('team.cloudflareaccess.com'),
        grant('example.org'),
        grant('chat.example.org', expires: 1),
        grant('chat.example.org', secure: false),
        grant('chat.example.org', name: 'other'),
      ]) {
        expect(applicationCookie(target, [c]), null);
      }
      expect(
        applicationCookie(target, [grant('.chat.example.org')]),
        'test-only',
      );
      expect(
        applicationCookie(endpoint('https://chat.example.org:8443'), [
          grant('chat.example.org'),
        ]),
        null,
      );
    },
  );
  late SharedPreferences prefs;
  late Connections accounts;
  late MemoryVault vault;
  final a = endpoint('https://a.example'),
      b = endpoint('https://b.example:8443');
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'lastOrigin': 'https://A.example:443/',
    });
    prefs = await SharedPreferences.getInstance();
    vault = MemoryVault();
    accounts = Connections(prefs, vault);
  });
  test('migrate the existing origin and keep its session key', () async {
    await vault.write(sessionKey(a), 'fixture-first');
    expect(accounts.last?.origin, a.origin);
    expect(accounts.all.single.origin, a.origin);
    expect(await accounts.session(a), 'fixture-first');
  });
  test(
    'switching saves only successful origins; remove one never clears the other',
    () async {
      await accounts.activate(a);
      await accounts.activate(b);
      await accounts.activate(a);
      expect(accounts.all.map((v) => v.origin), [a.origin, b.origin]);
      expect(accounts.last?.origin, a.origin);
      await accounts.storeSession(a, 'app-a');
      await accounts.storeSession(b, 'app-b');
      await accounts.savePassword(a, 'fixture-a');
      await prefs.setString('thread:${a.origin}', 'a');
      await prefs.setString('thread:${b.origin}', 'b');
      expect(await accounts.password(b), null);
      expect(await accounts.password(endpoint('https://a.example:8443')), null);
      expect(await accounts.password(a), 'fixture-a');
      expect(
        prefs.getKeys().map(prefs.get).join(),
        isNot(contains('fixture-a')),
      );
      await accounts.remove(a);
      expect(await accounts.session(a), null);
      expect(await accounts.password(a), null);
      expect(accounts.last, isNull);
      expect(accounts.all.single.origin, b.origin);
      expect(await accounts.session(b), 'app-b');
      expect(prefs.getString('thread:${a.origin}'), null);
      expect(prefs.getString('thread:${b.origin}'), 'b');
    },
  );
  test(
    'pause is explicit, password opt-in is revocable and loopback never stores passwords',
    () async {
      await accounts.activate(a);
      await accounts.savePassword(a, 'fixture-a');
      await accounts.clearPassword(a);
      expect(await accounts.password(a), null);
      await accounts.pause();
      expect(accounts.last, isNull);
      expect(accounts.all.single.origin, a.origin);
      await accounts.savePassword(
        endpoint('http://localhost:8080'),
        'not-persisted',
      );
      expect(vault.values, isEmpty);
    },
  );
  test('bad legacy settings never initiate a connection', () async {
    for (final value in [
      'javascript:foo',
      'http://a.example',
      'https://user@example.org',
      'https://example.org/?login=foo',
    ]) {
      await prefs.setString('lastOrigin', value);
      expect(accounts.last, isNull);
    }
  });
  test(
    'blank input consults saved secret only for an expired session; invalid password forgotten once',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var reads = 0, clears = 0, attempts = 0;
      bool loggedIn = true;
      server.listen((r) async {
        if (r.uri.path == '/ws') {
          final ws = await WebSocketTransformer.upgrade(r);
          ws.add(jsonEncode({'type': 'bridge/status', 'status': 'connected'}));
          ws.listen((_) {}, onDone: () => ws.close());
          return;
        }
        if (r.uri.path == '/api/auth/login') {
          attempts++;
          await r.drain<void>();
          r.response.statusCode = 401;
          r.response.write('{}');
        } else {
          r.response.write(jsonEncode({'authenticated': loggedIn}));
        }
        await r.response.close();
      });
      Bridge make() => Bridge(
        endpoint('http://127.0.0.1:${server.port}'),
        storedPassword: () async {
          reads++;
          return 'fixture';
        },
        rejectPassword: () async {
          clears++;
        },
      );
      final first = make();
      await first.connect('');
      first.close();
      expect(reads, 0);
      loggedIn = false;
      final next = make();
      addTearDown(next.close);
      await expectLater(next.connect(''), throwsA(isA<SignInRequired>()));
      expect([reads, clears, attempts], [1, 1, 1]);
    },
  );
}
