part of '../transcript.dart';

bool _agentEvent(Obj item) =>
    item['type'] == 'collabAgentToolCall' || item['type'] == 'subAgentActivity';

String _brief(dynamic text) {
  if (text is! String) return '';
  final value = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return value.length > 480 ? '${value.substring(0, 480)}…' : value;
}

class _Worker {
  _Worker(this.id, this.number);
  final String id;
  final int number;
  String path = '', prompt = '', result = '', state = 'unknown';

  void update(Obj item, Obj report) {
    if (_brief(item['agentPath']).isNotEmpty) path = _brief(item['agentPath']);
    if (_brief(item['prompt']).isNotEmpty) prompt = _brief(item['prompt']);
    final message = _brief(
      _messageText({'text': report['message'] ?? item['message']}),
    );
    if (message.isNotEmpty) result = message;
    // A successful wait says nothing about whether the worker finished.
    final reported = report['status'];
    if (reported is String && reported.isNotEmpty) {
      state = reported;
    } else if (item['type'] == 'subAgentActivity') {
      state = switch (item['kind']) {
        'started' || 'interacted' => 'running',
        'completed' => 'completed',
        'interrupted' => 'interrupted',
        'failed' => 'errored',
        _ => state,
      };
    } else {
      state = switch (item['tool']) {
        'spawnAgent' when item['status'] == 'failed' => 'errored',
        'spawnAgent' when state == 'unknown' => 'pendingInit',
        'closeAgent' when item['status'] == 'completed' => 'shutdown',
        'interruptAgent' when item['status'] == 'completed' => 'interrupted',
        'resumeAgent' ||
        'followupTask' when item['status'] != 'failed' => 'running',
        _ => state,
      };
    }
  }

  String name(Obj? meta) {
    for (final v in [
      meta?['agentNickname'],
      path,
      meta?['agentRole'],
      meta?['name'],
    ]) {
      final leaf = _brief(v).split('/').where((s) => s.isNotEmpty).lastOrNull;
      if (leaf != null &&
          leaf != id &&
          !RegExp(
            r'^(?:root|[\da-f-]{24,})$',
            caseSensitive: false,
          ).hasMatch(leaf)) {
        return leaf.replaceAll('_', ' ');
      }
    }
    return 'Agent $number';
  }
}

List<_Worker> _workers(List<Obj> items, String? parent) {
  final tasks = <String, _Worker>{};
  for (final i in items.where(_agentEvent)) {
    final reports = i['agentsStates'] is Map
        ? i['agentsStates'] as Map
        : const {};
    final ids = <String>{
      if (i['agentThreadId'] is String) i['agentThreadId'],
      if (i['receiverThreadIds'] is List)
        ...(i['receiverThreadIds'] as List).whereType<String>(),
      ...reports.keys.whereType<String>(),
    };
    for (final id in ids) {
      if (id.isEmpty || id == parent || id == i['senderThreadId']) continue;
      final task = tasks.putIfAbsent(id, () => _Worker(id, tasks.length + 1));
      task.update(i, reports[id] is Obj ? reports[id] : const {});
    }
  }
  return tasks.values.toList();
}

const _states = {
  'pendingInit': '启动中',
  'running': '运行中',
  'completed': '已完成',
  'failed': '失败',
  'errored': '失败',
  'interrupted': '已中断',
  'shutdown': '已关闭',
  'notFound': '不可用',
};

class _AgentGroup extends StatefulWidget {
  const _AgentGroup({super.key, required this.workers, required this.chat});
  final List<_Worker> workers;
  final Transcript chat;
  @override
  State<_AgentGroup> createState() => _AgentGroupState();
}

class _AgentGroupState extends State<_AgentGroup> {
  final details = <String, _Worker>{};
  final requested = <String>{};
  final queue = <String>[];
  int active = 0;

  // Never fetch arbitrary thread IDs from message content. Only enrich children
  // identified by host/agents; explicit events take precedence over snapshots.
  void load(Map<dynamic, Obj> names) {
    for (final w in widget.workers) {
      final child = names[w.id];
      if (child == null ||
          child['parentThreadId'] != widget.chat.thread['id']) {
        continue;
      }
      if (w.prompt.isNotEmpty && w.result.isNotEmpty) continue;
      if (requested.add(w.id)) queue.add(w.id);
    }
    while (queue.isNotEmpty && active < 2) {
      active++;
      fetch(queue.removeLast());
    }
  }

  Future<void> fetch(String id) async {
    try {
      final data = await widget.chat.api.call('thread/turns/list', {
        'threadId': id,
        'limit': 1,
        'sortDirection': 'desc',
        'itemsView': 'summary',
        'deferImages': true,
      });
      final t = rows(data['data']).firstOrNull;
      if (!mounted || t == null) return;
      final items = rows(t['items']);
      final user = items.where((i) => i['type'] == 'userMessage').firstOrNull;
      final reply = items
          .where(
            (i) => i['type'] == 'agentMessage' && i['phase'] != 'commentary',
          )
          .lastOrNull;
      final detail = _Worker(id, 0)
        ..prompt = _brief(
          rows(
            user?['content'],
          ).map((p) => p['text']).whereType<String>().join(' '),
        )
        ..result = _brief(
          reply != null
              ? _messageText(reply)
              : t['error'] == null
              ? ''
              : _error(t['error']),
        )
        ..state = switch (status(t)) {
          'inProgress' => 'running',
          'failed' => 'errored',
          'completed' => 'completed',
          'interrupted' => 'interrupted',
          _ => 'unknown',
        };
      setState(() => details[id] = detail);
    } catch (_) {
      /* Keep the event row accessible when detail is unavailable. */
    } finally {
      active--;
      if (mounted && queue.isNotEmpty) {
        active++;
        fetch(queue.removeLast());
      }
    }
  }

  String state(_Worker w) {
    final snapshot = details[w.id]?.state;
    if (snapshot != null &&
        snapshot != 'unknown' &&
        (w.state == 'unknown' || w.state == 'pendingInit')) {
      return snapshot;
    }
    return w.state;
  }

  @override
  Widget build(BuildContext context) {
    final workers = widget.workers, chat = widget.chat;
    final counts = <String, int>{};
    for (final w in workers) {
      final label = switch (state(w)) {
        'pendingInit' || 'running' => '运行中',
        'completed' => '已完成',
        'failed' || 'errored' => '失败',
        'shutdown' || 'interrupted' || 'notFound' => '停止',
        _ => '',
      };
      counts[label] = (counts[label] ?? 0) + 1;
    }
    final summary = [
      '${workers.length} 个子 Agent',
      for (final s in ['运行中', '已完成', '失败', '停止'])
        if (counts.containsKey(s)) '${counts[s]} $s',
    ].join(' · ');
    final colors = Theme.of(context).colorScheme;
    return _Fold(
      key: ValueKey(('workers', widget.key)),
      label: summary,
      icon: Icons.groups_outlined,
      body: () {
        final names = {for (final a in chat.agents) a['id']: a};
        load(names);
        return Column(
          children: [
            for (final w in workers)
              ListTile(
                dense: true,
                contentPadding: const EdgeInsetsDirectional.only(start: 12),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        w.name(names[w.id]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      _states[state(w)] ?? '状态未知',
                      style: TextStyle(
                        fontSize: 12,
                        color: switch (state(w)) {
                          'running' || 'pendingInit' => colors.primary,
                          'failed' || 'errored' => colors.error,
                          _ => colors.onSurfaceVariant,
                        },
                      ),
                    ),
                  ],
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final text in [
                      w.prompt.isEmpty ? details[w.id]?.prompt ?? '' : w.prompt,
                      w.result.isEmpty ? details[w.id]?.result ?? '' : w.result,
                    ])
                      if (text.isNotEmpty)
                        Text(
                          text,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                  ],
                ),
                trailing: chat.onAgent == null
                    ? null
                    : const Icon(Icons.chevron_right),
                onTap: chat.onAgent == null ? null : () => chat.onAgent!(w.id),
              ),
          ],
        );
      },
    );
  }
}
