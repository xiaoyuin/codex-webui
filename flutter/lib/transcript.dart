import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart' show Math, MathStyle;
import 'package:highlight/highlight.dart' as hl;
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';
import 'bridge.dart';
import 'session.dart';
import 'upload_reference.dart';
import 'video_preview.dart';
import 'diagram.dart';

part 'transcript/agents.dart';
part 'transcript/links.dart';
part 'transcript/images.dart';
part 'transcript/markdown.dart';
part 'transcript/activity.dart';
part 'transcript/reading_anchor.dart';

String _error(dynamic e) =>
    '${e is Map ? e['message'] ?? '未知错误' : e ?? '未知错误'}';
String _messageText(Obj item) {
  final content = item['text'] ?? item['content'];
  final raw = content is String
      ? content
      : content is List
      ? content
            .map((p) => p is Map ? p['text'] ?? p['content'] ?? p['value'] : p)
            .whereType<String>()
            .join()
      : '';
  if (!raw.contains('<')) return raw;
  return raw.replaceAll(
    RegExp(
      r'\n*<oai-mem-citation>[\s\S]*?(?:</oai-mem-citation>|$)\s*',
      caseSensitive: false,
    ),
    '',
  );
}

// Merge repeated snapshots at their first stream position. Keep worker events
// separate: later wait calls often omit the original spawn prompt.
List<Obj> _turnItems(Obj turn) {
  final items = <Obj>[];
  final byId = <Object, int>{};
  final replies = <(bool, String), bool>{};
  for (final i in rows(turn['items'])) {
    final id = i['id'] ?? i['callId'] ?? i['requestId'];
    if (id == null || _agentEvent(i)) {
      items.add(i);
      continue;
    }
    final pos = byId[id];
    if (pos != null) {
      final old = items[pos];
      items[pos] = {
        ...old,
        ...i,
        if (i['type'] == 'reasoning')
          for (final field in ['summary', 'content'])
            if (_string(i[field]).trim().isEmpty) field: old[field],
      };
      continue;
    }
    if (i['type'] == 'agentMessage' && id is String) {
      final app = id.startsWith('item-') || id.startsWith('item_');
      if (app || id.startsWith('msg_') || id.startsWith('host-message-')) {
        final text = _messageText(i);
        if (text.isNotEmpty) {
          final key = (i['phase'] == 'commentary', text);
          if (replies[key] == !app) continue;
          replies[key] = app;
        }
      }
    }
    byId[id] = items.length;
    items.add(i);
  }
  return items;
}

class Transcript extends StatelessWidget {
  const Transcript({
    super.key,
    required this.api,
    required this.thread,
    required this.turns,
    this.scroll,
    this.earlier,
    this.onAgent,
    this.onFile,
    this.agents = const [],
    this.detail = 'standard',
    this.english = false,
    this.onQuote,
  });
  final void Function(String id)? onAgent;
  final void Function(String path)? onFile;
  final List<Obj> agents;
  final String detail;
  final bool english;
  final void Function(String text)? onQuote;
  final Channel api;
  final Obj thread;
  final List<Obj> turns;
  final ScrollController? scroll;
  final VoidCallback? earlier;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget text(String value, Obj item) {
      if (!value.contains(
        RegExp(r'[`*_\[\n#>~$\\:<]|^\s*(?:[-+]|\d+[.)])\s|www\.'),
      )) {
        return Text(value);
      }
      return _Markdown(
        value,
        (path, alt) => _picture(this, item, path, alt),
        onFile,
        this,
      );
    }

    Widget item(Obj i, bool generating) {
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
                ..._gallery(this, i),
                for (final c in rows(i['content']))
                  if (c['type'] == 'text' && c['text'] is String)
                    ..._userText(c['text']),
              ],
            ),
          ),
        );
      }
      if (type == 'agentMessage') {
        final value = _messageText(i);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (value.isNotEmpty) text(value, i),
              ..._gallery(this, i, exclude: value),
              if (!generating && value.isNotEmpty && i['phase'] != 'commentary')
                Row(
                  children: [
                    IconButton(
                      tooltip: english ? 'Copy message' : '复制消息',
                      icon: const Icon(Icons.copy_outlined, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: () =>
                          Clipboard.setData(ClipboardData(text: value)),
                    ),
                    if (onQuote != null)
                      IconButton(
                        tooltip: english ? 'Quote' : '引用',
                        icon: const Icon(Icons.format_quote, size: 18),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => onQuote!(value),
                      ),
                  ],
                ),
            ],
          ),
        );
      }
      if (type == 'imageGeneration') {
        final images = _gallery(this, i);
        return images.isEmpty
            ? Text(status(i) == 'failed' ? '图片生成失败' : '正在生成图片…')
            : Wrap(spacing: 8, runSpacing: 8, children: images);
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
      return const SizedBox.shrink();
    }

    List<Widget> timeline(Obj t, int index) {
      final key = (thread['id'], t['id'] ?? index);
      final items = _turnItems(t);
      final generating = status(t) == 'inProgress' || status(t) == 'running';
      final workers = _workers(items, thread['id']);
      final stream = <Widget>[], answers = <Widget>[];
      var batch = <_Activity>[], hasActivity = false, shownAgents = false;
      void flush() {
        if (batch.isEmpty) return;
        // A compact run starts after a message, worker group or image (or
        // at turn start). Its first visible thought can disappear mid-turn.
        final anchor = detail == 'compact' && !batch.first.single
            ? stream.lastOrNull?.key
            : batch.first.id;
        stream.add(
          _Activities(
            key: PageStorageKey((key, anchor)),
            events: batch,
            chat: this,
            markdown: text,
          ),
        );
        hasActivity = true;
        batch = <_Activity>[];
      }

      for (final (n, i) in items.indexed) {
        if (_agentEvent(i)) {
          if (!shownAgents && workers.isNotEmpty) {
            flush();
            stream.add(
              _AgentGroup(
                key: PageStorageKey((key, 'workers')),
                workers: workers,
                chat: this,
              ),
            );
            shownAgents = true;
          }
        } else if (_icons.containsKey(i['type'])) {
          final e = _Activity(i, n);
          if (e.type == 'reasoning' && !e.active && _reasoning(i).isEmpty) {
            continue;
          }
          if (e.single) flush();
          batch.add(e);
          if (e.single) flush();
        } else {
          final row = KeyedSubtree(
            key: ValueKey(i['id'] ?? n),
            child: item(i, generating),
          );
          if (i['type'] == 'agentMessage' && i['phase'] != 'commentary') {
            answers.add(row);
          } else {
            flush();
            stream.add(row);
          }
        }
      }
      flush();
      if (!generating && hasActivity && answers.isNotEmpty) {
        stream.add(
          Row(
            children: [
              Text(
                english ? _worked(t).replaceFirst('已工作', 'Worked') : _worked(t),
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
              ),
              const SizedBox(width: 10),
              const Expanded(child: Divider()),
            ],
          ),
        );
      }
      return [...stream, ...answers];
    }

    Key turnKey(int i) => ValueKey<Object>(turns[i]['id'] ?? i);
    late final indices = <Key, int>{
      for (var i = 0; i < turns.length; i++) turnKey(i): turns.length - 1 - i,
    };
    return _Selection(
      key: ValueKey(thread['id']),
      onQuote: onQuote,
      child: _ReadingList(
        controller: scroll,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        itemCount: turns.length + (earlier == null ? 0 : 1),
        findChildIndexCallback: (key) => indices[key],
        itemBuilder: (_, index) {
          if (index == turns.length) {
            return TextButton(
              onPressed: earlier,
              child: Text(english ? 'Load earlier messages' : '加载更早的消息'),
            );
          }
          final i = turns.length - 1 - index;
          final t = turns[i];
          final reason = t['error'];
          return KeyedSubtree(
            key: turnKey(i),
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontSize: 15, height: 1.5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ...timeline(t, i),
                  if (status(t) == 'failed' ||
                      reason != null && status(t) != 'inProgress')
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        english
                            ? 'Turn failed: ${_error(reason)}'
                            : '本轮失败：${_error(reason)}',
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  if (status(t) == 'interrupted')
                    Text(
                      english ? 'Stopped' : '已停止',
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _Selection extends StatefulWidget {
  const _Selection({super.key, required this.onQuote, required this.child});
  final ValueChanged<String>? onQuote;
  final Widget child;
  @override
  State<_Selection> createState() => _SelectionState();
}

class _SelectionState extends State<_Selection> {
  String selected = '';
  @override
  Widget build(BuildContext context) => SelectionArea(
    onSelectionChanged: (content) => selected = content?.plainText ?? '',
    contextMenuBuilder: (context, region) =>
        AdaptiveTextSelectionToolbar.buttonItems(
          anchors: region.contextMenuAnchors,
          buttonItems: [
            if (widget.onQuote != null && selected.trim().isNotEmpty)
              ContextMenuButtonItem(
                label: '引用所选内容',
                onPressed: () {
                  final value = selected;
                  region.clearSelection();
                  widget.onQuote?.call(value);
                },
              ),
            ...region.contextMenuButtonItems,
          ],
        ),
    child: widget.child,
  );
}

// Build large outputs only on demand. PageStorage keeps user choices while
// ListView recycles offscreen turns. A status update must not toggle a choice.
class _Fold extends StatefulWidget {
  const _Fold({
    required super.key,
    required this.label,
    required this.icon,
    required this.body,
    this.singleLine = false,
    this.color,
  });
  final String label;
  final IconData icon;
  final Widget Function() body;
  final bool singleLine;
  final Color? color;
  @override
  State<_Fold> createState() => _FoldState();
}

class _FoldState extends State<_Fold> {
  bool? choice;
  Object get identifier => widget.key!;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    choice ??=
        PageStorage.maybeOf(context)?.readState(context, identifier: identifier)
            as bool?;
  }

  @override
  Widget build(BuildContext context) {
    final open = choice ?? false;
    final color =
        widget.color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: open,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () {
              setState(() => choice = !open);
              PageStorage.maybeOf(
                context,
              )?.writeState(context, choice, identifier: identifier);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Icon(widget.icon, color: color, size: 17),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.label,
                      maxLines: widget.singleLine ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: color),
                    ),
                  ),
                  Icon(
                    open ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: color,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (open) widget.body(),
      ],
    );
  }
}
