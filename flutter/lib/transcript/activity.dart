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

// Classify the action independently of its result: a failed search stays in
// the same run, but its terminal output is available for diagnosis.
(String, String?, IconData)? _exploration(Obj item) {
  final command = _command(item);
  if (command.length > 1024 || command.contains(RegExp(r'[;<>|&`$()\n]'))) {
    return null;
  }
  final actions = rows(item['commandActions']);
  if (actions.length == 1) {
    final action = actions.first;
    final path = action['path'];
    switch (action['type']) {
      case 'read':
        return ('read', action['name'] ?? path, Icons.description_outlined);
      case 'search':
        return ('search', action['query'] ?? path, Icons.search);
      case 'listFiles':
        return ('list', path, Icons.list);
    }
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
    'cat' ||
    'head' ||
    'tail' ||
    'bat' ||
    'less' => ('read', args.lastOrNull, Icons.description_outlined),
    'rg' ||
    'grep' ||
    'ag' ||
    'ack' => ('search', args.firstOrNull, Icons.search),
    'ls' || 'fd' || 'find' => ('list', args.firstOrNull, Icons.list),
    _ => null,
  };
}

class _Activity {
  _Activity(this.item, this.index);
  final Obj item;
  final int index;
  String get type => item['type'];
  dynamic get id => item['id'] ?? item['callId'] ?? item['requestId'] ?? index;
  bool get single => type == 'imageView';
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
  late final exploration = type == 'commandExecution'
      ? _exploration(item)
      : null;
  dynamic get query {
    final action = item['action'];
    return item['query'] ??
        (action is Map
            ? action['query'] ?? action['queries'] ?? action['url']
            : null);
  }

  bool get metadataOnly => exploration != null && !failed && !stopped;
  String get kind => exploration?.$1 ?? (type == 'webSearch' ? 'search' : type);
  Object get family => switch (kind) {
    'read' || 'search' || 'list' => 'exploration',
    'mcpToolCall' || 'dynamicToolCall' => (type, item['server'], item['tool']),
    'reasoning' || 'plan' => (type, id),
    _ => type,
  };

  String label(bool en) {
    if (metadataOnly) {
      final verb = switch (kind) {
        'read' =>
          en ? (active ? 'Reading' : 'Read') : (active ? '正在读取' : '已读取'),
        'search' =>
          en ? (active ? 'Searching' : 'Searched') : (active ? '正在搜索' : '已搜索'),
        _ => en ? (active ? 'Listing' : 'Listed') : (active ? '正在列出' : '已列出'),
      };
      return '$verb  ${exploration!.$2 ?? (en ? 'files' : '文件')}';
    }
    final name = switch (type) {
      'commandExecution' => en ? 'Terminal' : '终端',
      'fileChange' => en ? 'File changes' : '文件修改',
      'reasoning' => en ? 'Thinking' : '思考',
      'plan' => en ? 'Plan' : '计划',
      'webSearch' => en ? 'Search' : '搜索',
      'imageView' => en ? 'View image' : '查看图片',
      _ => en ? 'Tool' : '工具',
    };
    final detail = switch (type) {
      'commandExecution' => _command(item),
      'fileChange' => rows(
        item['changes'],
      ).map((c) => c['path'] ?? c['filePath']).whereType<String>().join(', '),
      'webSearch' => query is List ? (query as List).firstOrNull : query,
      'mcpToolCall' ||
      'dynamicToolCall' => [?item['server'], ?item['tool']].join(' · '),
      _ => null,
    };
    return [
      name,
      if (stopped)
        en ? 'Stopped' : '已停止'
      else if (failed)
        en ? 'Failed' : '失败'
      else if (active)
        en ? 'Running' : '进行中',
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
  bool get en => chat.english;
  // Individual choices follow the item across batches in the same turn.
  Object? get scope => switch (key) {
    PageStorageKey(value: (final turn, _)) => turn,
    _ => key,
  };

  Iterable<List<_Activity>> runs() sync* {
    if (chat.detail == 'compact') {
      yield events;
      return;
    }
    var start = 0;
    for (var i = 1; i < events.length; i++) {
      if (chat.detail == 'detailed' ||
          events[i].family != events[start].family) {
        yield events.sublist(start, i);
        start = i;
      }
    }
    yield events.sublist(start);
  }

  String summary(List<_Activity> run, int failed, bool active) {
    final counts = <String, int>{};
    for (final e in run) {
      counts[e.kind] = (counts[e.kind] ?? 0) + 1;
    }
    String count(String kind, int n) {
      final (zh, singular, plural) = switch (kind) {
        'read' => ('次读取', 'read', 'reads'),
        'search' => ('次搜索', 'search', 'searches'),
        'list' => ('次列出', 'listing', 'listings'),
        'commandExecution' => ('条命令', 'command', 'commands'),
        'fileChange' => ('次文件修改', 'file change', 'file changes'),
        'reasoning' => ('次思考', 'thought', 'thoughts'),
        'plan' => ('项计划', 'plan', 'plans'),
        'all' => ('项活动', 'activity', 'activities'),
        _ => ('次调用', 'call', 'calls'),
      };
      return '$n ${en ? (n == 1 ? singular : plural) : zh}';
    }

    return [
      if (chat.detail == 'compact') count('all', run.length),
      if (failed > 0) en ? '$failed failed' : '$failed 失败',
      if (active) en ? 'Running' : '进行中',
      for (final entry in counts.entries) count(entry.key, entry.value),
      if (chat.detail != 'compact' && run.first.item['tool'] is String)
        _brief(run.first.item['tool']),
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Key itemKey(_Activity e) => ValueKey(('activity', scope, e.id));
    Widget row(_Activity e) => _Fold(
      key: itemKey(e),
      icon: e.failed
          ? Icons.error_outline
          : e.exploration?.$3 ?? _icons[e.type]!,
      label: e.label(en),
      color: e.failed
          ? colors.error
          : e.active
          ? colors.primary
          : null,
      singleLine: true,
      body: () => details(e, colors),
    );
    Widget group(List<_Activity> run) {
      if (run.first.single || chat.detail != 'compact' && run.length == 1) {
        return row(run.first);
      }
      final groupKey = chat.detail == 'compact'
          ? ValueKey(('compact', key))
          : ValueKey(('group', scope, run.first.id));
      final storage = PageStorage.maybeOf(context);
      // On promotion, inherit an explicitly opened first item once. From
      // then on the group and each of its children have independent choices.
      if (storage != null &&
          storage.readState(context, identifier: groupKey) == null &&
          storage.readState(context, identifier: itemKey(run.first)) == true) {
        storage.writeState(context, true, identifier: groupKey);
      }
      final failed = run.where((e) => e.failed).length;
      final active = run.any((e) => e.active);
      return _Fold(
        key: groupKey,
        label: summary(run, failed, active),
        icon: failed > 0 ? Icons.error_outline : Icons.account_tree_outlined,
        color: failed > 0
            ? colors.error
            : active
            ? colors.primary
            : null,
        singleLine: true,
        body: () => Padding(
          padding: const EdgeInsetsDirectional.only(start: 12),
          child: Column(children: run.map(row).toList()),
        ),
      );
    }

    return Column(
      children: [
        for (final run in runs())
          KeyedSubtree(key: ValueKey(run.first.id), child: group(run)),
      ],
    );
  }

  Widget details(_Activity e, ColorScheme colors) {
    final i = e.item;
    Key panelKey(String field) => ValueKey(('panel', scope, e.id, field));
    String terminal() {
      final command = _command(i);
      if (e.metadataOnly) {
        final actions = rows(i['commandActions']);
        return [
          if (command.isNotEmpty) '\$ $command',
          for (final action in actions)
            for (final field in ['path', 'query', 'name'])
              if (action[field] is String && !command.contains(action[field]))
                action[field],
        ].join('\n');
      }
      final output = _output(i);
      final empty = en ? 'No output' : '没有输出';
      return '\$ $command\n${output.isEmpty && !e.active ? empty : output}';
    }

    late final output = e.type == 'reasoning' ? _reasoning(i) : _output(i);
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
              key: panelKey('command'),
              english: en,
              title: en ? 'Terminal' : '终端',
              source: terminal(),
            ),
            if (!e.active)
              Text(
                e.stopped
                    ? (en ? 'Stopped' : '已停止')
                    : e.failed
                    ? e.exit == null
                          ? (en ? 'Failed' : '失败')
                          : (en ? 'Exit code ${e.exit}' : '退出码 ${e.exit}')
                    : (en ? 'Succeeded' : '成功'),
                style: TextStyle(
                  fontSize: 12,
                  color: e.failed ? colors.error : colors.onSurfaceVariant,
                ),
              ),
          ] else if (e.type == 'fileChange' && changes.isNotEmpty) ...[
            for (final change in changes) _Diff(change, chat.onFile, en),
          ] else if (e.type == 'plan' || e.type == 'reasoning')
            markdown(output, i)
          else ...[
            if (e.type == 'webSearch' && e.query != null)
              _Panel(
                key: panelKey('query'),
                english: en,
                title: en ? 'Query' : '搜索',
                source: _string(e.query),
              ),
            if (i['arguments'] != null)
              _Panel(
                key: panelKey('arguments'),
                english: en,
                title: en ? 'Arguments' : '参数',
                source: _string(i['arguments']),
              ),
            if (output.isNotEmpty)
              _Panel(
                key: panelKey('output'),
                english: en,
                title: en ? 'Output' : '输出',
                source: output,
              )
            else if (i['error'] == null && e.type != 'webSearch')
              Text(
                e.active
                    ? (en ? 'Waiting for output…' : '等待输出…')
                    : (en ? 'No output' : '没有输出'),
              ),
          ],
          if (i['error'] != null)
            Text(_error(i['error']), style: TextStyle(color: colors.error)),
        ],
      ),
    );
  }
}

class _Diff extends StatelessWidget {
  const _Diff(this.change, this.onFile, this.english);
  final bool english;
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
        _Panel(
          title: '$type',
          source: '$diff',
          language: 'diff',
          english: english,
        ),
      ],
    );
  }
}

class _Panel extends StatefulWidget {
  const _Panel({
    super.key,
    required this.source,
    required this.title,
    this.language = '',
    this.code = false,
    this.english = false,
  });
  final String source, title, language;
  final bool code, english;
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
    if (widget.key != null) {
      expanded =
          PageStorage.maybeOf(
            context,
          )?.readState(context, identifier: widget.key) ==
          true;
    }
  }

  @override
  void didUpdateWidget(_Panel old) {
    super.didUpdateWidget(old);
    if (old.source != widget.source || old.language != widget.language) {
      formatted = null;
      if (widget.key == null) expanded = false;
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
                tooltip: widget.english
                    ? (widget.code ? 'Copy code' : 'Copy output')
                    : (widget.code ? '复制代码' : '复制输出'),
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
                  if (widget.key != null) {
                    PageStorage.maybeOf(
                      context,
                    )?.writeState(context, true, identifier: widget.key);
                  }
                }),
                child: Text(widget.english ? 'Show all' : '显示全部'),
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
