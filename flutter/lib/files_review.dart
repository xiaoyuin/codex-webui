import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'bridge.dart';
import 'files_review/diff.dart';
import 'session.dart';

export 'files_review/tree.dart' show FilesPane, SaveWorkspaceFile;

const _code = TextStyle(fontFamily: 'monospace', fontSize: 13, height: 1.55);

class ReviewPane extends StatelessWidget {
  const ReviewPane({super.key, required this.session});
  final Session session;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (_, _) =>
        _Review(key: ValueKey((session, session.id)), session: session),
  );
}

class _Review extends StatefulWidget {
  const _Review({super.key, required this.session});
  final Session session;
  @override
  State<_Review> createState() => _ReviewState();
}

// A sheet can close while the server is applying a patch. Keep the lock and
// acknowledged action scoped to this connection, not to the route lifetime.
class _LiveDiffs {
  _LiveDiffs(this.thread);
  final String? thread;
  final live = <String, TurnDiff>{};
  final nativeTurns = <String>{};
  final snapshotAtEvent = <String, String>{};
}

class _PatchState {
  _LiveDiffs stream = _LiveDiffs(null);
  bool posting = false;
  final undone = <(String, String), String>{};
}

final _patches = Expando<_PatchState>();

class _ReviewState extends State<_Review> {
  late final _PatchState patches = _patches[s] ??= _PatchState();
  bool confirming = false;

  bool _canPatch(String id, TurnDiff diff) {
    final thread = s.current;
    final target = s.turns.where((v) => v['id'] == id).firstOrNull;
    return s.api is WebApi &&
        thread != null &&
        thread['parentThreadId'] == null &&
        thread['projectless'] != true &&
        thread['cwd'] is String &&
        thread['cwd'].trim().isNotEmpty &&
        !s.archived &&
        !s.offline &&
        !busy &&
        !patches.posting &&
        !s.loading &&
        !s.sending &&
        !s.compacting &&
        s.turn == null &&
        !s.running.contains(s.id) &&
        s.pending.isEmpty &&
        target != null &&
        status(target) == 'completed' &&
        // The server only registers live or fileChange-derived patches.
        (live.containsKey(id) || !diff.previewOnly) &&
        !rows(target['items']).any(
          (i) =>
              i['type'] == 'fileChange' &&
              status(i) != null &&
              status(i) != 'completed',
        ) &&
        diff.added + diff.deleted > 0 &&
        diff.files.every((file) {
          final parts = file.path.split(RegExp(r'[/\\]'));
          final first = parts.first;
          return first.isNotEmpty &&
              !parts.contains('..') &&
              !first.startsWith('.git') &&
              first != '.env' &&
              !first.startsWith('.env.') &&
              first != 'node_modules';
        });
  }

  Widget _action(String id, TurnDiff diff) {
    final redo = patches.undone[(s.id!, id)] == diff.revision;
    return IconButton(
      tooltip: redo ? '重新应用更改' : '撤销更改',
      icon: Icon(redo ? Icons.redo : Icons.undo),
      onPressed: !confirming && _canPatch(id, diff)
          ? () => _confirm(id, diff, redo)
          : null,
    );
  }

  Future<void> _confirm(String id, TurnDiff diff, bool redo) async {
    if (confirming || !_canPatch(id, diff)) return;
    final session = s, thread = s.id!, cwd = s.current!['cwd'];
    final label = redo ? '重新应用' : '撤销';
    final action = redo ? 'reapply' : 'undo';
    final key = (thread, id);
    setState(() => confirming = true);
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label此轮的全部更改？'),
        scrollable: true,
        content: Text(
          '将直接修改工作区 $cwd 中的文件。\n对话：$thread\n轮次：$id\n\n${diff.files.map((file) => file.path).join('\n')}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('确认$label'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => confirming = false);
    if (yes != true) return;
    final reviews = _reviews(fresh: true);
    if (thread != s.id ||
        cwd != s.current?['cwd'] ||
        (chosen ?? reviews.keys.lastOrNull) != id ||
        reviews[id]?.revision != diff.revision ||
        !_canPatch(id, diff) ||
        redo != (patches.undone[key] == diff.revision)) {
      setState(() => message = '对话或变更已更新，未执行操作');
      return;
    }
    final state = patches;
    state.posting = true;
    message = null;
    session.emit();
    try {
      final result = await (session.api as WebApi).postJson(
        '/api/review/patch',
        {'threadId': thread, 'turnId': id, 'action': action},
      );
      if (result['ok'] != true || result['action'] != action) {
        throw FormatException(result['error']?.toString() ?? '操作结果未确认，请核对工作区');
      }
      if (redo) {
        state.undone.remove(key);
      } else {
        state.undone[key] = diff.revision;
        if (state.undone.length > 100) {
          state.undone.remove(state.undone.keys.first);
        }
      }
      if (mounted) message = '已$label更改';
    } catch (e) {
      if (mounted) message = displayError(e);
    } finally {
      state.posting = false;
      session.emit();
    }
  }

  Session get s => widget.session;
  String? chosen;
  bool split = false, wrap = false, expanded = true;
  static const _options = 'codex.ui.review';
  bool optionsEdited = false;
  Future<void> _preferences([VoidCallback? edit]) async {
    if (edit != null) {
      optionsEdited = true;
      setState(edit);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      if (edit != null) {
        await prefs.setStringList(_options, [
          if (split) 'split',
          if (wrap) 'wrap',
          if (!expanded) 'collapsed',
        ]);
      } else if (mounted && !optionsEdited) {
        final options = prefs.getStringList(_options) ?? const [];
        setState(() {
          split = options.contains('split');
          wrap = options.contains('wrap');
          expanded = !options.contains('collapsed');
        });
      }
    } catch (_) {
      // The panel remains usable if the platform settings store is unavailable.
    }
  }

  final toggled = <(String, int)>{};

  late final StreamSubscription<Obj> _events;
  late final _LiveDiffs stream;
  Map<String, TurnDiff> get live => stream.live;
  Set<String> get nativeTurns => stream.nativeTurns;
  Map<String, String> get snapshotAtEvent => stream.snapshotAtEvent;
  final parsed = Expando<TurnDiff>();
  String? message;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    if (patches.stream.thread != s.id) patches.stream = _LiveDiffs(s.id);
    stream = patches.stream;
    unawaited(_preferences());
    _events = s.api.events.listen((event) {
      final payload = event['payload'];
      if (event['type'] != 'codex/notification' || payload is! Obj) return;
      final p = payload['params'];
      if (p is! Obj ||
          s.offline ||
          s.id == null ||
          s.id != stream.thread ||
          p['threadId'] != s.id) {
        return;
      }
      final id = p['turnId'];
      if (id is! String || id.isEmpty) return;
      final diff = switch (payload['method']) {
        'turn/diff/updated' when p['diff'] is String => TurnDiff.native(
          p['diff'],
        ),
        'item/fileChange/patchUpdated' when !nativeTurns.contains(id) =>
          TurnDiff.fromChanges(rows(p['changes'])),
        _ => null,
      };
      if (diff != null && diff.files.isNotEmpty) {
        if (payload['method'] == 'turn/diff/updated') nativeTurns.add(id);
        final turn = s.turns.where((turn) => turn['id'] == id).firstOrNull;
        snapshotAtEvent[id] = _history(turn ?? {}).revision;
        setState(() {
          live[id] = diff;
          if (live.length > 100) _clearStream(live.keys.first);
        });
      }
    });
  }

  @override
  void dispose() {
    _events.cancel();
    super.dispose();
  }

  Future<void> _load({bool earlier = false}) async {
    if (busy || s.offline || s.loading) return;
    setState(() {
      busy = true;
      message = null;
    });
    try {
      if (earlier) {
        await s.earlier();
      } else {
        final before = Map.of(live);
        await s.refresh();
        if (!mounted) return;
        // thread/turns/list replaces server-side patch records for turns
        // with file changes. Do not discard newer events received in flight.
        for (final turn in s.turns) {
          final id = turn['id'];
          if (before.containsKey(id) &&
              before[id] == live[id] &&
              _history(turn).hunksAvailable) {
            _clearStream(id);
          }
        }
      }
    } catch (e) {
      if (mounted) message = displayError(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _clearStream(String id) {
    live.remove(id);
    nativeTurns.remove(id);
    snapshotAtEvent.remove(id);
  }

  // Session replaces turn maps on update. Avoid re-parsing every older patch
  // on each message delta. Confirmation always re-reads the current data.
  TurnDiff _history(Obj turn, {bool fresh = false}) {
    if (!fresh && parsed[turn] != null) return parsed[turn]!;
    final history = TurnDiff.fromChanges([
      for (final item in rows(turn['items']))
        if (item['type'] == 'fileChange') ...rows(item['changes']),
    ]);
    final raw = turn['diff'];
    if (!history.hunksAvailable && raw is String) {
      final native = TurnDiff.native(raw, previewOnly: true);
      if (native.hunksAvailable) return parsed[turn] = native;
    }
    return parsed[turn] = history;
  }

  Map<String, TurnDiff> _reviews({bool fresh = false}) {
    final result = <String, TurnDiff>{};
    for (final turn in s.turns) {
      final id = turn['id'];
      if (id is! String || id.isEmpty) continue;
      final history = _history(turn, fresh: fresh);
      if (live.containsKey(id) &&
          history.hunksAvailable &&
          snapshotAtEvent[id] != history.revision) {
        _clearStream(id);
      }
      final diff = live[id] ?? history;
      if (diff.files.isNotEmpty) result[id] = diff;
    }
    result.addAll(live);
    if (result.isEmpty) return result;
    final actionable = {
      for (final e in result.entries)
        if (e.value.hunksAvailable) e.key: e.value,
    };
    if (actionable.isNotEmpty) return actionable;
    // No turn has a unified diff. Mirror WebUI's read-only changes map.
    final files = {
      for (final diff in result.values)
        for (final file in diff.files) file.path: file,
    };
    final summary = TurnDiff.fromChanges([])..files.addAll(files.values);
    return {result.keys.last: summary};
  }

  @override
  Widget build(BuildContext context) {
    if (s.id == null) return const Center(child: Text('请先选择对话'));
    final canLoad = !s.offline && !busy && !s.loading && !patches.posting;
    final reviews = _reviews();
    final id = reviews.containsKey(chosen) ? chosen : reviews.keys.lastOrNull;
    final diff = reviews[id];
    final hasDiff = diff?.hunksAvailable ?? false;
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                  diff == null ? '暂无变更' : '${diff.files.length} 个文件已更改',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ),
            if (diff != null) _stats(diff.added, diff.deleted),
            if (reviews.length > 1)
              PopupMenuButton<String>(
                tooltip: '选择轮次',
                icon: const Icon(Icons.history),
                initialValue: id,
                onSelected: (v) => setState(() => chosen = v),
                itemBuilder: (_) => [
                  for (final key in reviews.keys.toList().reversed)
                    PopupMenuItem(
                      value: key,
                      child: Text(
                        '轮次 $key',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            if (s.older != null)
              IconButton(
                tooltip: '加载更早的轮次',
                icon: const Icon(Icons.more_time),
                onPressed: canLoad ? () => _load(earlier: true) : null,
              ),
            IconButton(
              tooltip: '刷新变更',
              icon: const Icon(Icons.refresh),
              onPressed: canLoad ? _load : null,
            ),
          ],
        ),
        if (busy || s.loading || patches.posting)
          const LinearProgressIndicator(),
        if (s.offline) const Text('已离线，仅显示缓存的变更'),
        if (message != null)
          Text(message!, maxLines: 3, overflow: TextOverflow.ellipsis),
        if (diff != null && id != null) ...[
          Wrap(
            children: [
              _action(id, diff),
              IconButton(
                tooltip: wrap ? '关闭自动换行' : '启用自动换行',
                isSelected: wrap,
                icon: const Icon(Icons.wrap_text),
                onPressed: !hasDiff
                    ? null
                    : () => _preferences(() => wrap = !wrap),
              ),
              IconButton(
                tooltip: expanded ? '收起全部' : '展开全部',
                icon: Icon(expanded ? Icons.unfold_less : Icons.unfold_more),
                onPressed: !hasDiff
                    ? null
                    : () => _preferences(() {
                        expanded = !expanded;
                        toggled.clear();
                      }),
              ),
              IconButton(
                tooltip: split ? '统一视图' : '并排对比',
                icon: Icon(
                  split
                      ? Icons.view_agenda_outlined
                      : Icons.vertical_split_outlined,
                ),
                onPressed: !hasDiff
                    ? null
                    : () => _preferences(() => split = !split),
              ),
            ],
          ),
          const Divider(height: 1),
          Expanded(child: _body(id, diff)),
        ] else
          const Expanded(child: Center(child: Text('Codex 的文件变更将显示在这里'))),
      ],
    );
  }

  Widget _stats(int plus, int minus) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text('+$plus', style: _code.copyWith(color: Colors.green)),
      const SizedBox(width: 8),
      Text('−$minus', style: _code.copyWith(color: Colors.redAccent)),
      const SizedBox(width: 12),
    ],
  );

  Widget _body(String id, TurnDiff diff) {
    final entries = <Object>[];
    for (final (i, file) in diff.files.indexed) {
      final open = expanded != toggled.contains((id, i));
      entries.add(
        InkWell(
          onTap: () => setState(() {
            if (!toggled.remove((id, i))) toggled.add((id, i));
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: Row(
              children: [
                Icon(open ? Icons.expand_more : Icons.chevron_right, size: 20),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    file.path,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
                _stats(file.added, file.deleted),
              ],
            ),
          ),
        ),
      );
      if (!open) continue;
      if (file.hunks.isEmpty) {
        final kind = switch (file.kind) {
          'add' => '新增',
          'delete' => '删除',
          _ => '修改',
        };
        entries.add(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 6),
            child: Text('$kind · 无可用差异'),
          ),
        );
      }
      for (final hunk in file.hunks) {
        entries.add(
          Container(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            padding: const EdgeInsets.all(6),
            child: Text(hunk.header, style: _code),
          ),
        );
        if (split) {
          entries.addAll(hunk.split);
        } else {
          entries.addAll(hunk.lines);
        }
      }
    }
    return SelectionArea(
      child: ListView.builder(
        key: ValueKey(id),
        primary: false,
        itemCount: entries.length,
        itemBuilder: (_, i) {
          final row = entries[i];
          if (row is Widget) return row;
          if (row is String) return _line(row);
          final (left, right) = row as (String?, String?);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _line(left)),
              Expanded(child: _line(right)),
            ],
          );
        },
      ),
    );
  }

  Widget _line(String? line) {
    if (line == null) return const SizedBox.shrink();
    final color = line.startsWith('+')
        ? Colors.green
        : line.startsWith('-')
        ? Colors.red
        : Colors.transparent;
    final text = Text(line, style: _code);
    return Container(
      color: color.withValues(alpha: color == Colors.transparent ? 0 : .13),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: wrap
          ? text
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: text,
            ),
    );
  }
}
