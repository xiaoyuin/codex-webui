import 'dart:convert';
import 'dart:io';
import 'package:codex_webui/bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'workspace, review, download and PTY share one origin and encode paths',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      server.listen((r) async {
        paths.add(r.uri.path);
        if (r.uri.path == '/api/auth/status') {
          r.response.write('{"authenticated":true}');
          await r.response.close();
          return;
        }
        if (r.uri.path == '/terminal') {
          final ws = await WebSocketTransformer.upgrade(r);
          ws.add(r.uri.queryParameters['cwd']);
          await ws.close();
          return;
        }
        if (r.method == 'POST') await r.drain<void>();
        r.response.write(jsonEncode(r.uri.queryParameters));
        await r.response.close();
      });
      final b = Bridge(endpoint('http://127.0.0.1:${server.port}'));
      addTearDown(b.close);
      expect(
        (await b.getJson('/api/files/search', {'q': 'a & b'}))['q'],
        'a & b',
      );
      await b.postJson('/api/review/patch', {});
      expect(
        await b.download('/api/files/download', {'path': 'foo'}),
        isNotEmpty,
      );
      final ws = await b.terminal('/example/foo & bar');
      expect(await ws.first, '/example/foo & bar');
      await ws.close();
      await expectLater(
        b.getJson('https://example.org/api/config'),
        throwsFormatException,
      );
      expect(paths, [
        '/api/files/search',
        '/api/review/patch',
        '/api/files/download',
        '/api/auth/status',
        '/terminal',
      ]);
    },
  );
  test(
    'SSE after blocked websocket uses one POST and no write replay',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      int calls = 0;
      server.listen((r) async {
        switch (r.uri.path) {
          case '/ws':
            r.response.statusCode = 426;
            break;
          case '/api/auth/status':
            r.response.write('{"authenticated":true}');
            break;
          case '/api/events':
            r.response.headers.set('Content-Type', 'text/event-stream');
            r.response.bufferOutput = false;
            r.response.write(
              'data: {"type":"bridge/status","status":"connected"}\n\n',
            );
            await r.response.flush();
            return;
          case '/api/rpc':
            final m = jsonDecode(await utf8.decoder.bind(r).join());
            calls++;
            r.response.write(
              jsonEncode({
                'type': 'rpc/result',
                'id': m['id'],
                'result': {'ack': true},
              }),
            );
        }
        await r.response.close();
      });
      final b = Bridge(endpoint('http://127.0.0.1:${server.port}'));
      addTearDown(b.close);
      await b.connect('');
      expect((await b.call('turn/start'))['ack'], true);
      expect(calls, 1);
    },
  );
}
