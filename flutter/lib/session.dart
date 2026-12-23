import 'dart:async';
import 'package:flutter/foundation.dart';
import 'bridge.dart';

List<Obj> rows(dynamic value) =>
    value is List ? value.whereType<Obj>().toList() : [];
String titleOf(Obj t) {
  for (final key in ['agentNickname', 'name', 'preview', 'agentRole']) {
    final text = t[key]?.toString().trim();
    if (text != null && text.isNotEmpty) return text.split('\n').first;
  }
  return t['parentThreadId'] == null ? '新对话' : '子 Agent';
}

String? status(Obj t) => t['status'] is Map ? t['status']['type'] : t['status'];
String? group(Obj t) => t['projectless'] == true
    ? null
    : t['sidebarProject']?['id'] ?? t['projectId'];
String displayError(Object e) => e is FormatException
    ? e.message
    : e is TimeoutException
    ? '请求超时，请刷新核对结果。'
    : '$e'.replaceFirst('Exception: ', '');

class Session extends ChangeNotifier {
  Session(this.api, this.config) {
    _sub = api.events.listen(_event);
  }
  final Channel api;
  final Obj config;
  late final StreamSubscription<Obj> _sub;
  List<Obj> threads = [],
      projects = [],
      models = [],
      turns = [],
      agents = [],
      pending = [];
  final receipts = <String, Obj>{}, failures = <String>{}, running = <String>{};
  Obj? current, project;
  String? get id => current?['id'];
  String? model, effort, turn, older, cursor, error, retry;
  String access = 'default';
  bool loading = false,
      sending = false,
      offline = false,
      started = false,
      compacting = false;
  int _page = 0, _index = 0, _revision = 0;
  bool _disposed = false;
  Timer? _retry;
  int _attempt = 0;
  final _terminal = <String>{};
  bool unread(String id) => receipts[id]?['firstUnread'] != null;
  String? paintedRevision;
  final _seen = <(String, String)>{};
  Future<void> acknowledge() async {
    final key = id, revision = paintedRevision;
    if (key == null ||
        revision == null ||
        !unread(key) ||
        receipts[key]?['revision'] != revision ||
        offline ||
        loading ||
        turn != null ||
        turns.isEmpty ||
        !_seen.add((key, revision))) {
      return;
    }
    try {
      final reply = await api.call('thread/readState/update', {
        'threadId': key,
        'operation': {'type': 'read'},
        'expectedRevision': revision,
      });
      final state = reply['readState'];
      if (state is Obj &&
          state['firstUnread'] == null &&
          receipts[key]?['revision'] == revision) {
        receipts[key] = state;
        emit();
      }
    } catch (_) {
      /* Keep the dot until a fresh receipt arrives; do not replay a stale revision. */
    }
  }

  void emit() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _page++;
    _index++;
    _retry?.cancel();
    _sub.cancel();
    super.dispose();
  }

  Future<void> guard(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      error = displayError(e);
      emit();
    }
  }

  Future<void> load({bool more = false}) async {
    final stamp = ++_index;
    final pages = await Future.wait([
      api.call('thread/list', {if (more) 'cursor': cursor}),
      if (!more) api.call('host/projects'),
      if (!more) api.call('model/list'),
    ]);
    if (stamp != _index) return;
    final list = pages.first;
    threads = {
      for (final t in [if (more) ...threads, ...rows(list['data'])]) t['id']: t,
    }.values.toList();
    cursor = list['nextCursor'];
    if (!more) {
      projects = rows(pages[1]['choices'] ?? pages[1]['data']);
      models = rows(pages[2]['data']);
    }
    for (final t in rows(list['data'])) {
      final key = t['id'];
      final receipt = list['readStates']?[key];
      if (receipt is Obj) receipts[key] = receipt;
      if (status(t) == 'active') {
        running.add(key);
      } else if (key != id || turn == null) {
        running.remove(key);
      }
      if (t['status'] is Map && t['status']['hasError'] == true) {
        failures.add(key);
      }
    }
    emit();
  }

  Future<({List<Obj> items, String? next})> history(
    String key, {
    String? before,
  }) async {
    final seen = <String>{}, items = <String, Obj>{};
    String? next = before;
    for (var n = 0; n < 5; n++) {
      if (next != null && !seen.add(next)) break;
      final p = await api.call('thread/turns/list', {
        'threadId': key,
        'limit': 12,
        'sortDirection': 'desc',
        'itemsView': 'full',
        'cursor': ?next,
      });
      for (final t in rows(p['data'])) {
        items.putIfAbsent(t['id'], () => t);
      }
      next = p['nextCursor'];
      if (next == null || seen.contains(next)) {
        next = null;
        break;
      }
      if (items.values.any(
        (t) => rows(
          t['items'],
        ).any((i) => ['userMessage', 'agentMessage'].contains(i['type'])),
      )) {
        break;
      }
    }
    return (items: items.values.toList().reversed.toList(), next: next);
  }

  Future<void> earlier() async {
    final stamp = _page, key = id, before = older;
    if (key == null || before == null) return;
    final p = await history(key, before: before);
    if (stamp != _page || before != older) return;
    turns = {
      for (final t in [...p.items, ...turns]) t['id']: t,
    }.values.toList();
    older = p.next;
    emit();
  }

  void fresh() {
    _page++;
    current = null;
    paintedRevision = null;
    model = effort = turn = older = error = retry = null;
    access = 'default';
    turns = [];
    pending = [];
    agents = [];
    started = loading = compacting = false;
    emit();
  }

  Future<void> open(Obj row) async {
    if (row['parentThreadId'] != null) throw StateError('子会话只读');
    fresh();
    current = row;
    loading = true;
    emit();
    final stamp = _page, key = id!;
    try {
      final info = await api.call('thread/read', {
        'threadId': key,
        'includeTurns': false,
      });
      if (stamp != _page) return;
      final t = info['thread'] as Obj;
      if (t['id'] != key || t['parentThreadId'] != null) {
        fresh();
        throw StateError('会话不匹配');
      }
      current = {...row, ...t};
      model = t['model'] ?? row['model'];
      effort = t['reasoningEffort'];
      access = t['webAccessMode'] ?? 'default';
      if (info['readState'] is Obj) receipts[key] = info['readState'];
      final revision = receipts[key]?['revision'];
      await refresh();
      if (stamp == _page) paintedRevision = revision;
      if (stamp != _page) return;
      await Future.wait([guard(loadAgents), guard(loadPending)]);
    } finally {
      if (stamp == _page) {
        loading = false;
        emit();
      }
    }
  }

  Future<void> loadPending() async {
    final stamp = _page;
    if (id == null) return;
    final data = await api.call('host/pending', {'threadId': id});
    if (stamp == _page) {
      pending = rows(data['data']);
      emit();
    }
  }

  Future<void> loadAgents() async {
    final stamp = _page, parent = id;
    if (parent == null) return;
    final children = <String, Obj>{}, seen = <String>{};
    String? next;
    do {
      final p = await api.call('host/agents', {
        'parentThreadId': parent,
        'cursor': ?next,
      });
      if (stamp != _page) return;
      for (final a in rows(p['data'])) {
        if (a['parentThreadId'] == parent && a['id'] != parent) {
          children[a['id']] = a;
        }
      }
      next = p['nextCursor'];
    } while (next != null && seen.add(next));
    agents = children.values.toList();
    emit();
  }

  Future<void> refresh() async {
    final stamp = _page, key = id, rev = _revision;
    if (key == null) return;
    final page = await history(key);
    if (stamp != _page) return;
    if (rev == _revision) {
      turns = {
        for (final t in [...turns, ...page.items]) t['id']: t,
      }.values.toList();
      if (page.items.length == turns.length) older = page.next;
      final latest = turns.lastOrNull;
      if (latest != null) {
        final st = status(latest);
        if (st == 'inProgress' && !_terminal.contains(latest['id'])) {
          turn = latest['id'];
          started = true;
          running.add(key);
        } else if (st != 'inProgress' &&
            (turn == null || turn == latest['id'])) {
          turn = null;
          started = compacting = false;
          running.remove(key);
        }
        if (st == 'failed') failures.add(key);
        if (st == 'completed') failures.remove(key);
      }
    } else {
      turns = {
        for (final t in [...page.items, ...turns]) t['id']: t,
      }.values.toList();
      older ??= page.next;
    }
    emit();
  }

  Future<void> send(String raw) async {
    final text = raw.trim();
    if (text.isEmpty || sending || loading || offline || compacting) return;
    if (text == '/compact') {
      if (id == null || turn != null) throw StateError('请选择已有且空闲的会话');
      await compact();
      return;
    }
    final stamp = _page,
        mode = access,
        choice = model,
        level = effort,
        active = turn;
    var key = id;
    sending = true;
    error = null;
    emit();
    final input = [
      {'type': 'text', 'text': text},
    ];
    try {
      if (active != null) {
        await api.call('turn/steer', {
          'threadId': key,
          'expectedTurnId': active,
          'input': input,
        });
        return;
      }
      final result = key == null
          ? await api.call('thread/start', {
              'cwd': project?['path'] ?? config['home'],
              'selectedProjectId': project?['id'],
              'accessMode': mode,
              'model': ?choice,
              'confirmedFullAccess': mode == 'full-access',
            })
          : await api.call('thread/resume', {
              'threadId': key,
              'accessMode': mode,
            });
      if (stamp != _page || mode != access) throw StateError('会话或权限已变化，未发送');
      final t = result['thread'] as Obj;
      if (t['parentThreadId'] != null ||
          t['id'] == null ||
          key != null && t['id'] != key) {
        throw StateError('目标会话不一致，未发送');
      }
      if ((result['mode'] == 'full-access') != (mode == 'full-access') ||
          mode == 'guardian-approvals' && result['reviewer'] != 'auto_review') {
        throw StateError('权限不一致，未发送');
      }
      if (key == null) {
        current = t;
        key = id!;
        threads = [t, ...threads.where((x) => x['id'] != key)];
      }
      model ??= result['model'];
      effort ??= result['reasoningEffort'];
      emit();
      final sent = await api.call('turn/start', {
        'threadId': key,
        'accessMode': mode,
        'input': input,
        'model': ?choice,
        'effort': ?level,
      });
      final tid = sent['turn']?['id'];
      if (tid == null) throw StateError('未收到任务编号，请刷新核对');
      if (stamp == _page && !_terminal.contains(tid) && turn == null) {
        turn = tid;
        started = false;
      }
    } finally {
      sending = false;
      emit();
    }
  }

  Future<void> stop() async {
    if (turn != null && id != null && !offline) {
      await api.call('turn/interrupt', {'threadId': id, 'turnId': turn});
    }
  }

  Future<void> compact() async {
    if (id == null || turn != null || compacting || sending) return;
    final stamp = _page;
    compacting = true;
    emit();
    try {
      await api.call('thread/compact/start', {'threadId': id});
    } catch (_) {
      if (stamp == _page) {
        compacting = false;
        emit();
      }
      rethrow;
    }
  }

  Future<void> setAccess(String mode) async {
    final key = id;
    if (key != null) {
      if (mode == 'full-access') {
        await api.call('host/access/confirm', {
          'threadId': key,
          'confirmed': true,
        });
      } else {
        await api.call('host/reviewer/set', {
          'threadId': key,
          'turnId': turn,
          'reviewer': mode == 'guardian-approvals' ? 'auto_review' : 'user',
        });
      }
    }
    if (key == id) {
      access = mode;
      emit();
    }
  }

  void _event(Obj event) {
    final kind = event['type'];
    if (kind == 'offline') {
      offline = true;
      emit();
      _schedule();
      return;
    }
    if (kind == 'host/access/changed' && event['threadId'] == id) {
      access = event['mode'];
      emit();
      return;
    }
    if (kind == 'host/reviewer/changed' && event['threadId'] == id) {
      access = event['reviewer'] == 'auto_review'
          ? 'guardian-approvals'
          : 'default';
      emit();
      return;
    }
    final p = event['payload']?['params'];
    if (p is! Obj) return;
    final data = event['payload'] as Obj;
    final key = p['threadId'], method = data['method'];
    if (kind == 'codex/request') {
      if (key == id) {
        pending = [...pending.where((v) => v['id'] != data['id']), data];
        emit();
      }
      return;
    }
    if (method == 'serverRequest/resolved') {
      pending = pending.where((v) => v['id'] != p['requestId']).toList();
      emit();
      return;
    }
    if (method == 'thread/readState/changed' && p['readState'] is Obj) {
      receipts[key] = p['readState'];
      emit();
      return;
    }
    if (key == null) return;
    final t = p['turn'];
    final tid = t?['id'] ?? p['turnId'];
    if (method == 'turn/started' && tid != null && !_terminal.contains(tid)) {
      running.add(key);
      if (key == id) {
        turn = tid;
        started = true;
        retry = null;
      }
    }
    if (method == 'turn/completed' && tid != null) {
      if (key == id && turn != null && tid != turn) return;
      _terminal.add(tid);
      if (_terminal.length > 512) _terminal.remove(_terminal.first);
      running.remove(key);
      if (t['status'] == 'failed') failures.add(key);
      if (t['status'] == 'completed') failures.remove(key);
      if (key == id && (turn == tid || turn == null)) {
        pending = [];
        turn = null;
        started = compacting = false;
        retry = null;
        unawaited(guard(loadAgents));
      }
    }
    if (key != id) {
      emit();
      return;
    }
    if (method == 'error') {
      retry = p['willRetry'] == true ? '正在重试…' : null;
      if (retry == null) error = p['error']?['message'] ?? '执行失败';
      emit();
      return;
    }
    if (tid == null ||
        ![
          'turn/started',
          'turn/completed',
          'item/started',
          'item/completed',
          'item/agentMessage/delta',
        ].contains(method)) {
      return;
    }
    if (_terminal.contains(tid) && method != 'turn/completed') return;
    _revision++;
    final old = turns.where((v) => v['id'] == tid).firstOrNull;
    final items = rows(old?['items']);
    final item = p['item'];
    final itemId = item?['id'] ?? p['itemId'];
    if (itemId != null) {
      final i = items.indexWhere((v) => v['id'] == itemId);
      final Obj next =
          item ??
          {
            'id': itemId,
            'type': 'agentMessage',
            'text': '${i < 0 ? '' : items[i]['text'] ?? ''}${p['delta'] ?? ''}',
          };
      if (i < 0) {
        items.add(next);
      } else {
        items[i] = next;
      }
      if (next['type'] == 'collabAgentToolCall') unawaited(guard(loadAgents));
    }
    final Obj row = {
      'id': tid,
      ...?old,
      if (t is Obj) ...t,
      'items': rows(t?['items']).isEmpty ? items : t['items'],
    };
    turns = [
      for (final v in turns)
        if (v['id'] == tid) row else v,
      if (old == null) row,
    ];
    emit();
  }

  void _schedule() {
    if (_disposed || api is! Bridge) return;
    _retry?.cancel();
    _retry = Timer(
      Duration(seconds: 1 << _attempt.clamp(0, 4)),
      () => unawaited(reconnect()),
    );
  }

  Future<void> reconnect() async {
    if (!offline || api is! Bridge || _disposed) return;
    _retry?.cancel();
    try {
      await (api as Bridge).reconnect();
      _attempt = 0;
      offline = false;
      error = null;
      emit();
      await guard(sync);
    } catch (e) {
      _attempt++;
      error = '连接中断，正在重连。若登录过期请重新连接。';
      emit();
      _schedule();
    }
  }

  Future<void> sync() async {
    await load();
    if (id != null) await Future.wait([refresh(), loadPending(), loadAgents()]);
  }
}
