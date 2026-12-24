import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'bridge.dart';

class CompletionFilter {
  final Set<String> _seen = {};
  bool accept(Obj turn, {required bool enabled, required bool foreground}) {
    final id = turn['id'];
    if (id is! String ||
        turn['status'] != 'completed' ||
        turn['error'] != null ||
        !_seen.add(id)) {
      return false;
    }
    if (_seen.length > 512) _seen.remove(_seen.first);
    return enabled && !foreground;
  }
}

class CompletionAlerts {
  final _filter = CompletionFilter();
  final _plugin = FlutterLocalNotificationsPlugin();
  Future<bool>? _initializing;
  Future<bool> init() async {
    const apple = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestSoundPermission: false,
      requestBadgePermission: false,
    );
    try {
      return await _plugin.initialize(
            settings: const InitializationSettings(
              iOS: apple,
              macOS: apple,
              android: AndroidInitializationSettings('@mipmap/ic_launcher'),
              windows: WindowsInitializationSettings(
                appName: 'Codex WebUI',
                appUserModelId: 'dev.codexwebui.client',
                guid: '9D9A25BB-77CB-406D-8609-3F7707ADF290',
              ),
            ),
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> enable() async {
    if (!await (_initializing ??= init())) return;
    try {
      await _plugin
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >()
          ?.requestPermissions(alert: true, sound: true);
      await _plugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >()
          ?.requestPermissions(alert: true, sound: true);
      await _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
    } catch (_) {
      /* Optional OS permission, not a connection prerequisite. */
    }
  }

  Future<void> completed(
    Obj turn, {
    required bool enabled,
    required String name,
  }) async {
    if (!_filter.accept(
      turn,
      enabled: enabled,
      foreground:
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
    )) {
      return;
    }
    if (!await (_initializing ??= init())) return;
    try {
      await _plugin.show(
        id: turn['id'].hashCode & 0x7fffffff,
        title: '任务已完成',
        body: name,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails('turns', '任务完成'),
          iOS: DarwinNotificationDetails(),
          macOS: DarwinNotificationDetails(),
        ),
      );
    } catch (_) {
      /* Notifications are best effort. */
    }
  }
}
