import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef Obj = Map<String, dynamic>;
Uri endpoint(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !['', '/'].contains(uri.path) ||
      !(uri.scheme == 'https' ||
          uri.scheme == 'http' &&
              ['127.0.0.1', 'localhost', '::1'].contains(uri.host))) {
    throw const FormatException('请输入 HTTPS 站点地址（仅本机允许 HTTP）');
  }
  return uri;
}

abstract interface class Channel {
  Future<Obj> call(String method, [Obj params = const {}]);
  Stream<Obj> get events;
  void answer(int id, Obj result);
}

class Bridge implements Channel {
  Bridge(this.base);
  final Uri base;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final _events = StreamController<Obj>.broadcast();
  @override
  Stream<Obj> get events => _events.stream;
  final _pending = <int, Completer<Obj>>{};
  WebSocket? _socket;
  String? _cookie;
  int _sequence = 0;
  bool _closed = false;
  Map<String, String> get _headers => {
    'Origin': base.origin,
    'Cookie': ?_cookie,
  };
  Future<Obj> _request(String path, [Obj? body]) async {
    final r = await _http.openUrl(
      body == null ? 'GET' : 'POST',
      base.resolve(path),
    );
    r.followRedirects = false;
    _headers.forEach(r.headers.set);
    if (body != null) {
      r.headers.contentType = ContentType.json;
      r.add(utf8.encode(jsonEncode(body)));
    }
    final res = await r.close().timeout(const Duration(seconds: 12));
    final text = await utf8.decoder
        .bind(res)
        .join()
        .timeout(const Duration(seconds: 12));
    if (res.isRedirect ||
        res.statusCode == 403 ||
        text.trimLeft().startsWith('<')) {
      throw const FormatException('站点需要额外验证，请检查 Cloudflare Access。');
    }
    if (res.statusCode == 401) throw const FormatException('WebUI 密码错误或登录过期');
    if (res.statusCode != 200) {
      throw FormatException('WebUI 返回 HTTP ${res.statusCode}');
    }
    final value = jsonDecode(text) as Obj;
    if (body != null && res.cookies.isNotEmpty) {
      _cookie = res.cookies.map((c) => '${c.name}=${c.value}').join('; ');
    }
    return value;
  }

  Future<void> connect(String password) async {
    final auth = await _request('/api/auth/status');
    if (auth['authenticated'] != true) {
      if (auth['setupRequired'] == true) {
        throw const FormatException('请先在 WebUI 中设置密码');
      }
      if (password.isEmpty) throw const FormatException('请填写 WebUI 密码');
      await _request('/api/auth/login', {'password': password});
    }
    await reconnect();
  }

  Future<Obj> config() => _request('/api/config');
  Future<void> reconnect() async {
    if (_closed) throw const HttpException('连接已关闭');
    if (_socket != null) return;
    final ws = await WebSocket.connect(
      base
          .replace(scheme: base.scheme == 'https' ? 'wss' : 'ws', path: '/ws')
          .toString(),
      headers: _headers,
      customClient: _NoRedirect(_http),
    ).timeout(const Duration(seconds: 12));
    if (_closed) {
      unawaited(ws.close());
      throw const HttpException('连接已关闭');
    }
    _socket = ws;
    ws.pingInterval = const Duration(seconds: 20);
    final ready = Completer<void>();
    void lost() {
      if (_socket != ws) return;
      _socket = null;
      const error = HttpException('连接中断，请核对会话状态');
      if (!ready.isCompleted) ready.completeError(error);
      for (final c in _pending.values) {
        c.completeError(error);
      }
      _pending.clear();
      if (!_closed) _events.add({'type': 'offline'});
      unawaited(ws.close());
    }

    ws.listen(
      (raw) {
        if (_socket != ws) return;
        try {
          final m = jsonDecode(raw as String) as Obj;
          final type = m['type'];
          if (type == 'bridge/status') {
            if (m['status'] == 'connected' && !ready.isCompleted) {
              ready.complete();
            }
            if (m['status'] == 'disconnected') lost();
            return;
          }
          if (type == 'rpc/result' || type == 'rpc/error') {
            final c = _pending.remove(m['id']);
            if (c == null) return;
            if (type == 'rpc/error') {
              c.completeError(Exception(m['error'] ?? '请求失败'));
            } else {
              c.complete(
                m['result'] is Obj ? m['result'] as Obj : <String, dynamic>{},
              );
            }
          } else {
            _events.add(m);
          }
        } catch (_) {
          lost();
        }
      },
      onError: (_) => lost(),
      onDone: lost,
      cancelOnError: true,
    );
    try {
      await ready.future.timeout(const Duration(seconds: 16));
    } catch (_) {
      lost();
      rethrow;
    }
  }

  void _send(Obj data) {
    final socket = _socket;
    if (socket == null || socket.readyState != WebSocket.open) {
      throw const HttpException('尚未连接');
    }
    socket.add(jsonEncode(data));
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    final id = ++_sequence;
    final c = Completer<Obj>();
    _pending[id] = c;
    try {
      _send({'type': 'rpc', 'id': id, 'method': method, 'params': params});
      return await c.future.timeout(const Duration(seconds: 35));
    } finally {
      _pending.remove(id);
    }
  }

  @override
  void answer(int id, Obj result) =>
      _send({'type': 'codex/response', 'requestId': id, 'result': result});
  Future<String> upload(String name, List<int> bytes) async {
    if (bytes.length > 25 * 1024 * 1024) {
      throw const FormatException('文件超过 25 MiB');
    }
    final req = await _http.postUrl(
      base.replace(path: '/api/files/upload', queryParameters: {'name': name}),
    );
    req.followRedirects = false;
    _headers.forEach(req.headers.set);
    req.headers.set('Content-Type', 'application/octet-stream');
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close().timeout(const Duration(seconds: 60));
    final text = await utf8.decoder
        .bind(res)
        .join()
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 201) {
      throw FormatException('上传失败 HTTP ${res.statusCode}');
    }
    return jsonDecode(text)['path'] as String;
  }

  Future<Uint8List> image(String thread, String cwd, String path) async {
    final req = await _http.getUrl(
      base.replace(
        path: '/api/images/local',
        queryParameters: {'threadId': thread, 'cwd': cwd, 'path': path},
      ),
    );
    req.followRedirects = false;
    _headers.forEach(req.headers.set);
    final res = await req.close().timeout(const Duration(seconds: 15));
    if (res.statusCode != 200 ||
        res.headers.contentType?.primaryType != 'image') {
      await res.drain<void>();
      throw const FormatException('图片不可用');
    }
    final data = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(const Duration(seconds: 15))) {
      data.add(chunk);
      if (data.length > 25 * 1024 * 1024) throw const FormatException('图片过大');
    }
    return data.takeBytes();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _cookie = null;
    unawaited(_socket?.close());
    _http.close(force: true);
    unawaited(_events.close());
  }
}

// The WebSocket handshake must not follow a gateway login redirect.
class _NoRedirect implements HttpClient {
  _NoRedirect(this.client);
  final HttpClient client;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      (await client.openUrl(method, url))..followRedirects = false;
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
