import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'bridge.dart';

String sessionKey(Uri site) =>
    'webui.${sha256.convert(utf8.encode(site.origin))}';
bool isAccessReturn(Uri site, Uri target) =>
    site.scheme == 'https' &&
    target.scheme == 'https' &&
    site.origin == target.origin &&
    target.userInfo.isEmpty &&
    target.path == '/api/auth/status' &&
    !target.hasQuery &&
    !target.hasFragment;
bool allowedLogin(Uri site, Uri target) =>
    target.scheme == 'https' &&
    target.userInfo.isEmpty &&
    (site.origin == target.origin ||
        target.port == 443 &&
            RegExp(
              r'^[a-z0-9-]+\.cloudflareaccess\.com$',
            ).hasMatch(target.host));

// Read only the application grant for the exact HTTPS host. Never use the
// identity provider or Access team-domain session in the native transport.
String? applicationCookie(Uri site, List<Cookie> cookies) {
  if (site.scheme != 'https' || site.port != 443) return null;
  for (final c in cookies) {
    if (c.name != 'CF_Authorization' ||
        c.isSecure == false ||
        c.path != null && c.path != '/' ||
        c.domain != null &&
            c.domain!.toLowerCase().replaceFirst(RegExp(r'^\.'), '') !=
                site.host) {
      continue;
    }
    if (c.expiresDate != null &&
        c.expiresDate! > 0 &&
        c.expiresDate! <= DateTime.now().millisecondsSinceEpoch) {
      continue;
    }
    final value = c.value;
    if (value is String && value.isNotEmpty) return value;
  }
  return null;
}

// Only the app's own authorization view participates. No JavaScript cookie
// bridge, copied browser profile, machine token, or IdP-domain cookie.
class AppLogin {
  AppLogin(this.site, this.navigator);
  final Uri site;
  final NavigatorState navigator;

  static Future<WebViewEnvironment>? _windows;
  Future<WebViewEnvironment?> environment() async {
    if (!Platform.isWindows) return null;
    final dir = await getApplicationSupportDirectory();
    return _windows ??= WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(
        userDataFolder: '${dir.path}\\SignIn',
      ),
    );
  }

  Future<void> clearAccess() async {
    if (site.scheme != 'https' || site.port != 443) return;
    final store = CookieManager.instance(
      webViewEnvironment: await environment(),
    );
    for (final domain in [site.host, '.${site.host}']) {
      await store.deleteCookie(
        url: WebUri(site.origin),
        name: 'CF_Authorization',
        domain: domain,
      );
    }
  }

  bool _cancelled = false;
  void allowPrompt() => _cancelled = false;
  Future<String?> authorize(Uri target, bool interactive) async {
    if (target.origin != site.origin ||
        site.scheme != 'https' ||
        site.port != 443) {
      return null;
    }
    if (!interactive) {
      try {
        final store = CookieManager.instance(
          webViewEnvironment: await environment(),
        );
        final cookies = await store
            .getCookies(
              url: WebUri(site.resolve('/api/auth/status').toString()),
            )
            .timeout(const Duration(seconds: 3));
        return applicationCookie(site, cookies);
      } catch (_) {
        return null;
      }
    }
    if (_cancelled) throw const SignInRequired();
    if (!navigator.mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      throw const SignInRequired();
    }
    final env = await environment();
    if (!navigator.mounted) return null;
    final result = await navigator.push<String>(
      MaterialPageRoute(
        builder: (_) => AccessPage(site: site, environment: env),
        fullscreenDialog: true,
      ),
    );
    _cancelled = result == null;
    return result;
  }

  Future<String?> requestPassword() async {
    if (!navigator.mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return null;
    }
    if (_cancelled) return null;
    String value = '';
    final result = await showDialog<String>(
      context: navigator.context,
      builder: (c) => AlertDialog(
        title: const Text('重新登录 WebUI'),
        content: TextField(
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          onChanged: (v) => value = v,
          onSubmitted: (v) => Navigator.pop(c, v),
          decoration: InputDecoration(labelText: site.host),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, value),
            child: const Text('登录'),
          ),
        ],
      ),
    );
    _cancelled = result == null;
    return result;
  }
}

class AccessPage extends StatefulWidget {
  const AccessPage({super.key, required this.site, this.environment});
  final Uri site;
  final WebViewEnvironment? environment;
  @override
  State<AccessPage> createState() => _AccessState();
}

class _AccessState extends State<AccessPage> {
  late final start = WebUri(widget.site.resolve('/api/auth/status').toString());
  InAppWebViewController? view;
  String? problem, domain;
  int progress = 0;
  bool finished = false;
  Future<void> complete(InAppWebViewController c, WebUri? url) async {
    if (finished ||
        !mounted ||
        url == null ||
        !isAccessReturn(widget.site, url)) {
      return;
    }
    final store = CookieManager.instance(
      webViewEnvironment: widget.environment,
    );
    try {
      final cookies = await store.getCookies(url: start, webViewController: c);
      if (!mounted || finished) return;
      final cookie = applicationCookie(widget.site, cookies);
      if (cookie == null) {
        setState(() => problem = '未取得此站点的 Access 授权，请重试。');
        return;
      }
      final actual = await c.getUrl();
      if (!mounted ||
          finished ||
          actual == null ||
          !isAccessReturn(widget.site, actual)) {
        return;
      }
      finished = true;
      Navigator.of(context).pop(cookie);
    } catch (_) {
      if (mounted) setState(() => problem = '无法确认站点授权，请重试。');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Cloudflare Access',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          Text(
            domain ?? widget.site.host,
            style: const TextStyle(fontSize: 12),
          ),
        ],
      ),
      actions: [
        IconButton(
          tooltip: '重新加载',
          onPressed: () {
            setState(() => problem = null);
            view?.loadUrl(urlRequest: URLRequest(url: start));
          },
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          if (progress < 100)
            LinearProgressIndicator(
              value: progress == 0 ? null : progress / 100,
            ),
          if (problem != null)
            Padding(padding: const EdgeInsets.all(14), child: Text(problem!)),
          Expanded(
            child: InAppWebView(
              webViewEnvironment: widget.environment,
              initialUrlRequest: URLRequest(url: start),
              initialSettings: InAppWebViewSettings(
                useShouldOverrideUrlLoading: true,
                allowFileAccess: false,
                allowContentAccess: false,
                allowFileAccessFromFileURLs: false,
                allowUniversalAccessFromFileURLs: false,
                javaScriptCanOpenWindowsAutomatically: false,
                isInspectable: false,
              ),
              onWebViewCreated: (c) => view = c,
              shouldOverrideUrlLoading: (c, action) async {
                final url = action.request.url;
                if (url == null || url.scheme != 'https') {
                  return NavigationActionPolicy.CANCEL;
                }
                if (action.isForMainFrame && !allowedLogin(widget.site, url)) {
                  if (!mounted ||
                      url.userInfo.isNotEmpty ||
                      url.host.isEmpty ||
                      url.port != 443) {
                    return NavigationActionPolicy.CANCEL;
                  }
                  final allow = await showDialog<bool>(
                    context: context,
                    builder: (c) => AlertDialog(
                      title: const Text('继续到身份提供方？'),
                      content: Text(url.origin),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(c, false),
                          child: const Text('取消'),
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(c, true),
                          child: const Text('继续'),
                        ),
                      ],
                    ),
                  );
                  if (allow != true) return NavigationActionPolicy.CANCEL;
                }
                return NavigationActionPolicy.ALLOW;
              },
              onLoadStart: (_, url) {
                if (mounted) setState(() => domain = url?.host);
              },
              onProgressChanged: (_, p) {
                if (mounted) setState(() => progress = p);
              },
              onLoadStop: complete,
              onReceivedError: (_, r, e) {
                if (mounted && r.isForMainFrame == true) {
                  setState(() => problem = '无法载入登录页面，请检查网络并重试。');
                }
              },
              onPermissionRequest: (_, r) async => PermissionResponse(
                resources: r.resources,
                action: PermissionResponseAction.DENY,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
