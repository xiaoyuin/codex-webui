import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'bridge.dart';
import 'session.dart';
import 'transcript.dart' show Transcript;

part 'preferences/account.dart';
part 'preferences/archive.dart';
part 'preferences/settings.dart';

/// Load once after WidgetsFlutterBinding.ensureInitialized(). Listen above
/// MaterialApp for themeMode/language and pass the same instance to the
/// composer (fontSize in logical px, submitOnEnter, showFullAccess) and the
/// task completion handler (notifications). No account data is persisted.
class Preferences extends ChangeNotifier with WidgetsBindingObserver {
  Preferences._(this._storage) {
    if (usesSystemLanguage) WidgetsBinding.instance.addObserver(this);
  }

  final SharedPreferences _storage;
  static const _prefix = 'codex.ui.';
  static Future<Preferences> load() async =>
      Preferences._(await SharedPreferences.getInstance());

  Object? _read(String key) => _storage.get('$_prefix$key');
  bool get usesSystemLanguage =>
      !const ['zh', 'en'].contains(_read('language'));
  String get language => usesSystemLanguage
      ? (WidgetsBinding.instance.platformDispatcher.locale.languageCode == 'zh'
            ? 'zh'
            : 'en')
      : _read('language') as String;
  ThemeMode get themeMode =>
      ThemeMode.values
          .where((mode) => mode.name == _read('theme'))
          .firstOrNull ??
      ThemeMode.system;
  double get fontSize {
    final value = _read('fontSize');
    return value is num && value.isFinite ? value.clamp(12, 24).toDouble() : 15;
  }

  static const _detailLevels = {'compact', 'standard', 'detailed'};
  String get conversationDetail {
    final saved = _read('conversationDetail');
    return saved is String && _detailLevels.contains(saved)
        ? saved
        : 'standard';
  }

  Future<void> setConversationDetail(String level) {
    if (!_detailLevels.contains(level)) {
      throw ArgumentError.value(level, 'conversationDetail');
    }
    return _set('conversationDetail', level);
  }

  bool get notifications => _read('notifications') != false;
  bool get submitOnEnter => _read('submitOnEnter') != false;
  bool get showFullAccess => _read('showFullAccess') != false;

  @override
  void didChangeLocales(List<Locale>? locales) {
    if (usesSystemLanguage) notifyListeners();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _set(String key, Object value) async {
    if (_read(key) == value) return;
    final name = '$_prefix$key';
    final written = switch (value) {
      bool v => _storage.setBool(name, v),
      double v => _storage.setDouble(name, v),
      String v => _storage.setString(name, v),
      _ => throw ArgumentError.value(value),
    };
    // SharedPreferences updates its cache synchronously, before the disk write.
    notifyListeners();
    if (!await written) throw StateError('Failed to save preference: $key');
  }

  /// 'system' follows the platform; [language] always resolves to zh or en.
  Future<void> setLanguage(String value) {
    if (!const ['zh', 'en', 'system'].contains(value)) {
      throw ArgumentError.value(value, 'language');
    }
    if (usesSystemLanguage && value != 'system') {
      WidgetsBinding.instance.removeObserver(this);
    } else if (!usesSystemLanguage && value == 'system') {
      WidgetsBinding.instance.addObserver(this);
    }
    return _set('language', value);
  }

  Future<void> setThemeMode(ThemeMode value) => _set('theme', value.name);
  Future<void> setFontSize(double value) =>
      _set('fontSize', value.isFinite ? value.clamp(12.0, 24.0) : 15.0);
  Future<void> setNotifications(bool value) => _set('notifications', value);
  Future<void> setSubmitOnEnter(bool value) => _set('submitOnEnter', value);

  /// Visibility only. Selecting full access still requires confirmation.
  Future<void> setShowFullAccess(bool value) => _set('showFullAccess', value);
}
