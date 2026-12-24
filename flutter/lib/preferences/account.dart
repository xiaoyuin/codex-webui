part of '../preferences.dart';

typedef _Translate = String Function(String zh, String en);

String? _nonempty(dynamic value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

/// One in-memory identity per live session, shared by the drawer and settings.
/// Neither the profile nor the image is written to SharedPreferences.
class _Account extends ChangeNotifier with WidgetsBindingObserver {
  static final _active = Expando<_Account>();
  static _Account acquire(Session session) {
    final account = _active[session] ??= _Account(session);
    account.users++;
    return account;
  }

  _Account(this.session) : offline = session.offline {
    WidgetsBinding.instance.addObserver(this);
    subscription = session.api.events.listen(_event);
    session.addListener(_connection);
    unawaited(reload());
  }
  final Session session;
  late final StreamSubscription<Obj> subscription;
  int users = 0, generation = 0, usageGeneration = 0;
  Timer? timer;
  bool offline,
      busy = false,
      loadingLimits = false,
      loggingOut = false,
      unavailable = false;
  Obj identity = {}, limits = {};
  Uint8List? avatar;
  bool get chatGPT => identity['type'] == 'chatgpt';

  void release() {
    if (--users > 0) return;
    _active[session] = null;
    generation++;
    usageGeneration++;
    timer?.cancel();
    subscription.cancel();
    WidgetsBinding.instance.removeObserver(this);
    session.removeListener(_connection);
    dispose();
  }

  void _connection() {
    if (offline == session.offline) return;
    offline = session.offline;
    unawaited(reload());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && chatGPT) _scheduleLimits();
  }

  void _scheduleLimits() {
    timer?.cancel();
    timer = Timer(const Duration(milliseconds: 500), _loadLimits);
  }

  void _event(Obj event) {
    final data = event['payload'];
    if (event['type'] != 'codex/notification' || data is! Obj) return;
    if (data['method'] == 'account/updated') {
      unawaited(reload(refresh: true));
    } else if (data['method'] == 'account/rateLimits/updated' && chatGPT) {
      final id = data['params']?['rateLimits']?['limitId'];
      if (id != null && id != 'codex') return;
      _scheduleLimits();
    }
  }

  Future<void> reload({bool refresh = false}) async {
    final stamp = ++generation;
    usageGeneration++;
    timer?.cancel();
    avatar = null;
    identity = {};
    limits = {};
    loadingLimits = false;
    final api = session.api;
    unavailable = offline || api is! WebApi;
    busy = !unavailable;
    notifyListeners();
    if (unavailable) return;
    try {
      final web = api as WebApi;
      final result = await web.getJson('/api/account', {
        if (refresh) 'refresh': '1',
      });
      if (stamp != generation) return;
      identity = result;
      if (chatGPT) {
        unawaited(_loadLimits());
        if (result['avatarUrl'] == '/api/account/avatar') {
          unawaited(_image(web, stamp));
        }
      }
    } catch (_) {
      if (stamp == generation) unavailable = true;
    } finally {
      if (stamp == generation) {
        busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> _image(WebApi api, int stamp) async {
    try {
      final bytes = await api.download('/api/account/avatar', const {});
      if (stamp != generation || bytes.isEmpty) return;
      avatar = bytes;
      notifyListeners();
    } catch (_) {
      /* Initials remain visible if no avatar is available. */
    }
  }

  Future<void> _loadLimits() async {
    if (!chatGPT || offline) return;
    final stamp = ++usageGeneration;
    loadingLimits = true;
    notifyListeners();
    try {
      final data = await session.api.call('account/rateLimits/read');
      if (stamp != usageGeneration) return;
      final byId = data['rateLimitsByLimitId'];
      final value = (byId is Obj ? byId['codex'] : null) ?? data['rateLimits'];
      limits = value is Obj ? value : {};
    } catch (_) {
      if (stamp == usageGeneration) limits = {};
    } finally {
      if (stamp == usageGeneration) {
        loadingLimits = false;
        notifyListeners();
      }
    }
  }

  Future<void> logout() async {
    if (!chatGPT || loggingOut || offline) return;
    loggingOut = true;
    notifyListeners();
    try {
      await session.api.call('account/logout');
      if (users > 0) await reload(refresh: true);
    } finally {
      loggingOut = false;
      if (users > 0) notifyListeners();
    }
  }

  String name(_Translate t) =>
      _nonempty(identity['displayName']) ?? t('设置', 'Settings');
  String plan(_Translate t) {
    final value = _nonempty(identity['planType']);
    if (value != null) {
      final plan = value[0].toUpperCase() + value.substring(1);
      return t('$plan 套餐', '$plan plan');
    }
    return switch (identity['type']) {
      'apiKey' => t('API 密钥模式', 'API key mode'),
      'amazonBedrock' => 'Amazon Bedrock',
      'chatgpt' => 'ChatGPT',
      _ => t('未登录', 'Not signed in'),
    };
  }

  Widget icon() {
    final initials = Text(_nonempty(identity['initials']) ?? '?');
    return CircleAvatar(
      radius: 17,
      child: !chatGPT
          ? const Icon(Icons.settings_outlined, size: 19)
          : avatar == null
          ? initials
          : ClipOval(
              child: Image.memory(
                avatar!,
                width: 34,
                height: 34,
                cacheWidth: 96,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => initials,
              ),
            ),
    );
  }

  Iterable<_Window> windows(_Translate t) sync* {
    for (final duration in [300, 10080]) {
      final window = [limits['primary'], limits['secondary']]
          .whereType<Obj>()
          .where((v) => v['windowDurationMins'] == duration)
          .firstOrNull;
      final used = window?['usedPercent'];
      if (used is! num || !used.isFinite) continue;
      final reset = window?['resetsAt'];
      yield _Window(
        duration == 300 ? t('5 小时', '5 hours') : t('每周', 'Weekly'),
        (100 - used).clamp(0, 100).toDouble(),
        reset is int && reset > 0 && reset < 8640000000000
            ? DateTime.fromMillisecondsSinceEpoch(reset * 1000)
            : null,
      );
    }
  }
}

class _Window {
  const _Window(this.label, this.remaining, this.reset);
  final String label;
  final double remaining;
  final DateTime? reset;
  String get percent =>
      '${remaining.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '')}%';
}

class _AccountView extends StatefulWidget {
  const _AccountView({required this.session, required this.builder});
  final Session session;
  final Widget Function(BuildContext, _Account) builder;
  @override
  State<_AccountView> createState() => _AccountViewState();
}

class _AccountViewState extends State<_AccountView> {
  late _Account account;
  @override
  void initState() {
    super.initState();
    account = _Account.acquire(widget.session);
  }

  @override
  void didUpdateWidget(_AccountView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      account.release();
      account = _Account.acquire(widget.session);
    }
  }

  @override
  void dispose() {
    account.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: account,
    builder: (context, _) => widget.builder(context, account),
  );
}

/// Compact sidebar footer. [onSettings] should open [SettingsScreen].
class AccountFooter extends StatelessWidget {
  const AccountFooter({
    super.key,
    required this.session,
    required this.onSettings,
  });
  final Session session;
  final VoidCallback onSettings;
  @override
  Widget build(BuildContext context) => _AccountView(
    session: session,
    builder: (context, a) {
      String t(String zh, String en) =>
          Localizations.localeOf(context).languageCode == 'zh' ? zh : en;
      final style = Theme.of(context).textTheme.labelSmall;
      return InkWell(
        onTap: onSettings,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              a.icon(),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      a.name(t),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    if (a.offline) Text(t('离线', 'Offline'), style: style),
                    for (final window in a.windows(t))
                      Tooltip(
                        message: t(
                          '${window.label}剩余 ${window.percent}',
                          '${window.label}: ${window.percent} remaining',
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                window.label,
                                style: style,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Text(window.percent, style: style),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Tooltip(
                message: t('设置', 'Settings'),
                child: const Icon(Icons.tune, size: 18),
              ),
            ],
          ),
        ),
      );
    },
  );
}

Future<bool> _confirm(
  BuildContext context,
  _Translate t,
  String title,
  String body,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: Text(t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(
              t('确认', 'Confirm'),
              style: TextStyle(color: Theme.of(c).colorScheme.error),
            ),
          ),
        ],
      ),
    ) ??
    false;

Widget _disconnect(
  BuildContext context,
  _Translate t,
  VoidCallback disconnect,
) => ListTile(
  leading: const Icon(Icons.link_off),
  title: Text(t('断开连接', 'Disconnect')),
  onTap: () async {
    if (await _confirm(
          context,
          t,
          t('断开连接？', 'Disconnect?'),
          t(
            '将从本设备移除此账户的登录信息和已存密码，不会退出主机上的账号。若要保留登录，请选择切换账户。',
            'Remove this connection and its saved password from this device without signing out the host. Use Switch account to keep it.',
          ),
        ) &&
        context.mounted) {
      disconnect();
    }
  },
);

Widget _accountPanel(
  BuildContext context,
  _Account a,
  bool usage,
  _Translate t,
  VoidCallback disconnect,
) {
  final windows = a.windows(t).toList();
  final locale = MaterialLocalizations.of(context);
  final unavailable = t(
    '无法获取账号。服务器仅允许本机直连查看账号信息。',
    'Account unavailable. The server only exposes identity on a direct localhost connection.',
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ListTile(
        leading: a.icon(),
        title: Text(
          a.busy
              ? t('正在读取账号…', 'Loading account…')
              : a.unavailable
              ? t('账号不可用', 'Account unavailable')
              : a.name(t),
        ),
        subtitle: Text(
          a.offline
              ? t('离线', 'Offline')
              : a.unavailable
              ? unavailable
              : a.busy
              ? ''
              : a.plan(t),
        ),
        trailing: IconButton(
          tooltip: t('刷新', 'Refresh'),
          icon: const Icon(Icons.refresh),
          onPressed: a.offline || a.busy || a.loggingOut
              ? null
              : () => a.reload(refresh: true),
        ),
      ),
      if (a.busy || a.loggingOut || a.loadingLimits)
        const LinearProgressIndicator(),
      if (!a.busy && !a.unavailable && usage) ...[
        if (windows.isEmpty && !a.loadingLimits)
          ListTile(title: Text(t('暂无用量数据', 'Usage unavailable'))),
        for (final window in windows)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t(
                    '${window.label} · 剩余 ${window.percent}',
                    '${window.label} · ${window.percent} remaining',
                  ),
                ),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: window.remaining / 100,
                  minHeight: 6,
                  borderRadius: BorderRadius.circular(3),
                ),
                if (window.reset case final reset?)
                  Text(
                    '${t('重置时间', 'Resets')} ${locale.formatMediumDate(reset)} ${locale.formatTimeOfDay(TimeOfDay.fromDateTime(reset))}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
      ],
      if (!usage) ...[
        const Divider(),
        ListTile(
          leading: Icon(
            a.offline ? Icons.cloud_off_outlined : Icons.cloud_done_outlined,
          ),
          title: Text(
            a.offline ? t('已断开', 'Disconnected') : t('已连接', 'Connected'),
          ),
        ),
        if (a.chatGPT)
          ListTile(
            leading: const Icon(Icons.logout),
            title: Text(t('退出登录', 'Log out')),
            enabled: !a.loggingOut,
            onTap: () async {
              final stamp = a.generation;
              final ok = await _confirm(
                context,
                t,
                t('退出主机账号？', 'Log out of the host account?'),
                t(
                  '这会让主机上的 Codex 退出 ChatGPT，其他客户端也会受到影响。',
                  'This signs Codex out of ChatGPT on the host and affects other clients.',
                ),
              );
              if (!ok || !context.mounted || stamp != a.generation) return;
              try {
                await a.logout();
              } catch (_) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        t(
                          '退出失败，请刷新核对账号。',
                          'Log out failed. Refresh to check the account.',
                        ),
                      ),
                    ),
                  );
                }
              }
            },
          ),
        _disconnect(context, t, disconnect),
      ],
    ],
  );
}
