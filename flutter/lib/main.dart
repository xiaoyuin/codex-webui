import 'package:flutter/material.dart';
import 'bridge.dart';
import 'session.dart';
import 'workspace.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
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

    return MaterialApp(
      title: 'Codex WebUI',
      debugShowCheckedModeBanner: false,
      theme: colors(Brightness.light),
      darkTheme: colors(Brightness.dark),
      home: const Login(),
    );
  }
}

class Login extends StatefulWidget {
  const Login({super.key});
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> {
  final site = TextEditingController(
        text: const String.fromEnvironment('WEBUI_URL'),
      ),
      password = TextEditingController();
  String? error;
  bool busy = false;
  @override
  void dispose() {
    site.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> connect() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    Bridge? client;
    Session? session;
    try {
      final bridge = client = Bridge(endpoint(site.text));
      await bridge.connect(password.text);
      final current = session = Session(bridge, await bridge.config());
      await current.load();
      if (!mounted) return;
      password.clear();
      setState(() => busy = false);
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => Workspace(session: current)),
      );
    } catch (e) {
      if (mounted) {
        setState(() => error = e is FormatException ? e.message : '$e');
      }
    } finally {
      session?.dispose();
      client?.close();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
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
                const Text(
                  '连接 Codex',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 30),
                TextField(
                  controller: site,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: 'WebUI 地址',
                    hintText: 'https://…',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 18),
                TextField(
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  onSubmitted: (_) => connect(),
                  decoration: const InputDecoration(
                    labelText: 'WebUI 密码（如已设置）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                    backgroundColor: Theme.of(context).colorScheme.onSurface,
                    foregroundColor: Theme.of(context).colorScheme.surface,
                  ),
                  onPressed: busy ? null : connect,
                  child: Text(busy ? '正在连接…' : '连接'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
