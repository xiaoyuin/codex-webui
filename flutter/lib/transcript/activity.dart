part of '../transcript.dart';

String _string(dynamic value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is List) return value.map(_string).join('\n');
  return const JsonEncoder.withIndent('  ').convert(value);
}

String _command(Obj i) =>
    i['command'] ??
    rows(
      i['commandActions'],
    ).map((a) => a['command']).whereType<String>().join('\n');
String _reasoning(Obj i) {
  final summary = _string(i['summary']).trim();
  return summary.isEmpty ? _string(i['content']).trim() : summary;
}

String _output(Obj i) {
  final output = i['output'];
  final body =
      i['aggregatedOutput'] ??
      (output is Map ? output['aggregatedOutput'] ?? output : output) ??
      i['result'] ??
      i['contentItems'] ??
      i['content'] ??
      i['text'];
  if (body is List) {
    return body.map((e) => _string(e is Map ? e['text'] ?? e : e)).join('\n');
  }
  return _string(body);
}

String _worked(Obj t) {
  num? elapsed(String start, String end, int unit) =>
      t[start] is num && t[end] is num ? (t[end] - t[start]) * unit : null;
  final ms =
      t['durationMs'] ??
      elapsed('startedAt', 'completedAt', 1000) ??
      elapsed('startedAtMs', 'completedAtMs', 1);
  if (ms is! num || !ms.isFinite || ms < 1000) return '已工作';
  final s = (ms / 1000).round();
  return [
    '已工作',
    if (s >= 60) '${s ~/ 60}m',
    if (s % 60 != 0) '${s % 60}s',
  ].join(' ');
}

const _icons = {
  'commandExecution': Icons.terminal,
  'fileChange': Icons.difference_outlined,
  'webSearch': Icons.search,
  'plan': Icons.checklist,
  'mcpToolCall': Icons.build_outlined,
  'dynamicToolCall': Icons.build_outlined,
  'reasoning': Icons.lightbulb_outline,
  'imageView': Icons.image_outlined,
};

// Only summarize unambiguous read-only commands. Anything compound, failed,
// or potentially mutating keeps its full terminal details.
(String, String, IconData)? _exploration(String command, bool active) {
  if (command.length > 1024 || command.contains(RegExp(r'[;<>|&`$()\n]'))) {
    return null;
  }
  final words = command.trim().split(RegExp(r'\s+'));
  final tool = words.first.split('/').last;
  final args = words.skip(1).where((v) => !v.startsWith('-'));
  if (tool == 'find' &&
      words.any((w) => RegExp(r'^-(delete|exec|ok|fprint|fls)').hasMatch(w))) {
    return null;
  }
  if (tool == 'fd' &&
      words.any((w) => RegExp(r'^(-[xX]|--exec)').hasMatch(w))) {
    return null;
  }
  return switch (tool) {
    'cat' || 'head' || 'tail' || 'bat' || 'less' => (
      active ? '正在读取' : '已读取',
      args.lastOrNull ?? '文件',
      Icons.description_outlined,
    ),
    'rg' ||
    'grep' ||
    'ag' ||
    'ack' => (active ? '正在搜索' : '已搜索', args.firstOrNull ?? '文件', Icons.search),
    'ls' ||
    'fd' ||
    'find' => (active ? '正在列出' : '已列出', args.firstOrNull ?? '文件', Icons.list),
    _ => null,
  };
}

class _Activity {
  _Activity(this.item, this.index);
  final Obj item;
  final int index;
  String get type => item['type'];
  dynamic get id => item['id'] ?? item['callId'] ?? item['requestId'] ?? index;
  bool get single => type == 'reasoning' || type == 'imageView';
  bool get active =>
      const ['inProgress', 'running', 'pendingInit'].contains(status(item));
  bool get stopped =>
      const ['interrupted', 'cancelled', 'canceled'].contains(status(item)) ||
      item['executionStatus'] == 'interrupted';
  dynamic get exit =>
      item['exitCode'] ??
      (item['output'] is Map ? item['output']['exitCode'] : null);
  bool get failed =>
      !stopped &&
      (const ['failed', 'declined', 'errored'].contains(status(item)) ||
          item['error'] != null ||
          item['success'] == false ||
          exit is num && exit != 0);
  late final exploration = type == 'commandExecution' && !failed && !stopped
      ? _exploration(_command(item), active)
      : null;
  String get label {
    if (exploration != null) return '${exploration!.$1}  ${exploration!.$2}';
    final name = switch (type) {
      'commandExecution' => '终端',
      'fileChange' => '文件修改',
      'reasoning' => '思考',
      'plan' => '计划',
      'webSearch' => '搜索',
      'imageView' => '查看图片',
      _ => '工具',
    };
    final detail = switch (type) {
      'commandExecution' => _command(item),
      'fileChange' => rows(
        item['changes'],
      ).map((c) => c['path'] ?? c['filePath']).whereType<String>().join(', '),
      'webSearch' => item['query'],
      'mcpToolCall' ||
      'dynamicToolCall' => [?item['server'], ?item['tool']].join(' · '),
      _ => null,
    };
    return [
      name,
      if (stopped) '已停止' else if (failed) '失败' else if (active) '进行中',
      if (detail != null && detail != '') _brief(detail),
    ].join('  ');
  }
}

class _Activities extends StatelessWidget {
  const _Activities({
    super.key,
    required this.events,
    required this.chat,
    required this.markdown,
  });
  final List<_Activity> events;
  final Transcript chat;
  final Widget Function(String, Obj) markdown;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget row(_Activity e) => e.exploration != null
        ? Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                Icon(
                  e.exploration!.$3,
                  size: 17,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    e.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: e.active
                          ? colors.primary
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          )
        : _Fold(
            key: ValueKey(('activity', key, e.id)),
            icon: e.failed ? Icons.error_outline : _icons[e.type]!,
            label: e.label,
            color: e.failed
                ? colors.error
                : e.active
                ? colors.primary
                : null,
            open: e.type == 'imageView' || e.type == 'reasoning' && e.active,
            body: () => details(e, colors),
          );
    if (events.length == 1) return row(events.first);
    final active = events.where((e) => e.active).lastOrNull;
    final failed = events.where((e) => e.failed).length;
    final label = [
      '${events.length} 项活动',
      if (active != null)
        active.label
      else
        ...events.map((e) => e.label.split('  ').first).toSet(),
      if (failed > 0) '$failed 失败',
    ].join(' · ');
    return _Fold(
      key: ValueKey(('group', key)),
      label: label,
      icon: Icons.account_tree_outlined,
      open: active != null,
      body: () => Padding(
        padding: const EdgeInsetsDirectional.only(start: 12),
        child: Column(children: events.map(row).toList()),
      ),
    );
  }

  Widget details(_Activity e, ColorScheme colors) {
    final i = e.item;
    final output = e.type == 'reasoning' ? _reasoning(i) : _output(i);
    final changes = rows(i['changes']);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (e.type == 'imageView')
            ..._gallery(chat, i)
          else if (e.type == 'commandExecution') ...[
            _Panel(
              title: '终端',
              source:
                  '\$ ${_command(i)}\n${output.isEmpty && !e.active ? '没有输出' : output}',
            ),
            if (!e.active)
              Text(
                e.stopped
                    ? '已停止'
                    : e.failed
                    ? e.exit == null
                          ? '失败'
                          : '退出码 ${e.exit}'
                    : '成功',
                style: TextStyle(
                  fontSize: 12,
                  color: e.failed ? colors.error : colors.onSurfaceVariant,
                ),
              ),
          ] else if (e.type == 'fileChange' && changes.isNotEmpty) ...[
            for (final change in changes) _Diff(change, chat.onFile),
          ] else if (e.type == 'plan' || e.type == 'reasoning')
            markdown(output, i)
          else ...[
            if (i['arguments'] != null)
              _Panel(title: '参数', source: _string(i['arguments'])),
            if (output.isNotEmpty)
              _Panel(title: '输出', source: output)
            else if (i['error'] == null)
              Text(e.active ? '等待输出…' : '没有输出'),
          ],
          if (i['error'] != null)
            Text(_error(i['error']), style: TextStyle(color: colors.error)),
        ],
      ),
    );
  }
}

class _Diff extends StatelessWidget {
  const _Diff(this.change, this.onFile);
  final Obj change;
  final ValueChanged<String>? onFile;
  @override
  Widget build(BuildContext context) {
    final path = change['path'] ?? change['filePath'];
    final kind = change['kind'];
    final type = (kind is Map ? kind['type'] : kind) ?? 'update';
    final diff =
        change['diff'] ?? change['unified_diff'] ?? change['unifiedDiff'] ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (path is String)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: onFile == null ? null : () => onFile!(path),
              child: Text(path),
            ),
          ),
        _Panel(title: '$type', source: '$diff', language: 'diff'),
      ],
    );
  }
}

class _Panel extends StatefulWidget {
  const _Panel({
    required this.source,
    required this.title,
    this.language = '',
    this.code = false,
  });
  final String source, title, language;
  final bool code;
  @override
  State<_Panel> createState() => _PanelState();
}

class _PanelState extends State<_Panel> {
  TextSpan? formatted;
  bool expanded = false;
  bool get preview => !expanded && widget.source.length > 32768;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    formatted = null;
  }

  @override
  void didUpdateWidget(_Panel old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source || old.language != widget.language) {
      formatted = null;
      expanded = false;
    }
  }

  TextSpan format(ColorScheme colors) {
    final source = widget.source;
    final value = preview
        ? '${source.substring(0, 16384)}\n…\n${source.substring(source.length - 4096)}'
        : source;
    if (widget.language == 'diff' && value.length < 200000) {
      return TextSpan(
        children: [
          for (final (index, line) in value.split('\n').indexed)
            TextSpan(
              text: '${index == 0 ? '' : '\n'}$line',
              style: TextStyle(
                color: line.startsWith('+')
                    ? Colors.green
                    : line.startsWith('-')
                    ? colors.error
                    : line.startsWith('@@')
                    ? colors.primary
                    : null,
              ),
            ),
        ],
      );
    }
    // Never run auto-detection on untrusted or unbounded terminal output.
    if (widget.language.isNotEmpty && value.length <= 24000) {
      TextSpan token(hl.Node node) => TextSpan(
        text: node.value,
        style: TextStyle(
          color: switch (node.className) {
            'keyword' || 'built_in' || 'type' || 'literal' => colors.primary,
            'comment' => colors.onSurfaceVariant,
            'number' || 'attr' || 'title' => colors.tertiary,
            'string' || 'regexp' =>
              colors.brightness == Brightness.dark
                  ? Colors.greenAccent
                  : Colors.green.shade800,
            _ => null,
          },
        ),
        children: node.children?.map(token).toList(),
      );
      try {
        final nodes = hl.highlight
            .parse(value, language: widget.language.toLowerCase())
            .nodes;
        if (nodes != null) return TextSpan(children: nodes.map(token).toList());
      } catch (_) {
        /* Incomplete streamed code remains readable. */
      }
    }
    return TextSpan(text: value);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ),
              IconButton(
                tooltip: widget.code ? '复制代码' : '复制输出',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.copy_outlined, size: 16),
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: widget.source)),
              ),
            ],
          ),
          if (preview)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() {
                  expanded = true;
                  formatted = null;
                }),
                child: const Text('显示全部'),
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Text.rich(
              formatted ??= format(colors),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
