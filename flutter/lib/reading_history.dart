import 'dart:async';
import 'dart:convert';
import 'bridge.dart';
import 'upload_reference.dart';

/// A reading copy, not a second session: no approvals, permissions, live status,
/// tool payloads, attachments, links to local resources, or read receipts.
class ReadingHistory {
  ReadingHistory({
    required this.read,
    required this.write,
    required this.remove,
    this.onClose,
  });
  final Future<Obj?> Function(String) read;
  final Future<void> Function(String, Obj) write;
  final Future<void> Function(String) remove;
  final void Function()? onClose;
  final _hot = <String, Obj>{};
  final _dirty = <String, Obj>{};
  final _epoch = <String, int>{};
  bool _closed = false;
  Timer? _timer;
  Future<void> _tail = Future.value();
  static Obj _summary(Obj row) => {
    for (final k in const [
      'id',
      'name',
      'preview',
      'projectId',
      'updatedAt',
      'recencyAt',
      'projectless',
      'archived',
    ])
      if (row[k] is String || row[k] is bool || row[k] is num) k: row[k],
    if (row['sidebarProject'] is Obj)
      'sidebarProject': {
        for (final k in ['name', 'id'])
          if (row['sidebarProject'][k] is String) k: row['sidebarProject'][k],
      },
  };
  static String _visibleText(String text) => text.contains('Attached file: ')
      ? text
            .split('\n')
            .map((line) {
              final ref = uploadReference(line);
              return ref == null ? line : '📎 ${ref.name}';
            })
            .join('\n')
      : text;
  static Obj? _safeItem(Obj item) {
    final id = item['id'];
    final type = item['type'];
    if (type == 'agentMessage' && item['text'] is String) {
      return {'type': type, if (id is String) 'id': id, 'text': item['text']};
    }
    if (type != 'userMessage' || item['content'] is! List) return null;
    final parts = <Obj>[
      for (final p in (item['content'] as List).whereType<Obj>())
        if (p['type'] == 'text' && p['text'] is String)
          {'type': 'text', 'text': _visibleText(p['text'])}
        else if (p['type'] == 'localImage' || p['type'] == 'image')
          {'type': 'text', 'text': '[图片]'},
    ];
    return parts.isEmpty
        ? null
        : {'type': type, if (id is String) 'id': id, 'content': parts};
  }

  List<Obj> _library = [];
  void saveIndex(List<Obj> rows, {bool partial = false}) {
    if (partial) {
      final ids = rows.map((r) => r['id']).toSet();
      rows = [...rows, ..._library.where((t) => !ids.contains(t['id']))];
    }
    final list = rows
        .where(
          (r) =>
              r['id'] is String &&
              r['parentThreadId'] == null &&
              r['archived'] != true,
        )
        .take(500)
        .map(_summary)
        .toList();
    _library = list;
    _stage('index', {'threads': list});
  }

  void saveThread(String id, List<Obj> turns) {
    var budget = 1450000;
    final out = <Obj>[];
    for (final t in turns.reversed.take(120)) {
      if (t['id'] is! String || t['items'] is! List) continue;
      final items = (t['items'] as List)
          .whereType<Obj>()
          .map(_safeItem)
          .whereType<Obj>()
          .toList();
      if (items.isEmpty) continue;
      final turn = <String, dynamic>{'id': t['id'], 'items': items};
      budget -= utf8.encode(jsonEncode(turn)).length;
      if (budget < 0) break;
      out.add(turn);
    }
    _stage('thread:$id', {'id': id, 'turns': out.reversed.toList()});
  }

  void _remember(String key, Obj data) {
    _hot.remove(key);
    _hot[key] = data;
    if (_hot.length > 7) _hot.remove(_hot.keys.first);
  }

  void _stage(String key, Obj data) {
    if (_closed) return;
    _epoch[key] = (_epoch[key] ?? 0) + 1;
    _remember(key, data);
    _dirty[key] = data;
    if (_dirty.length >= 6) {
      unawaited(flush());
      return;
    }
    _timer ??= Timer(const Duration(milliseconds: 400), flush);
  }

  Future<Obj?> _get(String key) async {
    if (_closed) return null;
    final hot = _hot[key];
    if (hot != null) return hot;
    final before = _epoch[key];
    try {
      final value = await read(key);
      if (_closed || _epoch[key] != before) return _hot[key];
      if (value != null) _remember(key, value);
      return value;
    } catch (_) {
      return null;
    }
  }

  Future<List<Obj>> library() async {
    final data = (await _get('index'))?['threads'];
    return _library = data is List
        ? data
              .whereType<Obj>()
              .where((r) => r['id'] is String)
              .map(_summary)
              .toList()
        : [];
  }

  Future<List<Obj>> thread(String id) async {
    final data = await _get('thread:$id');
    if (data?['id'] != id || data?['turns'] is! List) return [];
    return (data!['turns'] as List)
        .whereType<Obj>()
        .where((t) => t['id'] is String && t['items'] is List)
        .toList();
  }

  Future<void> evict(String id) {
    final key = 'thread:$id';
    _library = _library.where((t) => t['id'] != id).toList();
    _epoch[key] = (_epoch[key] ?? 0) + 1;
    _dirty.remove(key);
    _hot.remove(key);
    return _tail = _tail.then((_) => remove(key)).catchError((Object _) {});
  }

  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    if (_dirty.isEmpty) return _tail;
    final batch = Map.of(_dirty);
    _dirty.clear();
    return _tail = _tail.then((_) async {
      for (final e in batch.entries) {
        try {
          await write(e.key, e.value);
        } catch (_) {
          /* Optional local copy. */
        }
      }
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _hot.clear();
    unawaited(flush().whenComplete(() => onClose?.call()));
  }
}
