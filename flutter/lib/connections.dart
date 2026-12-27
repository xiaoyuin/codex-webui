import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'access.dart' show sessionKey;
import 'bridge.dart';
import 'history_cache.dart';

abstract interface class Vault {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class DeviceVault implements Vault {
  const DeviceVault();
  static const _storage = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// One single-user WebUI account per canonical origin. Cookie and password
/// slots deliberately never use display labels or server-provided account IDs.
class Connections {
  Connections(this.prefs, this.vault);
  final SharedPreferences prefs;
  final Vault vault;
  static const _list = 'connections.v1', _active = 'lastOrigin';
  static Future<Connections> load() async =>
      Connections(await SharedPreferences.getInstance(), const DeviceVault());
  Uri? _parse(String? value) {
    if (value == null) return null;
    try {
      return Uri.parse(endpoint(value).origin);
    } on FormatException {
      return null;
    }
  }

  Uri? get last => _parse(prefs.getString(_active));
  List<Uri> get all => {
    ?last,
    for (final value in prefs.getStringList(_list) ?? <String>[])
      ?_parse(value),
  }.toList();
  Future<void> _setList(Iterable<Uri> values) async {
    if (!await prefs.setStringList(
      _list,
      values.map((x) => x.origin).toSet().toList(),
    )) {
      throw StateError('无法保存服务器列表');
    }
  }

  Future<void> activate(Uri site) async {
    final origin = endpoint(site.toString()).origin;
    await _setList([Uri.parse(origin), ...all]);
    if (!await prefs.setString(_active, origin)) throw StateError('无法保存默认账户');
  }

  Future<void> pause() async {
    await _setList(all);
    await prefs.remove(_active);
  }

  String _passwordKey(Uri site) => '${sessionKey(site)}.password';
  String _optIn(Uri site) => '${sessionKey(site)}.optIn';
  bool savesPassword(Uri site) =>
      site.scheme == 'https' && prefs.getBool(_optIn(site)) == true;
  Future<String?> session(Uri site) => vault.read(sessionKey(site));
  Future<void> storeSession(Uri site, String value) =>
      vault.write(sessionKey(site), value);
  Future<String?> password(Uri site) async =>
      savesPassword(site) ? await vault.read(_passwordKey(site)) : null;
  Future<void> savePassword(Uri site, String password) async {
    if (site.scheme != 'https' || password.isEmpty) return;
    await vault.write(_passwordKey(site), password);
    if (!await prefs.setBool(_optIn(site), true)) {
      await vault.delete(_passwordKey(site));
      throw StateError('无法记住密码');
    }
  }

  Future<void> clearPassword(Uri site) async {
    await prefs.remove(_optIn(site));
    await vault.delete(_passwordKey(site));
  }

  Future<void> remove(Uri site) async {
    final keep = all.where((x) => x.origin != site.origin).toList();
    if (last?.origin == site.origin) await prefs.remove(_active);
    await clearPassword(site);
    await vault.delete(sessionKey(site));
    await HistoryCache.forget(site, vault);
    for (final key in ['folded', 'thread']) {
      await prefs.remove('$key:${site.origin}');
    }
    await _setList(keep);
  }
}
