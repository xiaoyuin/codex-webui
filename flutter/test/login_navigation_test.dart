import 'dart:async';
import 'package:codex_webui/access.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final site = Uri.parse('https://chat.example');
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'one decision for repeated and concurrent redirects; reset on forget',
    () async {
      final p = LoginNavigation(site);
      var count = 0;
      final result = Completer<bool>();
      Future<bool> ask(String origin) {
        expect(origin, 'https://id.example');
        count++;
        return result.future;
      }

      final target = Uri.parse('https://id.example/start?code=private');
      expect(
        await p.allow(
          Uri.parse('https://dash.cloudflare.com/oauth2/auth'),
          ask,
        ),
        true,
      );
      for (final bad in [
        'http://id.example',
        'https://a@id.example',
        'https://id.example:8080',
      ]) {
        expect(await p.allow(Uri.parse(bad), ask), false);
      }
      final both = Future.wait([
        p.allow(target, ask),
        p.allow(target.resolve('/more'), ask),
      ]);
      await Future<void>.delayed(Duration.zero);
      result.complete(true);
      expect(await both, [true, true]);
      expect(count, 1);
      expect(await LoginNavigation(site).allow(target, ask), true);
      expect(count, 1);
      expect(
        await LoginNavigation(
          Uri.parse('https://other.example'),
        ).allow(target, (_) async => false),
        false,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('private')));
      await LoginNavigation.forget(site);
      expect(
        await LoginNavigation(site).allow(target, (_) async => false),
        false,
      );
    },
  );
  test('Cloudflare dashboard login hops need no extra approval', () {
    for (final path in ['/oauth2/auth', '/login', '/oauth2/authorize?step=2']) {
      expect(
        allowedLogin(site, Uri.parse('https://dash.cloudflare.com$path')),
        true,
      );
    }
    for (final url in [
      'https://dash.cloudflare.com.evil.example/login',
      'https://customer.cloudflare.com/login',
      'https://dash.cloudflare.com:8443/login',
      'http://dash.cloudflare.com',
      'https://a@dash.cloudflare.com/login',
    ]) {
      expect(allowedLogin(site, Uri.parse(url)), false);
    }
  });
}
