import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'bridge.dart' show Obj;
import 'connections.dart' show Vault;

const _entryLimit = 2 * 1024 * 1024;
const _originLimit = 32 * 1024 * 1024;
const _framing = 12 + 16; // AES-GCM nonce + tag in the v1 file format.

String _hash(String text) => sha256.convert(utf8.encode(text)).toString();

// Cache errors must neither interrupt the live session nor log its data.
Future<T?> _attempt<T>(Future<T?> Function() action) async {
  try {
    return await action();
  } catch (_) {
    return null;
  }
}

// Stop encoding oversized JSON without materializing its entire UTF-8 form.
class _LimitedBytes implements Sink<List<int>> {
  _LimitedBytes(this.limit);
  final int limit;
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > limit) throw const FormatException();
    bytes.add(chunk);
  }

  @override
  void close() {}
}

Future<Uint8List> _seal((Uint8List, String, Obj) args) async {
  final (key, aad, data) = args;
  final cipher = AesGcm.with256bits();
  final sink = _LimitedBytes(_entryLimit - _framing);
  JsonUtf8Encoder(null, null, 16384).startChunkedConversion(sink)
    ..add(data)
    ..close();
  final box = await cipher.encrypt(
    sink.bytes.takeBytes(),
    secretKey: SecretKey(key),
    nonce: cipher.newNonce(),
    aad: utf8.encode(aad),
  );
  return box.concatenation();
}

Future<Obj> _unseal((Uint8List, String, Uint8List) args) async {
  final (key, aad, bytes) = args;
  final cipher = AesGcm.with256bits();
  final box = SecretBox.fromConcatenation(
    bytes,
    nonceLength: cipher.nonceLength,
    macLength: cipher.macAlgorithm.macLength,
    copy: false,
  );
  final clear = await cipher.decrypt(
    box,
    secretKey: SecretKey(key),
    aad: utf8.encode(aad),
  );
  return jsonDecode(utf8.decode(clear)) as Obj;
}

// Enqueue synchronously, before any plugin, filesystem or isolate await.
// All handles for one origin in the app isolate share this FIFO.
class _Origin {
  _Origin(this.id);
  final String id;
  String get slot => 'history.v1.$id';
  final handles = <HistoryCache>{};
  int generation = 0;
  Future<void>? _tail;

  static final _active = <String, _Origin>{};
  static _Origin forSite(Uri site) {
    final id = _hash(site.origin);
    return _active.putIfAbsent(id, () => _Origin(id));
  }

  void release() {
    if (_tail == null && handles.isEmpty) _active.remove(id);
  }

  Future<T?> run<T>(Future<T?> Function() action) {
    final result = (_tail ?? Future<void>.value()).then(
      (_) => _attempt<T>(action),
    );
    _tail = result;
    return result.whenComplete(() {
      if (identical(_tail, result)) _tail = null;
      release();
    });
  }
}

/// Optional, encrypted JSON snapshots for one canonical server origin.
/// Use from the app isolate and close every handle after the last flush.
class HistoryCache {
  HistoryCache._(this._origin, this._dir, this._key);

  @visibleForTesting
  static Directory? testRoot;
  static int _pendingWrites = 0;
  static final _indexName = _hash('index');
  final _Origin _origin;
  final Directory _dir;
  final Uint8List _key;
  bool _closed = false;

  static Future<Directory> _directory(String id) async {
    final root = testRoot ?? await getApplicationCacheDirectory();
    return Directory('${root.path}/history-v1/$id');
  }

  // Only the path_provider root is trusted. Never redirect directory scans
  // or recursive deletion through a link inside it.
  static Future<void> _checkDirectory(Directory dir) async {
    if (await FileSystemEntity.isLink(dir.parent.path) ||
        await FileSystemEntity.isLink(dir.path)) {
      throw const FileSystemException();
    }
  }

  static Future<HistoryCache?> open(Uri site, Vault vault) =>
      _attempt(() async {
        final origin = _Origin.forSite(site);
        final generation = origin.generation;
        return origin.run<HistoryCache>(() async {
          if (generation != origin.generation) return null;
          final dir = await _directory(origin.id);
          final stored = await vault.read(origin.slot);
          final Uint8List key;
          if (stored == null) {
            final secret = await AesGcm.with256bits().newSecretKey();
            key = Uint8List.fromList(await secret.extractBytes());
            await vault.write(origin.slot, base64Encode(key));
          } else {
            key = base64Decode(stored);
            if (key.length != 32) return null;
          }
          await _reserve(dir, 0);
          if (generation != origin.generation) return null;
          final cache = HistoryCache._(origin, dir, key);
          origin.handles.add(cache);
          return cache;
        });
      });

  static Future<void> forget(Uri site, Vault vault) => _attempt<void>(() async {
    final origin = _Origin.forSite(site);
    origin.generation++;
    final deletion = origin.run<void>(() async {
      await _attempt<void>(() => vault.delete(origin.slot));
      final dir = await _directory(origin.id);
      await _checkDirectory(dir);
      await dir.delete(recursive: true);
    });
    for (final handle in origin.handles.toList()) {
      handle.close();
    }
    await deletion;
  });

  String _aad(String key) => '${_origin.slot}.${_hash(key)}';
  File _file(String key) => File('${_dir.path}/${_hash(key)}');
  bool _valid(String key) =>
      !_closed &&
      (key == 'index' || key.startsWith('thread:') && key.length > 7);

  Future<Obj?> read(String key) async {
    if (!_valid(key)) return null;
    return _origin.run<Obj>(() async {
      if (_closed) return null;
      await _checkDirectory(_dir);
      final file = _file(key);
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file ||
          await file.length() > _entryLimit) {
        return null;
      }
      final bytes = await file.readAsBytes();
      if (_closed || bytes.length > _entryLimit) return null;
      final data = await compute(_unseal, (_key, _aad(key), bytes));
      return _closed ? null : data;
    });
  }

  // Count the old file AND the new staging file until the atomic rename.
  // Keep the index and the previous version of the target during eviction.
  static Future<void> _reserve(
    Directory dir,
    int incoming, [
    File? target,
  ]) async {
    await _checkDirectory(dir);
    await dir.create(recursive: true);
    final targetName = target?.uri.pathSegments.last;
    var used = incoming;
    final candidates = <(File, FileStat)>[];
    await for (final file in dir.list(followLinks: false)) {
      if (file is! File) continue;
      final stat = await file.stat();
      if (file.path.endsWith('.tmp') ||
          stat.size > _entryLimit ||
          stat.size < _framing) {
        await file.delete();
        continue;
      }
      used += stat.size;
      final name = file.uri.pathSegments.last;
      if (name != targetName && name != _indexName) {
        candidates.add((file, stat));
      }
    }
    if (used <= _originLimit) return;
    candidates.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (file, stat) in candidates) {
      await file.delete();
      used -= stat.size;
      if (used <= _originLimit) return;
    }
    throw const FileSystemException();
  }

  /// Best-effort: drop excess snapshots instead of retaining an unbounded
  /// queue of object graphs. Removals and forget are never throttled.
  Future<void> write(String key, Obj data) async {
    if (!_valid(key) || _pendingWrites >= 8) return;
    _pendingWrites++;
    try {
      await _origin.run<void>(() async {
        if (_closed) return;
        final bytes = await compute(_seal, (_key, _aad(key), data));
        if (_closed || bytes.length > _entryLimit) return;
        final file = _file(key);
        await _reserve(_dir, bytes.length, file);
        if (_closed) return;
        final temp = File('${file.path}.tmp');
        await temp.create(exclusive: true);
        try {
          await temp.writeAsBytes(bytes, flush: true);
          if (!_closed) await temp.rename(file.path);
        } finally {
          if (await temp.exists()) await temp.delete();
        }
      });
    } finally {
      _pendingWrites--;
    }
  }

  Future<void> remove(String key) async {
    if (!_valid(key)) return;
    await _origin.run<void>(() async {
      await _checkDirectory(_dir);
      await _file(key).delete();
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _key.fillRange(0, _key.length, 0);
    _origin.handles.remove(this);
    _origin.release();
  }
}
