import 'dart:convert';
import 'dart:io';

import 'package:codex_webui/connections.dart';
import 'package:codex_webui/history_cache.dart';
import 'package:flutter_test/flutter_test.dart';

class _Vault implements Vault {
  final values = <String, String>{};
  bool locked = false;
  bool denyWrites = false;

  @override
  Future<String?> read(String key) async {
    if (locked) throw StateError('locked');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (denyWrites) throw StateError('denied');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (locked) throw StateError('locked');
    values.remove(key);
  }
}

void main() {
  final site = Uri.parse('https://private.example.org');
  late Directory root;
  late _Vault vault;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('history-cache-test-');
    HistoryCache.testRoot = root;
    vault = _Vault();
  });
  tearDown(() async {
    HistoryCache.testRoot = null;
    await root.delete(recursive: true);
  });
  Future<HistoryCache> open([Uri? uri]) async {
    final cache = (await HistoryCache.open(uri ?? site, vault))!;
    addTearDown(cache.close);
    return cache;
  }

  Future<List<File>> files() =>
      root.list(recursive: true).where((x) => x is File).cast<File>().toList();

  test(
    'encrypted snapshots survive reopening without exposing names or text',
    () async {
      const key = 'thread:../private-id';
      const data = {
        'body': 'secret message 你好',
        'items': [1, null, true],
      };
      final cache = await open();
      expect(await cache.read(key), isNull);
      await cache.write(key, data);
      final file = (await files()).single;
      expect(file.path, isNot(contains(site.host)));
      expect(file.path, isNot(contains('private-id')));
      expect(vault.values.keys.single, isNot(contains(site.host)));
      expect(base64Decode(vault.values.values.single), hasLength(32));
      final first = await file.readAsBytes();
      expect(latin1.decode(first), isNot(contains('secret message')));
      await cache.write(key, data);
      expect(
        (await file.readAsBytes()).take(12),
        isNot(orderedEquals(first.take(12))),
      );
      cache.close();
      final reopened = await open(
        Uri.parse('https://PRIVATE.example.org:443/'),
      );
      expect(await reopened.read(key), data);
    },
  );

  test(
    'swapped, damaged and truncated files are misses, failed writes are harmless',
    () async {
      final cache = await open();
      await cache.write('index', {'a': 1});
      final file = (await files()).single;
      final bytes = await file.readAsBytes();
      await cache.write('thread:2', {'b': 2});
      final other = (await files()).singleWhere((x) => x.path != file.path);
      await other.writeAsBytes(bytes);
      expect(await cache.read('thread:2'), isNull);
      bytes.last ^= 1;
      await file.writeAsBytes(bytes);
      expect(await cache.read('index'), isNull);
      await file.writeAsBytes([0]);
      expect(await cache.read('index'), isNull);
      await cache.write('index', {'x': double.nan});
      await cache.write('index', {'a': 3});
      expect(await cache.read('index'), {'a': 3});
    },
  );

  test(
    'unavailable or invalid vault key disables storage without fallback',
    () async {
      vault.denyWrites = true;
      expect(await HistoryCache.open(site, vault), isNull);
      vault.denyWrites = false;
      final cache = await open();
      await cache.write('index', {'a': 1});
      cache.close();
      vault.locked = true;
      expect(await HistoryCache.open(site, vault), isNull);
      vault.locked = false;
      vault.values[vault.values.keys.single] = 'AQID';
      expect(await HistoryCache.open(site, vault), isNull);
      expect(vault.values.values.single, 'AQID');
      vault.values.clear();
      expect(await (await open()).read('index'), isNull);
    },
  );

  test(
    'closed handles and unsupported keys cannot read or overwrite data',
    () async {
      final cache = await open();
      await cache.write('other', {'bad': 0});
      await cache.write('thread:', {'bad': 0});
      expect(await files(), isEmpty);
      await cache.write('index', {'a': 1});
      cache.close();
      expect(await cache.read('index'), isNull);
      await cache.write('index', {'a': 2});
      expect(await (await open()).read('index'), {'a': 1});
    },
  );

  test(
    'simultaneous opens share a key; remove follows all prior writes',
    () async {
      final pair = await Future.wait([open(), open()]);
      final a = pair.first, b = pair.last;
      await a.write('index', {'a': 1});
      expect(await b.read('index'), {'a': 1});
      await Future.wait([
        a.write('thread:1', {'old': 'x' * 65536}),
        b.write('thread:1', {'old': 2}),
        a.remove('thread:1'),
      ]);
      expect(await b.read('thread:1'), isNull);
      expect(await b.read('index'), {'a': 1});
      await b.write('thread:1', {'new': true});
      expect(await a.read('thread:1'), {'new': true});
    },
  );

  test(
    'forget revokes in-flight opens and old handles but not sibling origins',
    () async {
      final sibling = await open(site.replace(port: 8443));
      final a = await open();
      expect(vault.values.values.toSet(), hasLength(2));
      await sibling.write('index', {'keep': true});
      final opening = HistoryCache.open(site, vault);
      final writing = a.write('index', {'old': true});
      final forgetting = HistoryCache.forget(site, vault);
      final fresh = await open();
      await Future.wait([writing, forgetting]);
      final stale = await opening;
      await stale?.write('thread:2', {'old': true});
      stale?.close();
      await a.write('thread:1', {'old': true});
      expect(await fresh.read('index'), isNull);
      expect(await files(), hasLength(1));
      await fresh.write('index', {'new': true});
      await a.remove('index');
      expect(await fresh.read('index'), {'new': true});
      await HistoryCache.forget(site, vault);
      expect(vault.values, hasLength(1));
      expect(await sibling.read('index'), {'keep': true});
      expect(await files(), hasLength(1));
    },
  );

  test('forget removes disk files even if vault deletion fails', () async {
    final cache = await open();
    await cache.write('index', {'a': 1});
    vault.locked = true;
    await HistoryCache.forget(site, vault);
    await cache.write('index', {'b': 2});
    expect(await files(), isEmpty);
  });

  test(
    'entry bound includes GCM framing and oversized input never replaces good data',
    () async {
      final cache = await open();
      await cache.write('index', {'ok': true});
      await cache.write('index', {'x': 'x' * (2 * 1024 * 1024 - 8)});
      expect(await cache.read('index'), {'ok': true});
      await cache.write('thread:1', {'x': '好' * 750000});
      expect(await files(), hasLength(1));
    },
  );

  test(
    'recovery cleans interrupted writes and reserves space before replacement',
    () async {
      const mib = 1024 * 1024;
      final cache = await open();
      await cache.write('index', {'ok': true});
      final dir = (await files()).single.parent;
      cache.close();
      Future<File> sparse(String name, int size) async {
        final file = File('${dir.path}/$name');
        final handle = await file.open(mode: FileMode.write);
        await handle.truncate(size);
        await handle.close();
        return file;
      }

      final orphan = await sparse('interrupted.tmp', mib);
      final oversized = await sparse('f' * 64, 2 * mib + 1);
      final old = await sparse('0' * 64, 2 * mib);
      await old.setLastModified(DateTime.utc(2001));
      for (var i = 1; i < 16; i++) {
        await sparse(i.toString().padLeft(64, '0'), 2 * mib);
      }
      final reopened = await open();
      expect(await orphan.exists(), isFalse);
      expect(await oversized.exists(), isFalse);
      expect(await old.exists(), isFalse);
      expect(await reopened.read('index'), {'ok': true});
      await reopened.write('thread:1', {'data': 'x' * mib});
      await reopened.write('thread:1', {'data': 'y' * mib});
      expect((await reopened.read('thread:1'))?['data'], 'y' * mib);
      final sizes = await Future.wait(
        (await files()).map((file) => file.length()),
      );
      expect(sizes.reduce((a, b) => a + b), lessThanOrEqualTo(32 * mib));
      expect(sizes.where((size) => size == 2 * mib), hasLength(14));
      expect(await reopened.read('index'), {'ok': true});
      expect(
        await dir.list().where((x) => x.path.endsWith('.tmp')).isEmpty,
        isTrue,
      );
    },
  );

  test(
    'bursts are bounded across handles; queue recovers after draining',
    () async {
      final pair = await Future.wait([open(), open()]);
      await Future.wait([
        for (var i = 0; i < 24; i++) pair[i % 2].write('thread:$i', {'i': i}),
      ]);
      expect(await files(), hasLength(8));
      await pair.first.write('index', {'ok': true});
      expect(await pair.last.read('index'), {'ok': true});
    },
  );

  test(
    'origin is authenticated even if two vault slots contain the same key',
    () async {
      final first = await open();
      await first.write('index', {'private': true});
      final source = (await files()).single;
      final key = vault.values.values.single;
      final second = site.replace(port: 9443);
      (await open(second)).close();
      vault.values.updateAll((_, _) => key);
      final other = await open(second);
      await other.write('index', {'other': true});
      final target = (await files()).singleWhere((x) => x.path != source.path);
      await source.copy(target.path);
      expect(await other.read('index'), isNull);
    },
  );

  test(
    'missing cache directory recovers; failed publish cleans staging file',
    () async {
      final cache = await open();
      await cache.write('index', {'v': 1});
      final file = (await files()).single;
      await file.parent.delete(recursive: true);
      expect(await cache.read('index'), isNull);
      await cache.write('index', {'v': 2});
      expect(await cache.read('index'), {'v': 2});
      await file.delete();
      await Directory(file.path).create();
      await cache.write('index', {'v': 3});
      expect(await files(), isEmpty);
    },
  );

  test(
    'a linked cache directory is never used for cleanup or writes',
    () async {
      final cache = await open();
      await cache.write('index', {'v': 1});
      final dir = (await files()).single.parent;
      final outside = await root.createTemp('unrelated-');
      final keep = await File('${outside.path}/unrelated.tmp').create();
      await dir.delete(recursive: true);
      await Link(dir.path).create(outside.path);
      await cache.write('index', {'v': 2});
      expect(await keep.exists(), isTrue);
      expect(await outside.list().length, 1);
      expect(await HistoryCache.open(site, vault), isNull);
      await HistoryCache.forget(site, vault);
      expect(await keep.exists(), isTrue);
    },
    skip: Platform.isWindows,
  );
}
