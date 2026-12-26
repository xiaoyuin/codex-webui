import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'bridge.dart';
import 'live_items.dart';
import 'upload_reference.dart';

List<Obj> rows(dynamic value) =>
    value is List ? value.whereType<Obj>().toList() : [];
String titleOf(Obj t) {
  for (final key in ['agentNickname', 'name', 'preview', 'agentRole']) {
    final text = t[key]?.toString().trim();
    if (text != null && text.isNotEmpty) {
      final first = text.split('\n').first;
      return uploadReference(first)?.name ??
          (key == 'preview' ? truncatedUploadName(t[key].toString()) : null) ??
          first;
    }
  }
  return t['parentThreadId'] == null ? '新对话' : '子 Agent';
}

String? status(Obj t) => t['status'] is Map ? t['status']['type'] : t['status'];
String? group(Obj t) =>
    t['projectless'] == true || t['workspaceKind'] == 'projectless'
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
  String? _model, _effort, turn, older, cursor, error, retry;
  bool _override = false;
  String? get model => _model;
  String? get effort => _effort;
  set model(String? value) {
    _model = value;
    _override = true;
  }

  set effort(String? value) {
    _effort = value;
    _override = true;
  }

  void selectModel(String model, String? effort) {
    this.model = model;
    this.effort = effort;
    emit();
  }

  void _nativeModel(Obj data) {
    if (_override) return;
    if (data['model'] != null && _model != data['model']) {
      _model = data['model'];
      _effort = null;
    }
    if (data.containsKey('reasoningEffort')) _effort = data['reasoningEffort'];
  }

  String access = 'default';
  bool loading = false,
      sending = false,
      offline = false,
      started = false,
      compacting = false;
  int _page = 0, _index = 0, _revision = 0;
  bool _disposed = false;
  Timer? _retry;
  int _attempt = 0, _connection = 0;
  bool _connecting = false;
  // Identity is a pair: independent threads can reuse the same turn id.
  final _active = <String, String>{};
  final _closed = <String, String>{};
  void _clearActive(String key) {
    final prior = _active.remove(key);
    if (prior != null) _closed[key] = prior;
    running.remove(key);
    if (key != id) return;
    turn = _writer = retry = null;
    _pendingReview = null;
    started = false;
    _approvalRequest++;
    pending = [];
    if (_compactTurn != null) _dropCompact();
  }

  final _terminal = <(String, String)>{};
  final _outcomeClock = <String, int>{};
  void _begin(String key, String tid, {bool confirmed = true}) {
    _outcomeClock[key] = ++_clock;
    _active[key] = tid;
    running.add(key);
    if (key != id) return;
    if (compacting && _compactTurn == null) {
      _compactTimer?.cancel();
      _compactTurn = tid;
    }
    turn = tid;
    started = confirmed;
    retry = null;
    final review = _pendingReview;
    _pendingReview = null;
    if (review != null) {
      _restoreAccess(review.thread, review.version, requireLive: true);
    }
  }

  void _end(String key, Obj t) {
    final tid = t['id'] as String;
    _outcomeClock[key] = ++_clock;
    _terminal.add((key, tid));
    if (_terminal.length > 512) _terminal.remove(_terminal.first);
    _active.remove(key);
    running.remove(key);
    if (status(t) == 'failed' || t['error'] != null) {
      failures.add(key);
    } else if (status(t) == 'completed') {
      failures.remove(key);
    }
    if (key != id) return;
    if (tid == _compactTurn) {
      if (failures.contains(key) && status(t) != 'interrupted') {
        error = '压缩失败，请检查模型服务后重试';
      } else if (status(t) == 'interrupted') {
        error = '已停止压缩';
      } else if (!_sawCompact &&
          !rows(t['items']).any((x) => x['type'] == 'contextCompaction')) {
        error = '未确认压缩结果，请检查对话';
      }
      _dropCompact();
    }
    turn = _writer = null;
    _pendingReview = null;
    retry = null;
    started = false;
    _approvalRequest++;
    pending = [];
  }

  bool unread(String id) => receipts[id]?['firstUnread'] != null;
  int _clock = 0;
  final _receiptClock = <String, int>{};
  void _receipt(String key, dynamic state, int since) {
    if (state is! Obj ||
        state['revision'] is! String ||
        state['revision'].isEmpty ||
        (_receiptClock[key] ?? 0) > since ||
        receipts[key]?['revision'] == state['revision']) {
      return;
    }
    receipts[key] = state;
    _receiptClock[key] = ++_clock;
  }

  String? paintedRevision;
  final _seen = <(String, String)>{};
  Future<void> acknowledge() async {
    final key = id, revision = paintedRevision, stamp = _page;
    if (key == null ||
        revision == null ||
        _disposed ||
        archived ||
        sending ||
        compacting ||
        pending.isNotEmpty ||
        running.contains(key) ||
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
      if (stamp == _page &&
          state is Obj &&
          state.containsKey('firstUnread') &&
          state['firstUnread'] == null &&
          receipts[key]?['revision'] == revision) {
        _receipt(key, state, _clock);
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
    _poll?.cancel();
    _compactTimer?.cancel();
    _sidebar?.cancel();
    _sub.cancel();
    super.dispose();
  }

  Future<void> guard(Future<void> Function() action) async {
    var stamp = _page;
    try {
      final future = action();
      stamp = _page; // open() may synchronously start a new navigation.
      await future;
    } catch (e) {
      if (stamp != _page || _disposed) return;
      error = displayError(e);
      emit();
    }
  }

  bool get archived =>
      current?['archived'] == true ||
      current?['archivedAt'] != null ||
      current?['path']?.toString().contains('/archived_sessions/') == true;

  void _checkWritable() {
    if (_disposed || offline) throw StateError('连接中断，请先刷新');
    if (archived) throw StateError('归档对话仅供查看');
    if (_deleting.contains(id)) throw StateError('正在删除会话');
  }

  Future<Obj> createProject(String name) async {
    name = name.trim();
    if (_disposed || offline) throw StateError('连接中断，请先刷新');
    if (name.isEmpty ||
        name.startsWith('.') ||
        name.length > 80 ||
        RegExp(r'[\x00-\x1f\x7f/\\:]').hasMatch(name)) {
      throw const FormatException('请输入有效的项目名称');
    }
    final made = await api.call('host/project/create', {
      'name': name,
      'key': const Uuid().v4(),
    });
    if (made['id'] is! String ||
        made['path'] is! String ||
        made['path'].isEmpty) {
      throw StateError('创建未确认，请刷新项目列表');
    }
    if (!_disposed && !offline) {
      projects = [made, ...projects.where((p) => p['id'] != made['id'])];
      emit();
    }
    return made;
  }

  final _deleting = <String>{};
  bool deleting(String? key) => _deleting.contains(key);
  Future<void> deleteThread(Obj row) async {
    final key = row['id'];
    if (_disposed ||
        offline ||
        key is! String ||
        key.isEmpty ||
        row['parentThreadId'] != null ||
        status(row) == 'active' ||
        running.contains(key) ||
        (id == key &&
            (turn != null ||
                loading ||
                sending ||
                compacting ||
                pending.isNotEmpty)) ||
        !_deleting.add(key)) {
      throw StateError('会话不可删除或仍在执行');
    }
    try {
      await api.call('thread/delete', {'threadId': key});
      if (_disposed || offline) return;
      _index++;
      _scheduleSidebar();
      _search.updateAll((_, n) => n + 1);
      threads = threads.where((t) => t['id'] != key).toList();
      receipts.remove(key);
      failures.remove(key);
      running.remove(key);
      if (id == key) {
        fresh();
      } else {
        emit();
      }
    } finally {
      _deleting.remove(key);
    }
  }

  final _search = <bool, int>{};
  Future<List<Obj>> searchThreads(String query, {bool archived = false}) async {
    final stamp = (_search[archived] ?? 0) + 1;
    _search[archived] = stamp;
    final results = <String, Obj>{}, seen = <String>{};
    final term = query.trim();
    String? next;
    do {
      final since = _clock;
      final p = await api.call('thread/list', {
        'limit': 50,
        'archived': archived,
        'cursor': ?next,
        if (term.isNotEmpty) 'searchTerm': term,
      });
      if (_disposed || offline || stamp != _search[archived]) return [];
      for (final row in rows(p['data'])) {
        if (row['id'] is String && row['parentThreadId'] == null) {
          _receipt(row['id'], p['readStates']?[row['id']], since);
          results[row['id']] = {...row, 'archived': archived};
        }
      }
      next = p['nextCursor'];
    } while (next != null && next.isNotEmpty && seen.add(next));
    return results.values.toList();
  }

  int _depth = 1;
  // Keep the last-selected summary when scanning older pages for badges.
  String? restoreId;
  void _summary(Obj t, int since) {
    final key = t['id'] as String;
    if ((_outcomeClock[key] ?? 0) > since) return;
    if (key == id && !archived) {
      _nativeModel(t);
      current = {
        ...current!,
        for (final field in [
          'name',
          'preview',
          'model',
          'status',
          'updatedAt',
          'recencyAt',
        ])
          if (t.containsKey(field)) field: t[field],
      };
    }
    if (status(t) == 'active') {
      running.add(key);
    } else if (!_active.containsKey(key)) {
      running.remove(key);
    }
    if (status(t) == 'systemError' ||
        t['status'] is Map && t['status']['hasError'] == true) {
      failures.add(key);
    }
  }

  Future<void> _checkOutcome(String key, int since, int stamp) async {
    try {
      final p = await api.call('thread/turns/list', {
        'threadId': key,
        'limit': 1,
        'sortDirection': 'desc',
        'itemsView': 'summary',
      });
      if (stamp != _index || key == id || (_outcomeClock[key] ?? 0) > since) {
        return;
      }
      final latest = rows(p['data']).firstOrNull;
      if (latest == null || latest['id'] is! String || status(latest) == null) {
        return;
      }
      if (_terminal.contains((key, latest['id']))) return;
      final active = _active[key];
      if (active != null && active != latest['id']) return;
      if (status(latest) == 'inProgress') {
        if (_closed[key] != latest['id']) _begin(key, latest['id']);
      } else {
        _end(key, latest);
      }
    } catch (_) {
      // Preserve the last known result if a summary cannot be read.
    }
  }

  Timer? _sidebar;
  Future<void> load({bool more = false}) => _load(more: more, metadata: !more);

  Future<void> _load({bool more = false, bool metadata = false}) async {
    if (_disposed || offline || more && cursor == null) return;
    _sidebar?.cancel();
    final request = ++_index;
    try {
      await _pages(request, more, metadata);
    } finally {
      if (!_disposed && !offline && request == _index) _scheduleSidebar();
    }
  }

  void _scheduleSidebar({int milliseconds = 15000}) {
    _sidebar?.cancel();
    if (_disposed || offline) return;
    _sidebar = Timer(Duration(milliseconds: milliseconds), () async {
      try {
        await _load();
      } catch (_) {
        /* Retain rows until the next read. */
      }
    });
  }

  Future<void> _pages(int stamp, bool more, bool metadata) async {
    final target = _depth + (more ? 1 : 0);
    final visible = <String, Obj>{}, seen = <String>{};
    String? next;
    var depth = 0;
    do {
      final since = _clock;
      final pages = await Future.wait([
        api.call('thread/list', {'limit': 50, 'cursor': ?next}),
        if (depth == 0 && metadata) api.call('host/projects'),
        if (depth == 0 && metadata) api.call('model/list'),
      ]);
      if (stamp != _index) return;
      if (depth == 0 && metadata) {
        projects = rows(pages[1]['choices'] ?? pages[1]['data']);
        models = rows(pages[2]['data']);
      }
      depth++;
      final page = pages.first;
      final checks = [
        for (final t in rows(page['data']))
          if (t['id'] != id &&
              status(t) != 'active' &&
              status(t) != 'systemError' &&
              (running.contains(t['id']) || failures.contains(t['id'])) &&
              (_outcomeClock[t['id']] ?? 0) <= since)
            t['id'] as String,
      ];
      for (var i = 0; i < checks.length; i += 2) {
        await Future.wait(
          checks.skip(i).take(2).map((k) => _checkOutcome(k, since, stamp)),
        );
        if (stamp != _index) return;
      }
      for (final row in rows(page['data'])) {
        final key = row['id'];
        if (key is! String || row['parentThreadId'] != null) continue;
        final state = page['readStates']?[key];
        _receipt(key, state, since);
        _summary(row, since);
        if (depth <= target ||
            key == restoreId ||
            key == id ||
            unread(key) ||
            failures.contains(key)) {
          visible[key] = row;
        }
      }
      next = page['nextCursor'];
      if (next != null && (next.isEmpty || !seen.add(next))) next = null;
      if (depth <= target) cursor = next;
      // Paint requested pages first, then add older rows with badges only.
      if (depth == target || next == null) {
        _depth = target;
        threads = visible.values.toList();
        emit();
      }
    } while (next != null && stamp == _index);
  }

  Future<List<Obj>> _fullHistory(String key) async {
    final info = await api.call('thread/read', {
      'threadId': key,
      'includeTurns': true,
    });
    final t = info['thread'];
    if (t is! Obj ||
        t['id'] != key ||
        key == id && t['parentThreadId'] != null) {
      throw StateError('会话不匹配');
    }
    return rows(t['turns']);
  }

  Future<({List<Obj> items, String? next})> history(
    String key, {
    String? before,
  }) async {
    final stamp = _page;
    final seen = <String>{}, items = <String, Obj>{};
    String? next = before;
    for (var n = 0; n < 5; n++) {
      if (next != null && !seen.add(next)) break;
      Obj p;
      try {
        p = await api.call('thread/turns/list', {
          'threadId': key,
          'limit': 12,
          'sortDirection': 'desc',
          'itemsView': 'full',
          'cursor': ?next,
        });
        if (p['data'] is! List) throw const FormatException('会话分页无效');
      } catch (_) {
        if (stamp != _page || offline || _disposed) break;
        if (n > 0) break;
        if (before != null) rethrow;
        final all = await _fullHistory(key);
        return (items: all, next: null);
      }
      if (stamp != _page) break;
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
    _poll?.cancel();
    _dropCompact();
    _writer = null;
    _pendingReview = null;
    sending = false;
    current = null;
    paintedRevision = null;
    _changingAccess = false;
    _override = false;
    _model = _effort = turn = older = error = retry = null;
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
    final stamp = _page, key = id!, since = _clock, version = _review;
    try {
      final info = await api.call('thread/read', {
        'threadId': key,
        'includeTurns': false,
      });
      if (stamp != _page) return;
      final t = info['thread'] as Obj;
      if (t['id'] != key || t['parentThreadId'] != null) {
        throw StateError('会话不匹配');
      }
      current = {...row, ...t, if (row['archived'] == true) 'archived': true};
      if ((_outcomeClock[key] ?? 0) <= since) {
        if (status(current!) == 'active') running.add(key);
        if (['idle', 'notLoaded'].contains(status(t))) _clearActive(key);
      }
      _nativeModel(row);
      _nativeModel(t);

      _receipt(key, info['readState'], since);
      await refresh();
      if (stamp != _page) return;
      _restoreAccess(t, version);
      await Future.wait([guard(loadAgents), guard(loadPending)]);
    } catch (e) {
      if (stamp != _page) return;
      fresh();
      error = displayError(e);
      emit();
      rethrow;
    } finally {
      if (stamp == _page) {
        loading = false;
        emit();
      }
    }
  }

  int _approvalRequest = 0;
  Future<void> loadPending() async {
    final stamp = _page, request = ++_approvalRequest;
    if (id == null || offline || archived) return;
    final data = await api.call('host/pending', {'threadId': id});
    if (stamp == _page && request == _approvalRequest) {
      pending = rows(data['data'])
          .where(
            (r) =>
                r['params']?['threadId'] == id &&
                (turn == null ||
                    r['params']?['turnId'] == null ||
                    r['params']['turnId'] == turn),
          )
          .toList();
      emit();
    }
  }

  int _agentRequest = 0;
  Future<void> loadAgents() async {
    final stamp = _page, parent = id, request = ++_agentRequest;
    if (parent == null || offline || _disposed) return;
    final children = <String, Obj>{}, seen = <String>{};
    String? next;
    do {
      final p = await api.call('host/agents', {
        'parentThreadId': parent,
        'cursor': ?next,
      });
      if (stamp != _page || request != _agentRequest) return;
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

  Timer? _poll;
  int _snapshot = 0;
  String? _writer;
  bool get ownsTurn => turn != null && turn == _writer;

  void _schedulePoll() {
    _poll?.cancel();
    if (_disposed || offline || archived || id == null) return;
    final busy = turn != null || compacting || running.contains(id);
    _poll = Timer(Duration(milliseconds: busy ? 800 : 2400), () async {
      final stamp = _page;
      try {
        await _snapshotTurns(latestOnly: true);
      } catch (_) {
        // Transient read failure: keep the painted conversation and retry only reads.
      } finally {
        if (stamp == _page) _schedulePoll();
      }
    });
  }

  Future<Obj?> _live(String key) async {
    if (archived) return null;
    try {
      final data = await api.call('host/thread/live', {'threadId': key});
      final t = data['turn'];
      if (data['active'] == true &&
          t is Obj &&
          t['id'] is String &&
          t['id'] != _closed[key] &&
          !_terminal.contains((key, t['id']))) {
        return {...t, 'status': 'inProgress'};
      }
    } catch (_) {
      // Older servers and rollouts outside sessions may lack this optional view.
    }
    return null;
  }

  Future<void> refresh() async {
    final stamp = _page;
    _poll?.cancel();
    try {
      await _snapshotTurns(latestOnly: false);
    } finally {
      if (stamp == _page) _schedulePoll();
    }
  }

  // A rollout snapshot can lag behind deltas already received on the socket.
  Obj _mergeLive(Obj previous, Obj next) {
    final items = rows(next['items']);
    for (final prior in rows(previous['items'])) {
      if (prior['id'] == null) continue;
      final i = items.indexWhere((item) => item['id'] == prior['id']);
      if (i < 0) {
        items.add(prior);
      } else if (prior['text'] is String &&
          (prior['text'] as String).startsWith(items[i]['text'] ?? '')) {
        items[i] = prior;
      }
    }
    return {...previous, ...next, 'items': items};
  }

  Future<void> _snapshotTurns({required bool latestOnly}) async {
    final stamp = _page,
        key = id,
        rev = _revision,
        revision = receipts[id]?['revision'];
    if (key == null || offline || _disposed) return;
    final request = ++_snapshot;
    final outcome = _outcomeClock[key];
    bool stale() => stamp != _page || request != _snapshot;
    final live = await _live(key);
    if (stale()) return;
    List<Obj> incoming;
    if (latestOnly) {
      if (rev != _revision && _pendingReview == null) return;
      if (live != null) {
        incoming = [live];
      } else {
        try {
          final p = await api.call('thread/turns/list', {
            'threadId': key,
            'limit': 1,
            'sortDirection': 'desc',
            'itemsView': 'full',
          });
          incoming = rows(p['data']);
        } catch (_) {
          if (stale()) return;
          incoming = (await _fullHistory(key)).reversed.take(1).toList();
        }
      }
      if (stale() || incoming.isEmpty) return;
      if (rev != _revision) {
        // Only trust the ID, not the stale content of an overlapping poll.
        final tid = incoming.last['id'];
        if (turn == null &&
            tid is String &&
            _pendingReview?.thread['webLiveReview']?['turnId'] == tid &&
            turns.lastOrNull?['id'] == tid &&
            status(incoming.last) == 'inProgress' &&
            outcome == _outcomeClock[key] &&
            tid != _closed[key] &&
            !_terminal.contains((key, tid))) {
          _begin(key, tid);
          emit();
        }
        return;
      }
    } else {
      final page = await history(key);
      if (stale()) return;
      incoming = page.items;
      if (turns.isEmpty ||
          turns.every((t) => incoming.any((x) => x['id'] == t['id']))) {
        older = page.next;
      }
      if (live != null) {
        incoming = [...incoming.where((t) => t['id'] != live['id']), live];
      }
    }
    if (rev != _revision ||
        !latestOnly &&
            loading &&
            turn != null &&
            incoming.lastOrNull?['id'] != turn) {
      // A delta can arrive before reconnect has rediscovered the active turn.
      // Keep the streamed items, but accept a corroborating live identity.
      final latest = incoming.lastOrNull;
      final tid = turns.lastOrNull?['id'];
      if (turn == null &&
          outcome == _outcomeClock[key] &&
          tid is String &&
          latest != null &&
          tid == latest['id'] &&
          status(latest) == 'inProgress' &&
          tid != _closed[key] &&
          !_terminal.contains((key, tid))) {
        _begin(key, tid);
        // Keep the streamed row last so further deltas are accepted.
        incoming = incoming.take(incoming.length - 1).toList();
      }
      turns = {
        for (final t in [...incoming, ...turns]) t['id']: t,
      }.values.toList();
      emit();
      return;
    }
    var latest = incoming.lastOrNull;
    if (latest == null) return;
    final tid = latest['id'];
    if (tid is! String || turn != null && turn != tid && latestOnly) return;
    final existing = turns.where((t) => t['id'] == tid).firstOrNull;
    if (latestOnly && existing != null && turns.last['id'] != tid) return;
    if (existing != null && status(latest) == 'inProgress') {
      latest = _mergeLive(existing, latest);
      incoming = [...incoming.take(incoming.length - 1), latest];
    }
    final firstUnread = receipts[key]?['firstUnread'];
    final unreadTurn = firstUnread is Obj ? firstUnread['turnId'] : null;
    final painted =
        unreadTurn == null ||
        incoming.any((t) => t['id'] == unreadTurn) ||
        turns.any((t) => t['id'] == unreadTurn);
    if (latestOnly &&
        (turn == tid || status(latest) != 'inProgress') &&
        paintedRevision == revision &&
        existing != null &&
        jsonEncode(existing) == jsonEncode(latest)) {
      return;
    }
    if ((_terminal.contains((key, tid)) || tid == _closed[key]) &&
        status(latest) == 'inProgress') {
      return;
    }
    turns = {
      for (final t in [...turns, ...incoming]) t['id']: t,
    }.values.toList();
    if (turn == null || turn == tid) {
      paintedRevision = painted ? revision : null;
      if (status(latest) == 'inProgress') {
        _begin(key, tid);
      } else if (status(latest) != null || latest['error'] != null) {
        if (turn != null ||
            !running.contains(key) && !_terminal.contains((key, tid))) {
          _end(key, latest);
        }
      }
    }
    emit();
  }

  Future<void> send(
    String raw, {
    List<String> images = const [],
    List<String> files = const [],
  }) async {
    _checkWritable();
    final hasAttachments = images.isNotEmpty || files.isNotEmpty;
    if (images.length + files.length > 8 ||
        [...images, ...files].any((p) => p.trim().isEmpty)) {
      throw StateError('附件无效或超过 8 个');
    }
    if (hasAttachments && raw.trim() == '/compact') {
      throw StateError('压缩会话不能同时发送附件');
    }
    // File references are for the host only. Image bytes are resolved by Codex
    // from a separately validated localImage, never from the user's text.
    final text = [
      if (raw.trim().isNotEmpty) raw.trim(),
      for (final path in files) 'Attached file: ${jsonEncode(path)}',
    ].join('\n');
    if (text.isEmpty && images.isEmpty) return;
    if (sending || loading || offline || compacting) {
      if (hasAttachments) throw StateError('当前暂时无法发送附件');
      return;
    }
    if (_changingAccess) throw StateError('正在切换审批方式');
    if (text == '/compact') {
      if (id == null || turn != null) throw StateError('请选择已有且空闲的会话');
      await compact();
      return;
    }
    final stamp = _page,
        selected = project,
        cwd =
            current?['cwd'] ??
            (id == null ? (project?['path'] ?? config['home']) : null),
        original =
            current?['projectId'] ?? (id == null ? (project?['id']) : null),
        version = _review,
        mode = access,
        choice = _override ? model : null,
        level = _override ? effort : null,
        active = turn;
    var key = id;
    sending = true;
    error = null;
    emit();
    final input = [
      if (text.isNotEmpty) {'type': 'text', 'text': text},
      for (final path in images) {'type': 'localImage', 'path': path},
    ];
    try {
      if (active != null) {
        if (!ownsTurn) throw StateError('当前轮不属于此服务，只能查看');
        await api.call('turn/steer', {
          'threadId': key,
          'expectedTurnId': active,
          'input': input,
        });
        return;
      }
      if (running.contains(key) || pending.isNotEmpty) {
        throw StateError('当前任务尚未结束');
      }
      final result = key == null
          ? await api.call('thread/start', {
              'cwd': cwd,
              'selectedProjectId': selected?['id'],
              'accessMode': mode,
              'model': ?choice,
              'confirmedFullAccess': mode == 'full-access',
            })
          : await api.call('thread/resume', {
              'threadId': key,
              'accessMode': mode,
            });
      if (stamp != _page ||
          mode != access ||
          version != _review ||
          turn != null ||
          running.contains(key) ||
          pending.isNotEmpty ||
          id != key ||
          key == null && selected != project) {
        throw StateError('会话或权限已变化，未发送');
      }
      final t = result['thread'] as Obj;
      if (t['parentThreadId'] != null ||
          t['id'] is! String ||
          t['id'].isEmpty ||
          status(t) == 'active' ||
          t['archived'] == true ||
          t['archivedAt'] != null ||
          t['path']?.toString().contains('/archived_sessions/') == true ||
          cwd != null && t['cwd'] != null && cwd != t['cwd'] ||
          original != null &&
              t['projectId'] != null &&
              original != t['projectId'] ||
          key != null && t['id'] != key) {
        throw StateError('目标会话不一致，未发送');
      }
      if ((result['mode'] == 'full-access') != (mode == 'full-access') ||
          mode == 'guardian-approvals' && result['reviewer'] != 'auto_review' ||
          mode != 'guardian-approvals' &&
              result['reviewer'] != null &&
              result['reviewer'] != 'user') {
        throw StateError('权限不一致，未发送');
      }
      if (key == null) {
        current = {
          if (selected?['id'] != null && group(t) == null)
            'sidebarProject': selected,
          ...t,
        };
        key = id!;
        threads = [current!, ...threads.where((x) => x['id'] != key)];
      }
      _nativeModel(t);
      _nativeModel(result);
      final sent = await api.call('turn/start', {
        'threadId': key,
        'accessMode': mode,
        'input': input,
        'model': ?choice,
        'effort': ?level,
      });
      final reply = sent['turn'];
      final tid = reply?['id'];
      if (reply is! Obj ||
          tid is! String ||
          tid.isEmpty ||
          reply['threadId'] != null && reply['threadId'] != key) {
        throw StateError('未收到有效任务编号，请刷新核对');
      }
      if (stamp == _page &&
          _closed[key] != tid &&
          !_terminal.contains((key, tid)) &&
          (turn == null || turn == tid)) {
        if (['completed', 'failed', 'interrupted'].contains(status(reply))) {
          _end(key, reply);
          turns = [...turns.where((t) => t['id'] != tid), reply];
        } else {
          _writer = tid;
          if (turn == null) _begin(key, tid, confirmed: false);
        }
        _revision++;
        _schedulePoll();
      }
    } finally {
      if (stamp == _page) {
        sending = false;
        emit();
      }
    }
  }

  Future<void> stop() async {
    _checkWritable();
    if ((ownsTurn || turn != null && turn == _compactTurn) &&
        id != null &&
        !offline) {
      await api.call('turn/interrupt', {'threadId': id, 'turnId': turn});
    }
  }

  Timer? _compactTimer;
  String? _compactTurn;
  bool _sawCompact = false;
  void _dropCompact() {
    _compactTimer?.cancel();
    _compactTurn = null;
    compacting = _sawCompact = false;
  }

  Future<void> compact() async {
    _checkWritable();
    if (id == null ||
        turn != null ||
        compacting ||
        sending ||
        loading ||
        _changingAccess ||
        pending.isNotEmpty ||
        running.contains(id)) {
      throw StateError('请选择已有且空闲的会话');
    }
    final stamp = _page;
    compacting = true;
    error = null;
    emit();
    try {
      await api.call('thread/compact/start', {'threadId': id});
      if (stamp != _page || !compacting || _compactTurn != null) return;
      _schedulePoll();
      _compactTimer = Timer(const Duration(seconds: 30), () {
        _dropCompact();
        error = '未收到压缩状态，请检查对话';
        emit();
      });
    } catch (_) {
      if (stamp == _page && _compactTurn == null) {
        _dropCompact();
        emit();
      }
      rethrow;
    }
  }

  int _review = 0;
  ({Obj thread, int version})? _pendingReview;
  bool _changingAccess = false;
  static const _modes = ['default', 'guardian-approvals', 'full-access'];
  void _restoreAccess(Obj t, int version, {bool requireLive = false}) {
    final live = t['webLiveReview'];
    final matches = turn != null && live is Obj && live['turnId'] == turn;
    if (t['id'] != id || requireLive && !matches) return;
    if (matches) _writer = turn;
    if (version != _review || _changingAccess) return;
    final mode = t['webAccessMode'];
    final reviewer = matches && live['full'] != true
        ? live['reviewer']
        : t['webReviewer'];
    access = mode == 'full-access'
        ? 'full-access'
        : reviewer == 'auto_review' ||
              reviewer == null && mode == 'guardian-approvals'
        ? 'guardian-approvals'
        : 'default';
  }

  Future<void> setAccess(String mode) async {
    _checkWritable();
    if (!_modes.contains(mode) ||
        _changingAccess ||
        sending ||
        loading ||
        compacting) {
      throw StateError('当前无法更改审批方式');
    }
    final stamp = _page, key = id, active = turn, full = mode == 'full-access';
    final reviewer = mode == 'guardian-approvals' ? 'auto_review' : 'user';
    if (key != null && !full && active != null && !ownsTurn) {
      throw StateError('当前轮不属于此服务');
    }
    _changingAccess = true;
    _review++;
    try {
      if (key != null) {
        final r = full
            ? await api.call('host/access/confirm', {
                'threadId': key,
                'confirmed': true,
              })
            : await api.call('host/reviewer/set', {
                'threadId': key,
                'turnId': active,
                'reviewer': reviewer,
              });
        if (stamp != _page || key != id) return;
        final valid = full
            ? r['mode'] == mode && ['saved', 'deferred'].contains(r['status'])
            : r['reviewer'] == reviewer &&
                  r['turnId'] == active &&
                  (active == null
                          ? ['saved']
                          : ['applied', 'appliedUnsaved', 'deferred'])
                      .contains(r['status']);
        if (!valid || r['threadId'] != key) throw StateError('未确认切换，请重新打开会话核对');
        if (r['status'] == 'appliedUnsaved') error = '本轮已切换，但未保存';
        if (r['status'] == 'deferred') error = '权限将在下一轮生效';
      }
      access = mode;
    } finally {
      if (stamp == _page) {
        _changingAccess = false;
        emit();
      }
    }
  }

  void _event(Obj event) {
    final kind = event['type'];
    if (kind == 'offline') {
      offline = true;
      _connection++;
      _page++;
      _index++;
      _search.updateAll((_, n) => n + 1);
      _poll?.cancel();
      _sidebar?.cancel();
      _writer = turn = retry = paintedRevision = null;
      _pendingReview = null;
      _dropCompact();
      _active.clear();
      pending = [];
      loading = sending = started = compacting = _changingAccess = false;
      emit();
      _schedule();
      return;
    }
    if (offline || _disposed) return;
    if (kind == 'host/access/changed' || kind == 'host/reviewer/changed') {
      if (id == null || event['threadId'] != id || _changingAccess) return;
      if (kind == 'host/access/changed' && _modes.contains(event['mode'])) {
        access = event['mode'];
      } else if (kind == 'host/reviewer/changed' &&
          ['auto_review', 'user'].contains(event['reviewer'])) {
        access = event['reviewer'] == 'auto_review'
            ? 'guardian-approvals'
            : 'default';
      } else {
        return;
      }
      _review++;
      emit();
      return;
    }
    final p = event['payload']?['params'];
    if (p is! Obj) return;
    final data = event['payload'] as Obj;
    final key = p['threadId'], method = data['method'];
    if (method == 'thread/started' && p['thread'] is Obj) {
      final row = p['thread'] as Obj;
      if (row['parentThreadId'] != null) {
        if (row['parentThreadId'] == id) unawaited(guard(loadAgents));
        return;
      }
      if (row['id'] is! String ||
          row['archived'] == true ||
          row['ephemeral'] == true) {
        return;
      }
      final old = threads.where((t) => t['id'] == row['id']).firstOrNull;
      threads = [
        <String, dynamic>{...?old, ...row},
        ...threads.where((t) => t['id'] != row['id']),
      ];
      emit();
      return;
    }
    if (method == 'thread/name/updated' &&
        key is String &&
        p['name'] is String) {
      threads = [
        for (final t in threads)
          if (t['id'] == key) {...t, 'name': p['name']} else t,
      ];
      if (key == id) current = {...current!, 'name': p['name']};
      emit();
      return;
    }
    if (kind == 'codex/request') {
      if (key != null &&
          key == id &&
          !archived &&
          (p['turnId'] == null ||
              (turn == null || turn == p['turnId']) &&
                  !_terminal.contains((key, p['turnId'])))) {
        _approvalRequest++;
        pending = [...pending.where((v) => v['id'] != data['id']), data];
        emit();
      }
      return;
    }
    if (method == 'serverRequest/resolved') {
      if (key != null && key != id) return;
      _approvalRequest++;
      pending = pending.where((v) => v['id'] != p['requestId']).toList();
      emit();
      return;
    }
    if (method == 'thread/readState/changed' && p['readState'] is Obj) {
      if (key is String) _receipt(key, p['readState'], _clock);
      emit();
      return;
    }
    if (key is! String) return;
    if (method == 'thread/closed' || method == 'thread/status/changed') {
      final state = method == 'thread/closed'
          ? {'type': 'notLoaded'}
          : p['status'];
      _outcomeClock[key] = ++_clock;
      final updated = <String, dynamic>{'id': key, 'status': state};
      if (status(updated) != 'active') {
        _clearActive(key);
        if (key == id) {
          _revision++;
          if (method == 'thread/closed') _dropCompact();
        }
      }
      _summary(updated, _clock);
      threads = [
        for (final t in threads)
          if (t['id'] == key) {...t, 'status': state} else t,
      ];
      if (key == id) {
        current = {...current!, 'status': state};
        _schedulePoll();
      }
      emit();
      return;
    }
    final t = p['turn'];
    final active = _active[key];
    final tid = t?['id'] ?? p['turnId'] ?? (method == 'error' ? active : null);
    if (tid is! String ||
        _terminal.contains((key, tid)) ||
        (active != null && active != tid)) {
      return;
    }
    if (key == id &&
        turns.any(
          (v) =>
              v['id'] == tid &&
              (v != turns.last ||
                  ['completed', 'failed', 'interrupted'].contains(status(v))),
        )) {
      return;
    }
    if (_closed[key] == tid &&
        method != 'turn/completed' &&
        method != 'error') {
      return;
    }
    Obj? update = t is Obj ? t : null;
    if (method == 'error') {
      if (p['willRetry'] == true) {
        if (key == id && turn == tid) {
          retry = '正在重试…';
          emit();
        }
        return;
      }
      final detail = p['error'] ?? p['message'] ?? '执行失败';
      if (key == id) {
        error = detail is Obj ? detail['message'] ?? '执行失败' : '$detail';
      }
      update = {'id': tid, 'status': 'failed', 'error': detail};
    }
    if (method == 'turn/started') {
      _begin(key, tid);
      if (key == id) _schedulePoll();
    } else if (method == 'turn/completed' || method == 'error') {
      _end(key, update ?? {'id': tid});
      if (key == id) unawaited(guard(loadAgents));
    } else if (![
      'item/started',
      'item/completed',
      'item/agentMessage/delta',
      ...incrementalItems,
    ].contains(method)) {
      return;
    } else if (key == id && turn == tid) {
      retry = null;
    }
    if (key != id) {
      emit();
      return;
    }
    _revision++;
    final old = turns.where((v) => v['id'] == tid).firstOrNull;
    final items = rows(old?['items']);
    final item = p['item'];
    if (_compactTurn == tid && item?['type'] == 'contextCompaction') {
      _sawCompact = true;
    }
    final itemId = item?['id'] ?? p['itemId'];
    if (itemId != null) {
      final i = items.indexWhere((v) => v['id'] == itemId);
      final Obj next = incrementalItems.contains(method)
          ? liveItem(
              method as String,
              p,
              i < 0 ? null : items[i],
              itemId.toString(),
            )
          : item ??
                {
                  'id': itemId,
                  'type': 'agentMessage',
                  'text':
                      '${i < 0 ? '' : items[i]['text'] ?? ''}${p['delta'] ?? ''}',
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
      ...?update,
      'items': rows(update?['items']).isEmpty ? items : update!['items'],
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
    if (!offline || api is! Bridge || _disposed || _connecting) return;
    final connection = _connection;
    _connecting = true;
    _retry?.cancel();
    try {
      await (api as Bridge).reconnect();
      if (_disposed || connection != _connection) return;
      _attempt = 0;
      offline = false;
      error = null;
      emit();
      await guard(sync);
    } catch (e) {
      if (_disposed || connection != _connection) return;
      _attempt++;
      error = '连接中断，正在重连。若登录过期请重新连接。';
      emit();
      _schedule();
    } finally {
      _connecting = false;
      if (offline && connection != _connection) _schedule();
    }
  }

  int _metadata = 0;
  Future<void> sync() async {
    if (offline || _disposed) return;
    final stamp = _page;
    await load();
    final key = id;
    if (stamp != _page || key == null) return;
    final since = _clock,
        version = _review,
        rev = _revision,
        request = ++_metadata;
    _pendingReview = null;
    final info = await api.call('thread/read', {
      'threadId': key,
      'includeTurns': false,
    });
    if (stamp != _page || request != _metadata) return;
    final t = info['thread'];
    if (t is! Obj || t['id'] != key || t['parentThreadId'] != null) {
      throw StateError('会话不匹配');
    }
    _receipt(key, info['readState'], since);
    if (rev == _revision) {
      current = {...current!, ...t};
      _nativeModel(t);
      if (status(t) == 'active') running.add(key);
      if (t.containsKey('webLiveReview') &&
          t['webLiveReview']?['turnId'] != turn) {
        _writer = null;
      }
      if (['idle', 'notLoaded'].contains(status(t))) {
        _clearActive(key);
      }
    }
    await refresh();
    if (stamp != _page || request != _metadata) return;
    // History may lag the stream. Let the next confirmed turn consume this
    // review once, subject to the same thread, turn and reviewer checks.
    final live = t['webLiveReview'];
    if (turn == null &&
        rev != _revision &&
        (_outcomeClock[key] ?? 0) <= since &&
        live is Obj &&
        live['turnId'] is String &&
        live['turnId'] == turns.lastOrNull?['id']) {
      _pendingReview = (thread: t, version: version);
    }
    _restoreAccess(t, version, requireLive: rev != _revision);
    emit();
    await Future.wait([loadPending(), loadAgents()]);
  }
}
