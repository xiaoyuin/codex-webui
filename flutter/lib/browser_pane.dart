import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

Uri? browserTarget(String input) {
  final raw = input.trim();
  if (raw.isEmpty || raw.startsWith('/') || raw.contains('\\')) return null;
  final local = RegExp(
    r'^(localhost|127(?:\.\d{1,3}){3}|\[::1\])(:\d+)?([/?#]|$)',
    caseSensitive: false,
  ).hasMatch(raw);
  final scheme =
      RegExp(r'^[a-z][\w+.-]*:', caseSensitive: false).hasMatch(raw) &&
      !RegExp(r'^[\w.-]+:\d+([/?#]|$)').hasMatch(raw);
  final uri = Uri.tryParse(scheme ? raw : '${local ? 'http' : 'https'}://$raw');
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.host.contains('%') ||
      !['http', 'https'].contains(uri.scheme)) {
    return null;
  }
  return uri;
}

class BrowserPane extends StatefulWidget {
  const BrowserPane({super.key});
  @override
  State<BrowserPane> createState() => _BrowserState();
}

class _BrowserState extends State<BrowserPane> {
  final address = TextEditingController();
  InAppWebViewController? controller;
  Uri? target;
  String? error;
  bool loading = false, back = false, forward = false;
  late final Future<WebViewEnvironment?> environment = prepare();
  Future<WebViewEnvironment?> prepare() async {
    if (!Platform.isWindows) return null;
    final path = (await getApplicationSupportDirectory()).path;
    return WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(userDataFolder: '$path\\Preview'),
    );
  }

  @override
  void dispose() {
    address.dispose();
    super.dispose();
  }

  void fail(String message) {
    if (mounted) {
      setState(() {
        error = message;
        loading = false;
      });
    }
  }

  Future<void> go() async {
    final uri = browserTarget(address.text);
    if (uri == null) {
      fail('请输入有效的 HTTP 或 HTTPS 地址');
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      error = null;
      target = uri;
      loading = true;
    });
    try {
      await controller?.loadUrl(
        urlRequest: URLRequest(url: WebUri(uri.toString())),
      );
    } catch (_) {
      fail('页面加载失败');
    }
  }

  Future<void> sync(InAppWebViewController c, WebUri? url) async {
    if (url == null || browserTarget(url.toString()) == null) return;
    final b = await c.canGoBack(), f = await c.canGoForward();
    if (!mounted || controller != c) return;
    setState(() {
      address.text = url.toString();
      target = url;
      back = b;
      forward = f;
      loading = false;
    });
  }

  Future<void> external() async {
    final url = browserTarget(address.text);
    if (url == null) return;
    try {
      if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
        fail('无法打开外部浏览器');
      }
    } catch (_) {
      fail('无法打开外部浏览器');
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Row(
        children: [
          IconButton(
            tooltip: '后退',
            onPressed: back ? () => controller?.goBack() : null,
            icon: const Icon(Icons.chevron_left),
          ),
          IconButton(
            tooltip: '前进',
            onPressed: forward ? () => controller?.goForward() : null,
            icon: const Icon(Icons.chevron_right),
          ),
          IconButton(
            tooltip: '刷新网页',
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: target == null
                ? null
                : () {
                    setState(() => error = null);
                    controller?.reload();
                  },
          ),
          Expanded(
            child: TextField(
              controller: address,
              onSubmitted: (_) => go(),
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(isDense: true, hintText: '网址'),
            ),
          ),
          IconButton(
            tooltip: '外部打开',
            onPressed: external,
            icon: const Icon(Icons.open_in_new, size: 17),
          ),
        ],
      ),
      if (loading) const LinearProgressIndicator(),
      if (error != null)
        Padding(padding: const EdgeInsets.all(8), child: Text(error!)),
      Expanded(
        child: target == null
            ? const Center(child: Text('输入网址以浏览页面'))
            : FutureBuilder<WebViewEnvironment?>(
                future: environment,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return const Center(child: Text('需要 WebView2，请使用外部浏览器'));
                  }
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const SizedBox();
                  }
                  return InAppWebView(
                    webViewEnvironment: snapshot.data,
                    initialUrlRequest: URLRequest(
                      url: WebUri(target.toString()),
                    ),
                    initialSettings: InAppWebViewSettings(
                      incognito: true,
                      sharedCookiesEnabled: false,
                      thirdPartyCookiesEnabled: false,
                      allowFileAccess: false,
                      allowContentAccess: false,
                      allowFileAccessFromFileURLs: false,
                      allowUniversalAccessFromFileURLs: false,
                      javaScriptCanOpenWindowsAutomatically: false,
                      useShouldOverrideUrlLoading: true,
                      isInspectable: false,
                    ),
                    onWebViewCreated: (c) => controller = c,
                    shouldOverrideUrlLoading: (_, a) async =>
                        browserTarget(a.request.url?.toString() ?? '') != null
                        ? NavigationActionPolicy.ALLOW
                        : NavigationActionPolicy.CANCEL,
                    onPermissionRequest: (_, r) async => PermissionResponse(
                      resources: r.resources,
                      action: PermissionResponseAction.DENY,
                    ),
                    onLoadStop: sync,
                    onLoadStart: (_, u) {
                      if (mounted) setState(() => loading = true);
                    },
                    onReceivedError: (_, req, e) {
                      if (req.isForMainFrame == true) fail('网页未能加载，可尝试外部打开');
                    },
                  );
                },
              ),
      ),
    ],
  );
}
