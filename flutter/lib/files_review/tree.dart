import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;

import '../bridge.dart';
import '../session.dart';
import '../video_preview.dart';

String? _root(Session s) {
  final current = s.current;
  final root = current == null
      ? (s.project?['path'])
      : current['projectless'] == true
      ? null
      : current['cwd'];
  return root is String && root.trim().isNotEmpty ? root : null;
}

typedef SaveWorkspaceFile = Future<bool> Function(String name, Uint8List bytes);

Future<bool> _saveFile(String name, Uint8List bytes) async {
  // Neither the destination nor any directory is supplied by the server.
  final location = await getSaveLocation(
    suggestedName: name.replaceAll(RegExp(r'[\\/:\x00-\x1F]'), '_'),
  );
  if (location == null) return false;
  await XFile.fromData(bytes).saveTo(location.path);
  return true;
}

class FilesPane extends StatelessWidget {
  const FilesPane({
    super.key,
    required this.session,
    this.saveFile = _saveFile,
  });
  final SaveWorkspaceFile saveFile;
  final Session session;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (_, _) {
      final root = _root(session);
      if (root == null) return const Center(child: Text('此对话没有项目文件夹'));
      if (session.offline) return const Center(child: Text('已离线，恢复连接后将重新加载文件'));
      if (session.api is! WebApi) return const Center(child: Text('文件服务不可用'));
      return _Tree(
        key: ValueKey((session, session.id, root)),
        session: session,
        root: root,
        saveFile: saveFile,
      );
    },
  );
}

class _Contents extends StatelessWidget {
  const _Contents({required this.name, required this.bytes});
  final String name;
  final Uint8List bytes;
  @override
  Widget build(BuildContext context) {
    if (bytes.isEmpty) return const Center(child: Text('此文件为空'));
    final ext = name.split('.').last.toLowerCase();
    if (['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp'].contains(ext)) {
      return InteractiveViewer(
        maxScale: 8,
        child: Image.memory(
          bytes,
          cacheWidth: 2048,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => const Center(child: Text('图片不可用，请下载后查看')),
        ),
      );
    }
    const limit = 512 * 1024;
    final truncated = bytes.length > limit;
    final head = Uint8List.sublistView(
      bytes,
      0,
      truncated ? limit : bytes.length,
    );
    if (head.contains(0)) return const Center(child: Text('二进制文件，请下载后查看'));
    final text = utf8.decode(head, allowMalformed: true);
    if (text.contains('\uFFFD') && !truncated) {
      return const Center(child: Text('二进制或非 UTF-8 文件，请下载后查看'));
    }
    final markdown = ['md', 'markdown', 'mdown'].contains(ext);
    final lines = text.split('\n');
    // Keep raw source available for large or truncated documents. Never load
    // external images or execute embedded HTML from workspace files.
    final nodes = markdown && !truncated
        ? md.Document(
            extensionSet: md.ExtensionSet.gitHubFlavored,
            encodeHtml: false,
          ).parseLines(lines)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (truncated)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('仅显示前 512 KiB，请下载查看完整文件。'),
          ),
        Expanded(
          child: SelectionArea(
            child: ListView.builder(
              primary: false,
              padding: const EdgeInsets.all(12),
              itemCount: nodes?.length ?? lines.length,
              itemBuilder: (_, i) => nodes == null
                  ? Text(
                      lines[i],
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 13,
                        height: 1.5,
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text.rich(_span(nodes[i])),
                    ),
            ),
          ),
        ),
      ],
    );
  }

  InlineSpan _span(md.Node node) {
    if (node is! md.Element) return TextSpan(text: node.textContent);
    final tag = node.tag;
    return TextSpan(
      style: TextStyle(
        fontWeight: ['strong', 'h1', 'h2', 'h3', 'th'].contains(tag)
            ? FontWeight.bold
            : null,
        fontSize: tag == 'h1'
            ? 22
            : tag == 'h2'
            ? 18
            : null,
        fontStyle: tag == 'em' ? FontStyle.italic : null,
        fontFamily: tag == 'code' ? 'monospace' : null,
      ),
      children: [
        if (tag == 'li') const TextSpan(text: '• '),
        if (tag == 'img') TextSpan(text: node.attributes['alt'] ?? '图片'),
        for (final child in node.children ?? <md.Node>[]) _span(child),
        if (['li', 'br', 'tr'].contains(tag)) const TextSpan(text: '\n'),
        if (['th', 'td'].contains(tag)) const TextSpan(text: '  '),
      ],
    );
  }
}

class _Tree extends StatefulWidget {
  const _Tree({
    super.key,
    required this.session,
    required this.root,
    required this.saveFile,
  });
  final SaveWorkspaceFile saveFile;
  final Session session;
  final String root;
  @override
  State<_Tree> createState() => _TreeState();
}

typedef _Entry = ({String name, String path, bool folder});

class _TreeState extends State<_Tree> {
  WebApi get api => widget.session.api as WebApi;
  final expanded = <String>{};
  final levels = <String, List<_Entry>>{};
  final errors = <String, String>{};
  final pending = <String>{};
  int epoch = 0;
  _Entry? preview;
  Uint8List? data;
  String? previewError, notice;
  bool saving = false;
  int request = 0;

  Future<Uint8List> _fetch(_Entry entry) => api.download(
    '/api/files/download',
    {'cwd': widget.root, 'path': entry.path},
  );

  Future<void> _open(_Entry? entry) async {
    if (entry != null && isVideoPath(entry.path)) {
      await showVideoPreview(
        context,
        label: entry.name,
        source: entry.path,
        api: widget.session.api,
        cwd: widget.root,
        save: widget.saveFile,
      );
      return;
    }
    final stamp = ++request;
    setState(() {
      preview = entry;
      previewError = notice = null;
      data = null;
    });
    if (entry == null) return;
    try {
      final bytes = await _fetch(entry);
      if (mounted && request == stamp) setState(() => data = bytes);
    } catch (e) {
      if (mounted && request == stamp) {
        setState(() => previewError = displayError(e));
      }
    }
  }

  Future<void> _download(_Entry entry) async {
    if (saving) return;
    setState(() {
      saving = true;
      notice = null;
    });
    try {
      final bytes = entry == preview && data != null
          ? data!
          : await _fetch(entry);
      if (!mounted || _root(widget.session) != widget.root) return;
      final saved = await widget.saveFile(entry.name, bytes);
      if (mounted && saved) notice = '已保存 ${entry.name}';
    } on UnimplementedError {
      notice = '此平台不支持选择保存位置';
    } catch (e) {
      notice = '保存失败：${displayError(e)}';
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget _downloadButton(_Entry entry) => IconButton(
    tooltip: '下载文件',
    onPressed: saving ? null : () => _download(entry),
    icon: const Icon(Icons.download_outlined, size: 20),
  );
  Widget _notice() => Row(
    children: [
      Expanded(
        child: Text(notice!, maxLines: 3, overflow: TextOverflow.ellipsis),
      ),
      IconButton(
        onPressed: () => setState(() => notice = null),
        icon: const Icon(Icons.close),
      ),
    ],
  );

  Widget _preview(_Entry entry) => Column(
    children: [
      Row(
        children: [
          IconButton(
            tooltip: '关闭预览',
            onPressed: () => _open(null),
            icon: const Icon(Icons.arrow_back),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                Text(
                  entry.path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '刷新预览',
            onPressed: saving ? null : () => _open(entry),
            icon: const Icon(Icons.refresh),
          ),
          if (data != null || previewError != null) _downloadButton(entry),
        ],
      ),
      if (notice != null) _notice(),
      if (saving || (data == null && previewError == null))
        const LinearProgressIndicator(),
      if (previewError != null)
        Expanded(child: Center(child: Text('无法加载预览：$previewError'))),
      if (data != null)
        Expanded(
          child: _Contents(name: entry.name, bytes: data!),
        ),
    ],
  );

  @override
  void initState() {
    super.initState();
    _load(widget.root);
  }

  void _refresh() {
    epoch++;
    levels.clear();
    errors.clear();
    pending.clear();
    expanded.clear();
    _load(widget.root);
  }

  Future<void> _load(String path) async {
    if (pending.contains(path)) return;
    final stamp = epoch;
    setState(() {
      pending.add(path);
      errors.remove(path);
    });
    try {
      final data = await api.getJson('/api/folders', {
        'workspaceRoot': widget.root,
        'path': path,
      });
      if (!mounted || stamp != epoch) return;
      if (data['folders'] is! List) throw const FormatException('目录数据无效');
      final directory = (data['path'] is String ? data['path'] as String : path)
          .replaceFirst(RegExp(r'/+$'), '');
      if (path.startsWith('/') &&
          directory != path.replaceFirst(RegExp(r'/+$'), '')) {
        throw const FormatException('目录不匹配');
      }
      final entries = <_Entry>[];
      for (final group in ['folders', 'files']) {
        for (final row in rows(data[group])) {
          final name = row['name'], child = row['path'];
          if (name is! String ||
              child is! String ||
              name.isEmpty ||
              name == '.' ||
              name == '..' ||
              name.contains('/') ||
              child != '$directory/$name') {
            continue;
          }
          entries.add((name: name, path: child, folder: group == 'folders'));
        }
      }
      levels[path] = entries;
    } catch (e) {
      if (mounted && stamp == epoch) errors[path] = displayError(e);
    } finally {
      if (mounted && stamp == epoch) setState(() => pending.remove(path));
    }
  }

  void _toggle(String path) {
    setState(() {
      if (!expanded.remove(path)) expanded.add(path);
    });
    if (expanded.contains(path) && !levels.containsKey(path)) _load(path);
  }

  Iterable<WidgetBuilder> _rows(String path, int depth) sync* {
    final entries = levels[path];
    final indent = EdgeInsets.only(
      left: 12 + depth.clamp(0, 7) * 14.0,
      right: 8,
    );
    if (errors[path] != null) {
      yield (_) => Padding(
        padding: indent,
        child: Row(
          children: [
            Expanded(child: Text('加载文件失败：${errors[path]}')),
            TextButton(onPressed: () => _load(path), child: const Text('重试')),
          ],
        ),
      );
    } else if (entries == null) {
      yield (_) =>
          Padding(padding: indent, child: const LinearProgressIndicator());
    } else if (entries.isEmpty) {
      yield (_) => Padding(padding: indent, child: const Text('此文件夹为空'));
    } else {
      for (final entry in entries) {
        final open = expanded.contains(entry.path);
        yield (context) => InkWell(
          onTap: entry.folder ? () => _toggle(entry.path) : () => _open(entry),
          child: Padding(
            padding: indent,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                children: [
                  if (entry.folder)
                    Icon(
                      open ? Icons.expand_more : Icons.chevron_right,
                      size: 18,
                    )
                  else
                    const SizedBox(width: 18),
                  Icon(
                    entry.folder
                        ? (open ? Icons.folder_open : Icons.folder_outlined)
                        : isVideoPath(entry.path)
                        ? Icons.play_circle_outline
                        : Icons.insert_drive_file_outlined,
                    size: 18,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Tooltip(
                      message: entry.path,
                      child: Text(
                        entry.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (!entry.folder) _downloadButton(entry),
                ],
              ),
            ),
          ),
        );
        if (entry.folder && open && depth < 128) {
          yield* _rows(entry.path, depth + 1);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (preview != null) return _preview(preview!);
    final builders = _rows(widget.root, 0).toList();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 14),
          child: Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: widget.root,
                  child: Text(
                    widget.root,
                    style: Theme.of(context).textTheme.titleSmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              IconButton(
                tooltip: '刷新文件',
                onPressed: _refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (saving) const LinearProgressIndicator(),
        if (notice != null) _notice(),
        Expanded(
          child: ListView.builder(
            primary: false,
            itemCount: builders.length,
            itemBuilder: (context, i) => builders[i](context),
          ),
        ),
      ],
    );
  }
}
