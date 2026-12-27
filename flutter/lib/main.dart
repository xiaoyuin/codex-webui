import 'package:flutter/material.dart';
import 'bridge.dart';
import 'preferences.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'access.dart';
import 'labels.dart';
import 'dart:async';
import 'connections.dart';
import 'reading_history.dart';
import 'history_cache.dart';
import 'session.dart';
import 'workspace.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Preferences? prefs;
  try {
    prefs = await Preferences.load();
  } catch (_) {
    /* The login screen must work without platform preferences. */
  }
  runApp(MyApp(prefs: prefs));
}

class MyApp extends StatelessWidget {
  const MyApp({super.key, this.prefs});
  final Preferences? prefs;
  @override
  Widget build(BuildContext context) {
    ThemeData colors(Brightness b) {
      final dark = b == Brightness.dark;
      return ThemeData(
        brightness: b,
        scaffoldBackgroundColor: dark ? const Color(0xff202020) : Colors.white,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff1975db),
          brightness: b,
          surface: dark ? const Color(0xff202020) : Colors.white,
        ),
        dividerColor: dark ? Colors.white12 : const Color(0xffebebeb),
        splashFactory: NoSplash.splashFactory,
        tooltipTheme: const TooltipThemeData(
          waitDuration: Duration(milliseconds: 500),
        ),
      );
    }

    Widget app() => MaterialApp(
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh'), Locale('en')],
      locale: Locale(prefs?.language == 'en' ? 'en' : 'zh'),
      themeMode: prefs?.themeMode ?? ThemeMode.system,
      builder: (context, child) {
        final m = MediaQuery.of(context);
        return MediaQuery(
          data: m.copyWith(
            textScaler: TextScaler.linear(
              m.textScaler.scale(14) /
                  14 *
                  ((prefs?.fontSize ?? 14) / 14).clamp(.8, 1.4),
            ),
          ),
          child: child!,
        );
      },
      title: 'Codex WebUI',
      debugShowCheckedModeBanner: false,
      theme: colors(Brightness.light),
      darkTheme: colors(Brightness.dark),
      home: Login(prefs: prefs),
    );
    return prefs == null
        ? app()
        : ListenableBuilder(listenable: prefs!, builder: (_, _) => app());
  }
}

class Login extends StatefulWidget {
  const Login({
    super.key,
    this.prefs,
    this.book,
    this.createBridge,
    this.openHistory,
  });
  final Future<ReadingHistory?> Function(Uri, Vault)? openHistory;
  final Preferences? prefs;
  final Connections? book;
  final Bridge Function(Uri)? createBridge;
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> {
  String tr(String v) => label(widget.prefs?.language, v);
  String text(String zh, String en) => widget.prefs?.language == 'en' ? en : zh;
  final site = TextEditingController(
    text: const String.fromEnvironment('WEBUI_URL'),
  );
  final password = TextEditingController(), confirm = TextEditingController();
  final _drafts = <String, Map<String, String>>{};
  final _attachmentDrafts = <String, AttachmentDrafts>{};
  Connections? _book;
  Bridge? _opening;
  Session? _active;
  int _generation = 0;
  String? error;
  bool busy = false,
      setup = false,
      optIn = false,
      editing = true,
      initializing = true;
  List<Uri> get entries => _book?.all ?? [];
  @override
  void initState() {
    super.initState();
    unawaited(restore());
  }

  Future<void> restore() async {
    try {
      _book =
          widget.book ??
          await Connections.load().timeout(const Duration(seconds: 4));
    } catch (_) {
      /* One-off login still works. */
    }
    if (!mounted) return;
    final previous = _book?.last;
    setState(() {
      initializing = false;
      editing = entries.isEmpty;
    });
    if (previous != null) {
      select(previous);
      await connect();
    }
  }

  void select(Uri? url) {
    site.text = url?.origin ?? '';
    password.clear();
    confirm.clear();
    setup = false;
    error = null;
    optIn = url != null && _book?.savesPassword(url) == true;
  }

  void edit(Uri? url) {
    setState(() {
      select(url);
      editing = true;
    });
  }

  Future<void> cancel() async {
    _generation++;
    _active?.dispose();
    _active = null;
    _opening?.close();
    _opening = null;
    setState(() {
      busy = false;
      select(null);
      editing = entries.isEmpty;
    });
    try {
      await _book?.pause();
    } catch (_) {
      if (mounted) setState(() => error = tr('无法保存设置'));
    }
  }

  @override
  void dispose() {
    _generation++;
    _active?.dispose();
    _active = null;
    _opening?.close();
    _opening = null;
    site.dispose();
    password.dispose();
    confirm.dispose();
    super.dispose();
  }

  Future<void> remove(Uri url) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(text('移除此账户？', 'Remove account?')),
        content: Text(
          '${url.origin}\n${text('仅清除此设备保存的登录信息，不会删除对话。', 'Only this device’s saved sign-in will be removed. Chats are not deleted.')}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('取消'))),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(text('移除', 'Remove')),
          ),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    try {
      await forget(url, AppLogin(url, Navigator.of(context)));
      if (mounted) {
        setState(() {
          select(null);
          editing = entries.isEmpty;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error = text(
            '无法清除登录信息，请重试。',
            'Could not clear sign-in. Try again.',
          ),
        );
      }
    }
  }

  Future<void> forget(Uri url, AppLogin access) async {
    _drafts.remove(url.origin);
    _attachmentDrafts.remove(url.origin);
    _active?.historyCache?.close();
    await _book?.remove(url);
    await access.clearAccess();
  }

  Future<ReadingHistory?> _openHistory(Uri site, Vault vault) async {
    if (widget.openHistory != null) return widget.openHistory!(site, vault);
    if (widget.createBridge != null) return null;
    final disk = await HistoryCache.open(site, vault);
    return disk == null
        ? null
        : ReadingHistory(
            read: disk.read,
            write: disk.write,
            remove: disk.remove,
            onClose: disk.close,
          );
  }

  Future<void> connect() async {
    if (busy) return;
    final generation = ++_generation;
    bool current() => mounted && _generation == generation;
    setState(() {
      busy = true;
      error = null;
    });
    Bridge? client;
    Session? session;
    bool entered = false;
    ReadingHistory? history;
    try {
      final url = endpoint(site.text);
      final access = AppLogin(url, Navigator.of(context));
      final book = _book;
      final save = optIn && url.scheme == 'https';
      final manual = password.text.isNotEmpty;
      if (setup &&
          (password.text != confirm.text ||
              password.text.length < 12 ||
              password.text.length > 256)) {
        throw const FormatException('请两次输入相同的 12–256 位密码');
      }
      bool keep = save;
      void storageWarning() {
        if (current()) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                text(
                  '系统安全存储不可用，此次登录可能无法保留。',
                  'Secure storage unavailable. This login may not persist.',
                ),
              ),
            ),
          );
        }
      }

      final bridge = _opening = client =
          widget.createBridge?.call(url) ??
          Bridge(
            url,
            authorize: (target, interactive) async =>
                current() ? await access.authorize(target, interactive) : null,
            askPassword: () async =>
                current() ? await access.requestPassword() : null,
            restore: () async {
              if (manual) return null;
              try {
                return await book?.session(url);
              } catch (_) {
                storageWarning();
                return null;
              }
            },
            remember: (value) async {
              if (current()) {
                try {
                  await book?.storeSession(url, value);
                } catch (_) {
                  storageWarning();
                }
              }
            },
            storedPassword: () async {
              if (!current() || !keep) return null;
              try {
                return await book?.password(url);
              } catch (_) {
                storageWarning();
                return null;
              }
            },
            rejectPassword: () async {
              keep = false;
              if (current()) {
                try {
                  await book?.clearPassword(url);
                } catch (_) {
                  storageWarning();
                }
              }
            },
            acceptPassword: (value) async {
              if (keep && current()) {
                try {
                  await book?.savePassword(url, value);
                } catch (_) {
                  storageWarning();
                }
              }
            },
          );
      if (book != null) {
        try {
          history = await _openHistory(url, book.vault);
        } catch (_) {
          /* Cache is optional. */
        }
        if (!current()) return;
      }
      final active = _active = session = Session(
        bridge,
        <String, dynamic>{},
        historyCache: history,
      );
      active.restoreId = book?.prefs.getString('thread:${url.origin}');
      final cached =
          !manual &&
          !setup &&
          history != null &&
          entries.any((e) => e.origin == url.origin) &&
          await active.restoreLibrary();
      if (!current()) return;
      Future<void> activate() async {
        if (!current() || _active != active) return;
        try {
          await book?.activate(url);
        } catch (_) {
          storageWarning();
        }
      }

      if (!cached) {
        await bridge.connect(password.text, setup: setup);
        if (!current()) return;
        password.clear();
        confirm.clear();
        setup = false;
        active.config.addAll(await bridge.config());
        if (!current()) return;
        await active.load();
        if (!current()) return;
        await activate();
        if (!current()) return;
      } else {
        // Keep this same route (and scroll position) during reconnection.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current() && _active == active) {
            unawaited(active.connectLibrary(activate));
          }
        });
      }
      entered = true;
      setState(() {
        busy = false;
        editing = false;
      });
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => Workspace(
            session: active,
            prefs: widget.prefs,
            forget: () => forget(url, access),
            onRetryLogin: access.allowPrompt,
            accountDrafts: _drafts.putIfAbsent(url.origin, () => {}),
            attachmentDrafts: _attachmentDrafts.putIfAbsent(
              url.origin,
              AttachmentDrafts.new,
            ),
            onSwitch: () async {
              await book?.pause();
            },
          ),
        ),
      );
    } on SetupRequired {
      if (current()) {
        setState(() {
          editing = true;
          setup = true;
          error = text('首次使用，请设置 WebUI 密码', 'Set your WebUI password');
        });
      }
    } catch (e) {
      if (current()) {
        setState(() {
          editing = e is SignInRequired || entries.isEmpty || editing;
          if (e is PasswordRejected) password.clear();
          error = displayError(e);
        });
      }
    } finally {
      if (session == null) history?.close();
      if (_active == session) {
        session?.dispose();
        _active = null;
      }
      client?.close();
      if (current()) {
        setState(() {
          _opening = null;
          busy = false;
          if (entered) {
            select(null);
            editing = entries.isEmpty;
          }
        });
      }
    }
  }

  Widget account(Uri url) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.dns_outlined),
    title: Text(url.authority, maxLines: 1, overflow: TextOverflow.ellipsis),
    onTap: () {
      select(url);
      unawaited(connect());
    },
    trailing: PopupMenuButton<String>(
      tooltip: text('账户选项', 'Account options'),
      onSelected: (action) async {
        if (action == 'remove') {
          await remove(url);
          return;
        }
        if (action == 'forget') {
          try {
            await _book?.clearPassword(url);
            if (mounted) setState(() {});
          } catch (_) {
            if (mounted) {
              setState(
                () => error = text('无法清除保存的密码', 'Could not clear password'),
              );
            }
          }
          return;
        }
        edit(url);
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'edit',
          child: Text(text('重新登录', 'Sign in again')),
        ),
        if (_book?.savesPassword(url) == true)
          PopupMenuItem(
            value: 'forget',
            child: Text(text('清除已存密码', 'Forget password')),
          ),
        PopupMenuItem(
          value: 'remove',
          child: Text(text('移除账户', 'Remove account')),
        ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) {
    final secure = Uri.tryParse(site.text.trim())?.scheme == 'https';
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 368),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.terminal_rounded, size: 37),
                  const SizedBox(height: 16),
                  Text(
                    tr('连接 Codex'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (initializing)
                    const Center(child: CircularProgressIndicator())
                  else if (busy) ...[
                    Center(
                      child: Text(
                        Uri.tryParse(site.text)?.authority ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    TextButton(onPressed: cancel, child: Text(tr('取消'))),
                  ] else if (!editing && entries.isNotEmpty) ...[
                    for (final url in entries) account(url),
                    const Divider(),
                    TextButton.icon(
                      onPressed: () => edit(null),
                      icon: const Icon(Icons.add),
                      label: Text(text('添加账户', 'Add account')),
                    ),
                  ] else ...[
                    TextField(
                      controller: site,
                      readOnly: setup,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                      onChanged: (_) {
                        password.clear();
                        confirm.clear();
                        setState(() {
                          optIn = false;
                          error = null;
                        });
                      },
                      decoration: InputDecoration(
                        labelText: tr('WebUI 地址'),
                        hintText: 'https://…',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: password,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      autofillHints: const [AutofillHints.password],
                      onSubmitted: (_) {
                        if (!setup) unawaited(connect());
                      },
                      decoration: InputDecoration(
                        labelText: tr('WebUI 密码（如已设置）'),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    if (setup)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: TextField(
                          controller: confirm,
                          obscureText: true,
                          onSubmitted: (_) => connect(),
                          decoration: InputDecoration(
                            labelText: tr('确认 WebUI 密码'),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ),
                    if (secure && _book != null)
                      CheckboxListTile(
                        value: optIn,
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: Text(text('记住密码', 'Remember password')),
                        subtitle: Text(
                          text(
                            '仅保存在此设备的系统安全存储中',
                            'Only in secure storage on this device',
                          ),
                        ),
                        onChanged: (b) async {
                          setState(() => optIn = b == true);
                          if (!optIn) {
                            final uri = Uri.tryParse(site.text);
                            if (uri != null &&
                                uri.hasAuthority &&
                                uri.host.isNotEmpty &&
                                uri.userInfo.isEmpty) {
                              try {
                                await _book?.clearPassword(uri);
                              } catch (_) {
                                if (mounted) {
                                  setState(
                                    () => error = text(
                                      '未能清除已存密码',
                                      'Could not clear password',
                                    ),
                                  );
                                }
                              }
                            }
                          }
                        },
                      ),
                    const SizedBox(height: 14),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        backgroundColor: colors.onSurface,
                        foregroundColor: colors.surface,
                      ),
                      onPressed: connect,
                      child: Text(tr(setup ? '设置密码并登录' : '连接')),
                    ),
                    if (entries.isNotEmpty || setup)
                      TextButton(
                        onPressed: () => setState(() {
                          select(null);
                          editing = entries.isEmpty;
                        }),
                        child: Text(tr('取消')),
                      ),
                  ],
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text(
                        error!,
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
