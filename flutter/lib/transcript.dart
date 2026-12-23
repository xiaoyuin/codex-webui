import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;
import 'bridge.dart';
import 'session.dart';

class Transcript extends StatelessWidget {
  const Transcript({
    super.key,
    required this.api,
    required this.thread,
    required this.turns,
    this.scroll,
    this.earlier,
  });
  final Channel api;
  final Obj thread;
  final List<Obj> turns;
  final ScrollController? scroll;
  final VoidCallback? earlier;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget photo(String path) => _Photo(
      key: ValueKey((thread['id'], path)),
      api: api,
      thread: thread,
      path: path,
    );
    Widget text(String value) {
      if (!value.contains(RegExp(r'[`*_\[\n#>]'))) return Text(value);
      final doc = md.Document(
        extensionSet: md.ExtensionSet.gitHubFlavored,
        encodeHtml: false,
      );
      InlineSpan span(md.Node n) {
        if (n is! md.Element) return TextSpan(text: n.textContent);
        final tag = n.tag;
        final src = n.attributes['src'];
        if (tag == 'img' && src != null) return WidgetSpan(child: photo(src));
        return TextSpan(
          style: TextStyle(
            fontWeight: ['strong', 'h1', 'h2', 'h3', 'th'].contains(tag)
                ? FontWeight.w600
                : null,
            fontSize: tag == 'h1'
                ? 21
                : tag == 'h2'
                ? 18
                : null,
            fontStyle: tag == 'em' ? FontStyle.italic : null,
            fontFamily: tag == 'code' ? 'monospace' : null,
            backgroundColor: tag == 'code' ? colors.surfaceContainer : null,
            color: tag == 'a' ? colors.primary : null,
          ),
          children: [
            if (tag == 'li') const TextSpan(text: '•  '),
            for (final child in n.children ?? <md.Node>[]) span(child),
            if (['br', 'li', 'tr'].contains(tag)) const TextSpan(text: '\n'),
            if (['td', 'th'].contains(tag)) const TextSpan(text: '   '),
          ],
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final n in doc.parseLines(value.split('\n')))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: n is md.Element && n.tag == 'pre'
                  ? Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Text(
                          n.textContent.trimRight(),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                          ),
                        ),
                      ),
                    )
                  : Text.rich(span(n)),
            ),
        ],
      );
    }

    Widget item(Obj i) {
      final type = i['type'];
      if (type == 'userMessage') {
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 10),
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 15),
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: .055),
              borderRadius: BorderRadius.circular(19),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final c in rows(i['content']))
                  if (c['type'] == 'text')
                    Text(c['text'] ?? '')
                  else if (c['type'] == 'localImage' || c['type'] == 'image')
                    photo(c['path'] ?? c['url'] ?? ''),
              ],
            ),
          ),
        );
      }
      if (type == 'agentMessage') {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: text(i['text'] ?? ''),
        );
      }
      if (type == 'contextCompaction') {
        return const Center(
          child: Padding(
            padding: EdgeInsets.all(10),
            child: Text(
              '上下文已压缩',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
        );
      }
      if (type == 'imageView') return photo(i['path'] ?? '');
      if (type == 'collabAgentToolCall') return const SizedBox.shrink();
      final label = const {
        'commandExecution': '终端',
        'fileChange': '文件修改',
        'mcpToolCall': '工具',
        'webSearch': '搜索',
        'plan': '计划',
        'reasoning': '思考',
      }[type];
      if (label == null) return const SizedBox.shrink();
      final value =
          i['command'] ??
          i['tool'] ??
          i['query'] ??
          i['text'] ??
          (i['summary'] as List?)?.join('\n') ??
          '';
      final details =
          i['aggregatedOutput'] ?? i['changes'] ?? i['error'] ?? value;
      if ('$details'.isEmpty && '$value'.isEmpty) {
        return const SizedBox.shrink();
      }
      return ExpansionTile(
        tilePadding: EdgeInsets.zero,
        dense: true,
        shape: const Border(),
        title: Text(
          '$label  $value',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
        ),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '$details',
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ],
      );
    }

    return SelectionArea(
      child: ListView.builder(
        controller: scroll,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: turns.length + (earlier == null ? 0 : 1),
        itemBuilder: (_, index) {
          if (index == turns.length) {
            return TextButton(onPressed: earlier, child: const Text('加载更早的消息'));
          }
          final t = turns[turns.length - 1 - index];
          final reason = t['error'];
          return DefaultTextStyle.merge(
            style: const TextStyle(fontSize: 15, height: 1.5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final i in rows(t['items'])) item(i),
                if (t['status'] == 'failed')
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '本轮失败：${reason is Map ? reason['message'] ?? '未知错误' : reason ?? '未知错误'}',
                      style: TextStyle(color: colors.error),
                    ),
                  ),
                if (t['status'] == 'interrupted')
                  const Text(
                    '已停止',
                    style: TextStyle(color: Colors.grey, fontSize: 12),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _Photo extends StatefulWidget {
  const _Photo({
    super.key,
    required this.api,
    required this.thread,
    required this.path,
  });
  final Channel api;
  final Obj thread;
  final String path;
  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  late final Future<Uint8List> bytes = load();
  Future<Uint8List> load() async {
    final path = widget.path;
    if (RegExp(r'^data:image/(png|jpeg|webp|gif);base64,').hasMatch(path) &&
        path.length < 35000000) {
      return base64Decode(path.split(',').last);
    }
    if (path.isEmpty || path.contains('://') || widget.api is! Bridge) {
      throw const FormatException('图片不可用');
    }
    return (widget.api as Bridge).image(
      widget.thread['id'],
      widget.thread['cwd'] ?? '',
      path,
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: bytes,
    builder: (_, s) {
      if (!s.hasData) return Text(s.hasError ? '图片不可用' : '加载图片…');
      final pic = Image.memory(
        s.data!,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Text('图片不可用'),
      );
      return GestureDetector(
        onTap: () => showDialog<void>(
          context: context,
          builder: (c) => Dialog.fullscreen(
            child: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: InteractiveViewer(maxScale: 5, child: pic),
                  ),
                  Align(
                    alignment: Alignment.topRight,
                    child: CloseButton(onPressed: () => Navigator.pop(c)),
                  ),
                ],
              ),
            ),
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 300),
          child: pic,
        ),
      );
    },
  );
}
