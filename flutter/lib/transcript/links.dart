part of '../transcript.dart';

final _extension = RegExp(
  r'(?:\.(?:avif|bmp|gif|jpe?g|png|webp|mp4|mov|m4v|webm|md|markdown|txt|log(?:\.\d+)?|csv|tsv|jsonl?|ya?ml|toml|ini|xml|html?|css|scss|[cm]?js|tsx?|jsx|dart|py|rb|go|rs|java|kt|c|cpp|h|hpp|sh|bash|zsh|sql|diff|patch)|(?:^|/)(?:Dockerfile|Makefile))$',
  caseSensitive: false,
);
String? _filePath(String href, {bool encoded = true}) {
  if (href.isEmpty || href.contains(RegExp(r'[?#]'))) return null;
  var path = href.replaceFirst(
    RegExp(r'^(file://|sandbox:)', caseSensitive: false),
    '',
  );
  if (encoded && path.contains('%')) {
    try {
      path = Uri.decodeComponent(path);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }
  path = path.replaceFirst(RegExp(r':\d+(-\d+)?$'), '');
  if (path.isEmpty ||
      path.startsWith('//') ||
      path.startsWith(r'\\') ||
      path.contains(RegExp(r'[\x00-\x1f]'))) {
    return null;
  }
  if (RegExp(r'^(?:/|~/|\.{1,2}/|[A-Za-z]:[\\/])').hasMatch(path)) return path;
  if (RegExp(r'^[a-z][\w+.-]*:', caseSensitive: false).hasMatch(path)) {
    return null;
  }
  return _extension.hasMatch(path) ? path : null;
}

class _Citation extends md.InlineSyntax {
  _Citation()
    : super(
        r':codex-file-citation\{([^}\r\n]*)\}',
        caseSensitive: false,
        startCharacter: 58,
      );
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final field = RegExp(
      r'''(?:^|\s)path\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s]+))''',
      caseSensitive: false,
    ).firstMatch(match[1]!);
    final path = _filePath(
      field?[1] ?? field?[2] ?? field?[3] ?? '',
      encoded: false,
    );
    if (path == null) {
      parser.addNode(md.Text(match[0]!));
    } else {
      parser.addNode(
        md.Element.text('a', path.split(RegExp(r'[/\\]')).last)
          ..attributes['path'] = path,
      );
    }
    return true;
  }
}

Uri? _webUri(String href) {
  if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(href) ||
      href.contains(RegExp(r'[\s\\\x00-\x1f]'))) {
    return null;
  }
  final uri = Uri.tryParse(href);
  return uri != null && uri.host.isNotEmpty && uri.userInfo.isEmpty
      ? uri
      : null;
}

Future<void> _confirmLink(BuildContext context, Uri uri) async {
  final open = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('在浏览器中打开？'),
      scrollable: true,
      content: SelectableText(uri.toString()),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(c, true),
          child: const Text('打开'),
        ),
      ],
    ),
  );
  if (open != true || !context.mounted) return;
  try {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
  } catch (_) {
    /* Platform has no handler. */
  }
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('无法打开链接')));
  }
}

class _Link extends StatelessWidget {
  const _Link(this.label, this.onTap);
  final String label;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => Semantics(
    link: true,
    child: InkWell(
      onTap: onTap,
      child: Text(
        label,
        style: TextStyle(
          color: Theme.of(context).colorScheme.primary,
          decoration: TextDecoration.underline,
        ),
      ),
    ),
  );
}
