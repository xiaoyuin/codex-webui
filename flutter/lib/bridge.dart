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

class RpcFailure implements Exception {
  RpcFailure(Obj reply)
    : code = reply['code'],
      message = reply['error']?.toString() ?? '请求失败';
  final Object? code;
  final String message;

  @override
  String toString() => message;
}

abstract interface class Channel {
  Future<Obj> call(String method, [Obj params = const {}]);
  Stream<Obj> get events;
  void answer(int id, Obj result);
}

abstract interface class WebApi {
  Future<Obj> getJson(String path, [Map<String, String> query = const {}]);
  Future<Obj> postJson(String path, Obj body);
  Future<Uint8List> download(String path, Map<String, String> query);
}

abstract interface class TerminalApi {
  Future<WebSocket> terminal(String cwd);
}

bool accessRedirect(Uri site, String? location) {
  final target = Uri.tryParse(location ?? '');
  return site.scheme == 'https' &&
      target != null &&
      target.scheme == 'https' &&
      target.port == 443 &&
      target.userInfo.isEmpty &&
      RegExp(r'^[a-z0-9-]+\.cloudflareaccess\.com$').hasMatch(target.host) &&
      target.path.startsWith('/cdn-cgi/access/');
}

class SignInRequired extends FormatException {
  const SignInRequired([super.reason = '请重新登录 Cloudflare Access']);
}

class PasswordRejected extends SignInRequired {
  const PasswordRejected() : super('WebUI 密码不正确，请重新输入');
}

class SetupRequired extends FormatException {
  const SetupRequired() : super('请先设置 WebUI 密码');
}

class Bridge implements Channel, WebApi, TerminalApi {
  Bridge(
    Uri site, {
    this.restore,
    this.remember,
    this.authorize,
    this.askPassword,
    this.storedPassword,
    this.rejectPassword,
    this.acceptPassword,
  }) : base = endpoint(site.toString());
  final Uri base;
  final Future<String?> Function()? restore;
  final Future<void> Function(String)? remember;
  final Future<String?> Function(Uri, bool)? authorize;
  final Future<String?> Function()? askPassword;
  final Future<String?> Function()? storedPassword;
  final Future<void> Function()? rejectPassword;
  final Future<void> Function(String)? acceptPassword;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final _events = StreamController<Obj>.broadcast();
  @override
  Stream<Obj> get events => _events.stream;
  final _pending = <int, Completer<Obj>>{};
  final _terminals = <WebSocket>{};
  WebSocket? _socket;
  StreamSubscription<String>? _sse;
  String? _cookie, _access;
  int _sequence = 0, _generation = 0;
  bool _closed = false;
  Future<void>? _connecting, _login;
  bool get connected => _socket != null || _sse != null;
  bool get usesEvents => _sse != null;
  Map<String, String> get _headers => {
    'Origin': base.origin,
    'Accept': 'application/json',
    if (_cookie != null || _access != null)
      'Cookie': [
        if (_access != null) 'CF_Authorization=$_access',
        if (_cookie != null) 'codex_webui_session=$_cookie',
      ].join('; '),
  };
  static String? _valid(String? value) =>
      value != null && RegExp(r'^[a-zA-Z0-9._~%+/=-]{1,16384}$').hasMatch(value)
      ? value
      : null;
  Uri _route(String path, [Map<String, String> query = const {}]) {
    if (!RegExp(r'^/api/[a-zA-Z0-9_-]+(?:/[a-zA-Z0-9_-]+)*$').hasMatch(path)) {
      throw const FormatException('非法接口地址');
    }
    return base.replace(
      path: path,
      queryParameters: query.isEmpty ? null : query,
    );
  }

  Future<HttpClientResponse> _fetch(
    String path, {
    Map<String, String> query = const {},
    Obj? body,
    List<int>? bytes,
    bool stream = false,
  }) async {
    if (_closed) throw const HttpException('已断开');
    final r = await _http
        .openUrl(
          body == null && bytes == null ? 'GET' : 'POST',
          _route(path, query),
        )
        .timeout(const Duration(seconds: 12));
    r.followRedirects = false;
    _headers.forEach(r.headers.set);
    if (stream) r.headers.set('Accept', 'text/event-stream');
    if (body != null || bytes != null) {
      final data = bytes ?? utf8.encode(jsonEncode(body));
      r.headers.set(
        'Content-Type',
        bytes == null ? 'application/json' : 'application/octet-stream',
      );
      r.contentLength = data.length;
      r.add(data);
    }
    final res = await r.close().timeout(
      Duration(seconds: bytes != null ? 60 : 35),
    );
    final redirect = const {301, 302, 303, 307, 308}.contains(res.statusCode);
    final challenge =
        redirect && accessRedirect(base, res.headers.value('location'));
    if (challenge ||
        res.statusCode == 401 &&
            res.headers['www-authenticate']?.any(
                  (v) => v.contains('resource_metadata'),
                ) ==
                true) {
      await res.drain<void>().timeout(const Duration(seconds: 6));
      throw const SignInRequired();
    }
    if (redirect || res.headers.contentType?.mimeType == 'text/html') {
      await res.drain<void>().timeout(const Duration(seconds: 6));
      throw const FormatException('网站返回了其他登录页面，请核对地址或 Access 配置');
    }
    return res;
  }

  Future<Obj> _json(
    String path, {
    Map<String, String> query = const {},
    Obj? body,
    List<int>? bytes,
  }) async {
    final res = await _fetch(path, query: query, body: body, bytes: bytes);
    final text = await utf8.decoder
        .bind(res)
        .join()
        .timeout(const Duration(seconds: 35));
    if (res.statusCode == 401 && path == '/api/auth/login') {
      throw const PasswordRejected();
    }
    if (res.statusCode == 401) throw const SignInRequired('WebUI 登录过期或密码错误');
    if (res.statusCode < 200 || res.statusCode >= 300) {
      String? reason;
      try {
        reason = jsonDecode(text)['error'] as String?;
      } catch (_) {}
      throw FormatException(reason ?? 'HTTP ${res.statusCode} · $path');
    }
    if (path == '/api/auth/login' || path == '/api/auth/setup') {
      for (final cookie in res.cookies) {
        if (cookie.name == 'codex_webui_session' &&
            _valid(cookie.value) != null) {
          _cookie = cookie.value;
          await remember?.call(_cookie!);
        }
      }
    }
    return text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as Obj;
  }

  @override
  Future<Obj> getJson(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    try {
      return await _json(path, query: query);
    } on SignInRequired {
      await _reauth();
      return _json(path, query: query);
    }
  }

  @override
  Future<Obj> postJson(String path, Obj body) async {
    try {
      return await _json(path, body: body);
    } on SignInRequired {
      await _reauth();
      throw const FormatException('登录已更新，请核对状态后再操作');
    }
  }

  Future<void> _authenticate(String? password, {bool setup = false}) async {
    Obj auth;
    try {
      auth = await _json('/api/auth/status');
    } on SignInRequired {
      if (authorize == null || base.scheme != 'https') rethrow;
      _access = _valid(await authorize!(base, true));
      if (_access == null || _closed) {
        throw const SignInRequired('Cloudflare Access 验证未完成');
      }
      auth = await _json('/api/auth/status');
    }
    if (auth['authenticated'] == true) return;
    if (auth['setupRequired'] == true && !setup) throw const SetupRequired();
    if (setup && auth['setupRequired'] != true) {
      throw const FormatException('已完成初始化，请重新登录');
    }
    final supplied = password != null && password.isNotEmpty;
    final saved = supplied || setup ? null : await storedPassword?.call();
    final secret = supplied
        ? password
        : saved ?? (password == null ? await askPassword?.call() : null);
    if (secret == null || secret.isEmpty || _closed) {
      throw const SignInRequired('请填写 WebUI 密码');
    }
    _cookie = null;
    try {
      await _json(
        setup ? '/api/auth/setup' : '/api/auth/login',
        body: {'password': secret},
      );
    } on SignInRequired catch (e) {
      if (saved != null && e is PasswordRejected) await rejectPassword?.call();
      rethrow;
    }
    if (_cookie == null) throw const SignInRequired('未收到 WebUI 登录凭据');
    if (saved == null && !_closed) await acceptPassword?.call(secret);
  }

  Future<void> _reauth() => _login ??= _authenticate(null).whenComplete(() {
    _login = null;
  });
  Future<void> connect(String password, {bool setup = false}) async {
    _cookie = _valid(await restore?.call());
    if (base.scheme == 'https') {
      _access = _valid(await authorize?.call(base, false));
    }
    await _authenticate(password, setup: setup);
    await _start();
  }

  Future<Obj> config() => getJson('/api/config');
  Future<WebSocket> _socketFor(
    String path, [
    Map<String, String>? query,
  ]) async {
    if (_closed) throw const HttpException('已断开');
    final uri = base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: path,
      queryParameters: query,
    );
    final open = WebSocket.connect(
      uri.toString(),
      headers: _headers,
      customClient: _NoRedirect(_http),
    );
    final ws = await open.timeout(
      const Duration(seconds: 12),
      onTimeout: () {
        unawaited(open.then<void>((s) => s.close(), onError: (_) {}));
        throw TimeoutException('连接超时');
      },
    );
    if (_closed) {
      unawaited(ws.close());
      throw const HttpException('已断开');
    }
    ws.pingInterval = const Duration(seconds: 20);
    return ws;
  }

  @override
  Future<WebSocket> terminal(String cwd) async {
    await _reauth();
    final ws = await _socketFor('/terminal', {'cwd': cwd});
    _terminals.add(ws);
    unawaited(
      ws.done.then<void>(
        (_) => _terminals.remove(ws),
        onError: (_) => _terminals.remove(ws),
      ),
    );
    return ws;
  }

  Future<void> reconnect() => _connecting ??= _recover().whenComplete(() {
    _connecting = null;
  });
  Future<void> _recover() async {
    if (connected) return;
    await _reauth();
    await _start();
  }

  void _drop(int generation) {
    if (_closed || generation != _generation) return;
    _generation++;
    final old = _socket;
    _socket = null;
    unawaited(old?.close());
    unawaited(_sse?.cancel());
    _sse = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(const HttpException('连接中断，请核对会话状态'));
    }
    _pending.clear();
    _events.add({'type': 'offline'});
  }

  Future<void> _start() async {
    final generation = ++_generation, ready = Completer<void>();
    void lost() {
      if (generation != _generation) return;
      if (!ready.isCompleted) {
        ready.completeError(const HttpException('Codex 未连接'));
      }
      _drop(generation);
    }

    void receive(dynamic raw) {
      if (_closed || generation != _generation) return;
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
            c.completeError(RpcFailure(m));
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
    }

    try {
      final ws = _socket = await _socketFor('/ws');
      ws.listen(
        receive,
        onError: (_) => lost(),
        onDone: lost,
        cancelOnError: true,
      );
    } on WebSocketException {
      await _stream(receive, lost);
    } on TimeoutException {
      await _stream(receive, lost);
    }
    try {
      await ready.future.timeout(const Duration(seconds: 18));
    } catch (_) {
      _drop(generation);
      rethrow;
    }
  }

  Future<void> _stream(
    void Function(dynamic) receive,
    void Function() lost,
  ) async {
    final res = await _fetch('/api/events', stream: true);
    if (res.statusCode != 200 ||
        res.headers.contentType?.mimeType != 'text/event-stream') {
      await res.drain<void>();
      throw const HttpException('无法建立事件流');
    }
    _sse = utf8.decoder
        .bind(res)
        .transform(const LineSplitter())
        .timeout(const Duration(seconds: 65))
        .listen(
          (line) {
            if (line.startsWith('data:')) receive(line.substring(5).trimLeft());
          },
          onError: (_) => lost(),
          onDone: lost,
          cancelOnError: true,
        );
  }

  void _send(Obj data) {
    final ws = _socket;
    if (ws == null || ws.readyState != WebSocket.open) {
      throw const HttpException('尚未连接');
    }
    ws.add(jsonEncode(data));
  }

  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    final id = ++_sequence;
    final m = {'type': 'rpc', 'id': id, 'method': method, 'params': params};
    if (_sse != null) {
      final gen = _generation;
      final reply = await postJson('/api/rpc', m);
      if (gen != _generation || reply['id'] != id) {
        throw Exception('未收到正确的回复');
      }
      if (reply['type'] == 'rpc/error') throw RpcFailure(reply);
      if (reply['type'] != 'rpc/result') throw Exception('未收到正确的回复');
      return reply['result'] is Obj ? reply['result'] as Obj : {};
    }
    final c = Completer<Obj>();
    _pending[id] = c;
    try {
      _send(m);
      return await c.future.timeout(const Duration(seconds: 35));
    } finally {
      _pending.remove(id);
    }
  }

  Future<void> respond(int id, Obj result) async {
    final m = {'type': 'codex/response', 'requestId': id, 'result': result};
    if (_sse == null) {
      _send(m);
    } else {
      final reply = await postJson('/api/codex/respond', m);
      if (reply['type'] != 'ack') throw const FormatException('审批未确认');
    }
  }

  @override
  void answer(int id, Obj result) {
    if (_sse == null) {
      _send({'type': 'codex/response', 'requestId': id, 'result': result});
    } else {
      unawaited(
        respond(id, result).catchError((Object e) {
          _drop(_generation);
        }),
      );
    }
  }

  Future<String> upload(String name, List<int> bytes) async {
    if (bytes.length > 25 * 1024 * 1024) {
      throw const FormatException('文件超过 25 MiB');
    }
    try {
      return (await _json(
            '/api/files/upload',
            bytes: bytes,
            query: {'name': name},
          ))['path']
          as String;
    } on SignInRequired {
      await _reauth();
      throw const FormatException('登录已更新，请重新选择附件');
    }
  }

  @override
  Future<Uint8List> download(String path, Map<String, String> query) async {
    HttpClientResponse res;
    try {
      res = await _fetch(path, query: query);
    } on SignInRequired {
      await _reauth();
      res = await _fetch(path, query: query);
    }
    if (res.statusCode != 200 ||
        (path == '/api/images/local' || path == '/api/account/avatar') &&
            res.headers.contentType?.primaryType != 'image') {
      await res.drain<void>();
      throw FormatException('文件不可用 HTTP ${res.statusCode}');
    }
    final data = BytesBuilder(copy: false);
    final limit = path == '/api/images/local' ? 25 : 100;
    await for (final chunk in res.timeout(const Duration(seconds: 25))) {
      data.add(chunk);
      if (data.length > limit * 1024 * 1024) {
        throw const FormatException('文件过大');
      }
    }
    return data.takeBytes();
  }

  Future<Uint8List> image(String thread, String cwd, String path) => download(
    '/api/images/local',
    {'threadId': thread, 'cwd': cwd, 'path': path},
  );
  void close() {
    if (_closed) return;
    _drop(_generation);
    _closed = true;
    _cookie = null;
    _access = null;
    for (final socket in _terminals.toList()) {
      unawaited(socket.close());
    }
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
