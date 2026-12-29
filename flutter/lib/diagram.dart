import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Fences are text, never script. Do not allow document directives, callbacks,
/// embedded media, CSS or hyperlinks in a preview. Unhandled syntax stays code.
String? diagramKind(String language, String source) {
  final lang = language.trim().toLowerCase();
  if (!const {
        'mermaid',
        'flowchart',
        'flow',
        'flowchart.js',
        'mmd',
      }.contains(lang) ||
      source.isEmpty ||
      source.length > 24000 ||
      source.split('\n').length > 500) {
    return null;
  }
  if (RegExp(
    r'(^\s*---|%%\s*\{|\b(?:click|href|callback|javascript|url|linkStyle|classDef)\b|<\s*/?[A-Za-z][^>]*>|://|:>|\x00|__proto__|\bprototype\b|\bconstructor\b)',
    multiLine: true,
    caseSensitive: false,
  ).hasMatch(
    source.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' '),
  )) {
    return null;
  }
  if (lang != 'mermaid' &&
      lang != 'mmd' &&
      RegExp(r'^\s*[\w.-]+\s*=>', multiLine: true).hasMatch(source)) {
    return 'classic';
  }
  return 'mermaid';
}

// Serial, disposable offline WebViews. Flutter receives a bounded PNG instead
// of an interactive page. Never share the sign-in view, cookies or its bridge.
class _DiagramEngine {
  static Future<void> _tail = Future.value();
  static Future<Uint8List?> render(
    String kind,
    String text,
    bool dark,
    bool Function() current,
  ) {
    final result = _tail.then((_) async {
      if (!current() ||
          !(Platform.isIOS || Platform.isAndroid || Platform.isMacOS)) {
        return null;
      }
      return _draw(kind, text, dark, current);
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static Future<Uint8List> _draw(
    String kind,
    String text,
    bool dark,
    bool Function() current,
  ) async {
    final name = kind == 'classic' ? 'flowchart' : 'mermaid';
    final encoded = await rootBundle.loadString(
      'assets/diagrams/$name.js.gz.b64',
    );
    final engine = utf8
        .decode(gzip.decode(base64Decode(encoded)))
        .replaceFirst(
          'globalThis.__esbuild_esm_mermaid_nm[',
          '__esbuild_esm_mermaid_nm[',
        );
    final glue = await rootBundle.loadString('assets/diagrams/render.js');
    if (!current()) throw StateError('gone');
    final ready = Completer<InAppWebViewController>();
    final view = HeadlessInAppWebView(
      initialSize: const Size(880, 620),
      initialData: InAppWebViewInitialData(
        data:
            """<!DOCTYPE html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'"></head><body><div id="stage"></div></body></html>""",
      ),
      initialSettings: InAppWebViewSettings(
        incognito: true,
        sharedCookiesEnabled: false,
        allowContentAccess: false,
        allowFileAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        blockNetworkLoads: true,
        javaScriptCanOpenWindowsAutomatically: false,
        allowsLinkPreview: false,
        disableContextMenu: true,
        useShouldOverrideUrlLoading: true,
      ),
      shouldOverrideUrlLoading: (_, action) async =>
          action.request.url?.toString() == 'about:blank'
          ? NavigationActionPolicy.ALLOW
          : NavigationActionPolicy.CANCEL,
      onPermissionRequest: (_, request) async => PermissionResponse(
        resources: request.resources,
        action: PermissionResponseAction.DENY,
      ),
      onLoadStop: (controller, _) {
        if (!ready.isCompleted) ready.complete(controller);
      },
    );
    const timeout = Duration(seconds: 9);
    try {
      await view.run().timeout(timeout);
      final controller = await ready.future.timeout(timeout);
      if (!current()) throw StateError('gone');
      await controller
          .evaluateJavascript(source: '$engine\n;$glue\n;void 0;')
          .timeout(timeout);
      final result = await controller
          .callAsyncJavaScript(
            functionBody: 'return await window.drawDiagram(sourceText, night);',
            arguments: {'sourceText': text, 'night': dark},
          )
          .timeout(timeout);
      final png = result?.value;
      if (png is! String ||
          png.length > 9000000 ||
          !png.startsWith('iVBORw0KGgo')) {
        throw const FormatException('invalid diagram');
      }
      return base64Decode(png);
    } finally {
      await view.dispose().timeout(const Duration(seconds: 2));
    }
  }
}

class Diagram extends StatefulWidget {
  const Diagram({
    super.key,
    required this.source,
    required this.kind,
    required this.fallback,
    required this.english,
  });
  final String source, kind;
  final bool english;
  final Widget fallback;
  @override
  State<Diagram> createState() => _DiagramState();
}

class _DiagramState extends State<Diagram> {
  Timer? timer;
  int ticket = 0;
  bool? night;
  bool code = false, failed = false;
  Uint8List? png;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dark = Theme.of(context).brightness == Brightness.dark;
    if (dark != night) {
      night = dark;
      _refresh();
    }
  }

  @override
  void didUpdateWidget(Diagram old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source || old.kind != widget.kind) _refresh();
  }

  void _refresh() {
    timer?.cancel();
    final stamp = ++ticket;
    failed = false;
    png = null;
    bool current() => mounted && stamp == ticket;
    timer = Timer(const Duration(milliseconds: 280), () async {
      Uint8List? value;
      try {
        value = await _DiagramEngine.render(
          widget.kind,
          widget.source,
          night!,
          current,
        );
      } catch (_) {
        /* The original code remains available. */
      }
      if (current()) {
        setState(() {
          png = value;
          failed = value == null;
        });
      }
    });
  }

  @override
  void dispose() {
    ++ticket;
    timer?.cancel();
    super.dispose();
  }

  String tr(String zh, String en) => widget.english ? en : zh;
  Future<void> zoom(Uint8List data, String name) => showDialog<void>(
    context: context,
    builder: (c) => Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(title: Text(name)),
        body: SafeArea(
          child: InteractiveViewer(
            minScale: 1,
            maxScale: 10,
            child: Center(child: Image.memory(data, fit: BoxFit.contain)),
          ),
        ),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final name = widget.kind == 'classic' ? 'Flowchart' : 'Mermaid';
    final data = png;
    if (failed) return widget.fallback;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    name,
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: code
                      ? tr('查看图表', 'Show diagram')
                      : tr('查看源码', 'Show source'),
                  onPressed: () => setState(() => code = !code),
                  icon: Icon(
                    code ? Icons.schema_outlined : Icons.code,
                    size: 19,
                  ),
                ),
                if (data != null && !code)
                  IconButton(
                    tooltip: tr('放大图表', 'Expand diagram'),
                    onPressed: () => zoom(data, name),
                    icon: const Icon(Icons.open_in_full, size: 18),
                  ),
              ],
            ),
            if (code)
              widget.fallback
            else if (data == null)
              SizedBox(
                height: 88,
                child: Center(
                  child: Text(
                    tr('正在绘图…', 'Rendering diagram…'),
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                ),
              )
            else
              Semantics(
                label: tr('放大图表', 'Expand diagram'),
                button: true,
                child: GestureDetector(
                  onTap: () => zoom(data, name),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: Image.memory(data, fit: BoxFit.contain),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
