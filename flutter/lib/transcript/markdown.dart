part of '../transcript.dart';

// Inline syntaxes run before Markdown's escape rules, but never inside code
// spans or fences. No interpolation into HTML or external rendering service.
class _TeX extends md.InlineSyntax {
  _TeX()
    : super(
        r'(?<!\\)\\\[([\s\S]+?)\\\]|(?<!\\)\\\(([\s\S]+?)\\\)|\$\$([\s\S]+?)\$\$|(?<![\\\w$])\$([^$\n]+?)\$(?!\d)',
      );
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final body = (match[1] ?? match[2] ?? match[3] ?? match[4]!).trim();
    if (body.isEmpty ||
        body.length > 4096 ||
        match[4] != null && RegExp(r'^\d+(?:\.\d+)?(?:\s|$)').hasMatch(body)) {
      parser.addNode(md.Text(match[0]!));
    } else {
      parser.addNode(
        md.Element.text(
          match[1] != null || match[3] != null ? 'display' : 'math',
          body,
        ),
      );
    }
    return true;
  }
}

class _CjkBold extends md.InlineSyntax {
  _CjkBold()
    : super(
        r'(?<!\*)\*\*(?![\s*])([^*\n]*[\u2e80-\u9fff\uf900-\ufaff\uff00-\uffef][^*\n]*?)\*\*(?!\*)',
        startCharacter: 42,
      );
  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(
      md.Element('strong', parser.document.parseInline(match[1]!)),
    );
    return true;
  }
}

class _Markdown extends StatefulWidget {
  const _Markdown(this.source, this.photo, this.onFile, this.chat);
  final Transcript chat;
  final ValueChanged<String>? onFile;
  final String source;
  final Widget Function(String, String) photo;
  @override
  State<_Markdown> createState() => _MarkdownState();
}

class _MarkdownState extends State<_Markdown> {
  // Reuse parsed blocks on unrelated session updates. Clearing the state also
  // releases the AST when the list recycles a turn, including private messages.
  List<md.Node>? blocks;
  final formulas = <md.Node, Math>{};
  @override
  void didUpdateWidget(_Markdown old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source) {
      blocks = null;
      formulas.clear();
    }
  }

  late ColorScheme colors;
  @override
  Widget build(BuildContext context) {
    colors = Theme.of(context).colorScheme;
    blocks ??= md.Document(
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
      inlineSyntaxes: [_TeX(), _CjkBold(), _Citation()],
    ).parseLines(widget.source.split('\n'));
    return column(blocks!);
  }

  Widget column(List<md.Node> nodes) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final n in nodes)
        Padding(padding: const EdgeInsets.only(bottom: 6), child: block(n)),
    ],
  );
  Widget block(md.Node n) {
    if (n is! md.Element) return Text(n.textContent);
    final children = n.children ?? const <md.Node>[];
    switch (n.tag) {
      case 'pre':
        final code = children.firstOrNull;
        final lang = code is md.Element
            ? code.attributes['class']?.replaceFirst('language-', '') ?? ''
            : '';
        final source = n.textContent.replaceFirst(RegExp(r'\n$'), '');
        final kind = diagramKind(lang, source);
        final panel = _Panel(
          title: lang.isEmpty ? (widget.chat.english ? 'Code' : '代码') : lang,
          english: widget.chat.english,
          language: lang,
          source: source,
          code: true,
        );
        if (kind == null) return panel;
        return Diagram(
          kind: kind,
          source: source,
          fallback: panel,
          english: widget.chat.english,
        );
      case 'hr':
        return const Divider();
      case 'blockquote':
        return Container(
          padding: const EdgeInsetsDirectional.only(start: 12),
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: colors.outlineVariant, width: 3),
            ),
          ),
          child: column(children),
        );
      case 'table':
        final rows = children
            .whereType<md.Element>()
            .expand((group) => group.children ?? const <md.Node>[])
            .whereType<md.Element>();
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            border: TableBorder.all(color: colors.outlineVariant),
            children: [
              for (final (index, row) in rows.indexed)
                TableRow(
                  decoration: index == 0
                      ? BoxDecoration(color: colors.surfaceContainer)
                      : null,
                  children: [
                    for (final cell in row.children!.whereType<md.Element>())
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 320),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: Text.rich(
                            span(cell),
                            textAlign: switch (cell.attributes['align']) {
                              'center' => TextAlign.center,
                              'right' => TextAlign.right,
                              _ => TextAlign.start,
                            },
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
        );
      case 'ul':
      case 'ol':
        final start = int.tryParse(n.attributes['start'] ?? '') ?? 1;
        return Column(
          children: [
            for (final (index, li) in children.indexed)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(n.tag == 'ol' ? '${start + index}.  ' : '•  '),
                  Expanded(child: block(li)),
                ],
              ),
          ],
        );
      case 'li':
        final parts = <Widget>[], inline = <InlineSpan>[];
        void flush() {
          if (inline.isNotEmpty) {
            parts.add(Text.rich(TextSpan(children: inline.toList())));
            inline.clear();
          }
        }
        for (final c in children) {
          if (c is md.Element &&
              const [
                'ul',
                'ol',
                'p',
                'pre',
                'blockquote',
                'table',
              ].contains(c.tag)) {
            flush();
            parts.add(block(c));
          } else {
            inline.add(span(c));
          }
        }
        flush();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: parts,
        );
      default:
        return Text.rich(span(n));
    }
  }

  InlineSpan span(md.Node n) {
    if (n is! md.Element) return TextSpan(text: n.textContent);
    final tag = n.tag;
    if (tag == 'a' || tag == 'img') {
      final href = n.attributes['href'] ?? n.attributes['src'] ?? '';
      final source =
          n.attributes['path'] ?? _filePath(href) ?? _webUri(href)?.toString();
      if (source != null && isVideoPath(source)) {
        final title = tag == 'img' ? n.attributes['alt'] ?? '' : n.textContent;
        final name = source.split('?').first.split('/').last;
        final thread = widget.chat.thread;
        final projectless =
            thread['projectless'] == true ||
            thread['workspaceKind'] == 'projectless';
        final cwd = projectless
            ? null
            : thread['cwd'] ?? thread['sidebarProject']?['path'];
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: VideoLink(
            label: title.isEmpty || title == href ? name : title,
            source: source,
            api: widget.chat.api,
            cwd: cwd is String ? cwd : null,
          ),
        );
      }
    }
    if (tag == 'a') {
      final href = n.attributes['href'] ?? '';
      final local = n.attributes['path'] ?? _filePath(href);
      final uri = local == null ? _webUri(href) : null;
      final file = widget.onFile;
      if (local != null && file != null) {
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: _Link(n.textContent, () => file(local)),
        );
      }
      if (uri != null) {
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: _Link(n.textContent, () => _confirmLink(context, uri)),
        );
      }
      return TextSpan(text: n.textContent);
    }
    if (tag == 'img') {
      return WidgetSpan(
        child: widget.photo(
          n.attributes['src'] ?? '',
          n.attributes['alt'] ?? '',
        ),
      );
    }
    if (tag == 'br') return const TextSpan(text: '\n');
    if (tag == 'input') {
      return TextSpan(text: n.attributes.containsKey('checked') ? '☑ ' : '☐ ');
    }
    if (tag == 'display' || tag == 'math') {
      final formula = formulas.putIfAbsent(
        n,
        () => Math.tex(
          n.textContent,
          mathStyle: tag == 'display' ? MathStyle.display : MathStyle.text,
          onErrorFallback: (_) => Text(n.textContent),
        ),
      );
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: formula,
        ),
      );
    }
    final heading = const {
      'h1': 22.0,
      'h2': 20.0,
      'h3': 18.0,
      'h4': 16.0,
      'h5': 15.0,
      'h6': 14.0,
    }[tag];
    return TextSpan(
      style: TextStyle(
        fontSize: heading,
        fontWeight: heading != null || tag == 'strong' || tag == 'th'
            ? FontWeight.w600
            : null,
        fontStyle: tag == 'em' ? FontStyle.italic : null,
        fontFamily: tag == 'code' ? 'monospace' : null,
        backgroundColor: tag == 'code' ? colors.surfaceContainer : null,
        decoration: tag == 'del' ? TextDecoration.lineThrough : null,
        color: tag == 'a' ? colors.primary : null,
      ),
      children: [for (final c in n.children ?? const <md.Node>[]) span(c)],
    );
  }
}
