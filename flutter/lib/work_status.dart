import 'package:flutter/material.dart';
import 'bridge.dart';
import 'session.dart' show status;

/// Only report actions actually in progress on this turn. Never echo a shell
/// script, invocation arguments or tool output into the status line.
String? workLabel(List<Obj> turns, String? id, {required bool english}) {
  if (id == null) return null;
  final turn = turns.reversed.where((t) => t['id'] == id).firstOrNull;
  final items = turn?['items'];
  if (items is! List) return null;
  String t(String zh, String en) => english ? en : zh;
  for (final item in items.reversed.whereType<Obj>()) {
    if (!const {
      'running',
      'inProgress',
      'pendingInit',
    }.contains(status(item))) {
      continue;
    }
    switch (item['type']) {
      case 'commandExecution':
        final raw = item['command'];
        final command = raw is String && raw.length < 1024 ? raw.trim() : '';
        if (RegExp(
          r'^(?:flutter test|dart test|cargo test|npm test|pytest|go test|bun test)(?:\s|$)',
        ).hasMatch(command)) {
          return t('正在运行测试', 'Running tests');
        }
        final read = RegExp(
          r'^(?:cat|head|tail|less|bat)\s+(?:[\w./-]*/)?([\w.\-\u4e00-\u9fff]{1,70})$',
        ).firstMatch(command);
        if (read != null) return t('正在读取 ${read[1]}', 'Reading ${read[1]}');
        if (RegExp(r'^(rg|grep|find|fd)\s').hasMatch(command)) {
          return t('正在搜索项目', 'Searching the project');
        }
        return t('正在运行命令', 'Running a command');
      case 'fileChange':
        return t('正在修改文件', 'Editing files');
      case 'webSearch':
        return t('正在搜索网页', 'Searching the web');
      case 'imageGeneration':
        return t('正在生成图片', 'Generating an image');
      case 'reasoning':
        return t('正在思考', 'Thinking');
      case 'mcpToolCall':
      case 'dynamicToolCall':
        return t('正在调用工具', 'Using a tool');
      case 'agentMessage':
        return t('正在回复', 'Writing a reply');
    }
  }
  return null;
}

class WorkStatus extends StatefulWidget {
  const WorkStatus(this.text, {super.key, this.animate = true});
  final String text;
  final bool animate;
  @override
  State<WorkStatus> createState() => _WorkStatusState();
}

class _WorkStatusState extends State<WorkStatus>
    with SingleTickerProviderStateMixin {
  late final sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3000),
  );
  bool quiet = false;
  void _motion() {
    quiet =
        !widget.animate ||
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.accessibleNavigationOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    if (quiet) {
      sweep.stop();
    } else if (!sweep.isAnimating) {
      sweep.repeat();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motion();
  }

  @override
  void didUpdateWidget(WorkStatus old) {
    super.didUpdateWidget(old);
    if (old.animate != widget.animate) _motion();
  }

  @override
  void dispose() {
    sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final base = Color.lerp(colors.onSurface, colors.surface, .35)!;
    final text = Text(
      widget.text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 13,
        height: 1.48,
        fontWeight: FontWeight.w500,
        color: base,
      ),
    );
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: RepaintBoundary(
        child: quiet
            ? text
            : AnimatedBuilder(
                animation: sweep,
                child: text,
                builder: (_, child) => ShaderMask(
                  blendMode: BlendMode.srcIn,
                  shaderCallback: (bounds) {
                    final x = -1.9 + 3.8 * (sweep.value * 1.3).clamp(0.0, 1.0);
                    return LinearGradient(
                      begin: Alignment(x - .64, 0),
                      end: Alignment(x + .64, 0),
                      colors: [base, colors.onSurface, base],
                    ).createShader(bounds);
                  },
                  child: child,
                ),
              ),
      ),
    );
  }
}
