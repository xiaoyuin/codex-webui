import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:codex_webui/bridge.dart';

void main() {
  test('files stay scoped to the configured WebUI', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final calls = <Uri>[];
    server.listen((r) async {
      calls.add(r.uri);
      if (r.method == 'POST') {
        await r.drain<void>();
        r.response.statusCode = 201;
        r.response.write(jsonEncode({'path': '/tmp/sample.png'}));
      } else {
        r.response.headers.contentType = ContentType('image', 'png');
        r.response.add([1, 2]);
      }
      await r.response.close();
    });
    final client = Bridge(endpoint('http://127.0.0.1:${server.port}'));
    addTearDown(client.close);
    expect(await client.upload('a b.png', [1, 2]), '/tmp/sample.png');
    expect(await client.image('a', '/project', 'plot.png'), [1, 2]);
    expect(calls.last.queryParameters, {
      'threadId': 'a',
      'cwd': '/project',
      'path': 'plot.png',
    });
    expect(calls.first.queryParameters['name'], 'a b.png');
  });
  test(
    'an Access challenge never forwards a password to a second origin',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      server.listen((r) async {
        requests.add(r.method);
        await r.response.redirect(Uri.parse('https://example.invalid/login'));
      });
      final client = Bridge(endpoint('http://127.0.0.1:${server.port}'));
      addTearDown(client.close);
      await expectLater(
        client.connect('test-only'),
        throwsA(predicate((e) => '$e'.contains('Access'))),
      );
      expect(requests, ['GET']);
    },
  );
  test(
    'parallel calls correlate replies and disconnect rejects pending calls',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <Obj>[];
      server.listen((r) async {
        if (r.uri.path != '/ws') {
          r.response.write(jsonEncode({'authenticated': true}));
          await r.response.close();
          return;
        }
        final ws = await WebSocketTransformer.upgrade(r);
        ws.add(jsonEncode({'type': 'bridge/status', 'status': 'connected'}));
        await for (final data in ws) {
          calls.add(jsonDecode(data));
          if (calls.length == 2) {
            for (final c in calls.reversed) {
              ws.add(
                jsonEncode({
                  'type': 'rpc/result',
                  'id': c['id'],
                  'result': {'method': c['method']},
                }),
              );
            }
          }
          if (calls.length == 3) {
            await ws.close();
          }
        }
      });
      final client = Bridge(endpoint('http://127.0.0.1:${server.port}'));
      addTearDown(client.close);
      await client.connect('');
      final r = await Future.wait([
        client.call('thread/list'),
        client.call('host/projects'),
      ]);
      expect(r.first['method'], 'thread/list');
      expect(r.last['method'], 'host/projects');
      await expectLater(client.call('turn/start'), throwsA(isA<Exception>()));
      expect(calls.length, 3);
    },
  );
}
