import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import 'bridge.dart';
import 'session.dart';

/// Keep mounted in an IndexedStack or Offstage when another tab is active.
class TerminalPane extends StatelessWidget {
  const TerminalPane({super.key, required this.session, required this.visible});
  final Session session;
  final bool visible;

  @override
  Widget build(BuildContext context) =>
      _PtyView(key: ObjectKey(session), session: session, visible: visible);
}

class _PtyView extends StatefulWidget {
  const _PtyView({super.key, required this.session, required this.visible});
  final Session session;
  final bool visible;

  @override
  State<_PtyView> createState() => _PtyViewState();
}

String _cwd(Session session) {
  final home = session.config['home'];
  final path = [
    session.current?['cwd'],
    session.current?['sidebarProject']?['path'],
    session.project?['path'],
    session.config['defaultCwd'],
    home,
  ].whereType<String>().firstWhere((s) => s.isNotEmpty, orElse: () => '.');
  if (home is String && (path == '~' || path.startsWith('~/'))) {
    return home + path.substring(1);
  }
  return path;
}

class _PtyViewState extends State<_PtyView> {
  final _focus = FocusNode();
  WebSocket? _socket;
  StreamSubscription<String>? _output;
  Timer? _retry;
  int _failures = 0;
  bool _connecting = false;
  Terminal? _terminal;

  @override
  void initState() {
    super.initState();
    if (widget.visible) _connect();
  }

  @override
  void didUpdateWidget(_PtyView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    if (!widget.visible) {
      _retry?.cancel();
      _focus.unfocus();
    } else if (_socket != null) {
      _resize(_terminal!.viewWidth, _terminal!.viewHeight);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.visible && _socket != null && !_mobile) {
          _focus.requestFocus();
        }
      });
    } else {
      _connect();
    }
  }

  Future<void> _connect() async {
    if (!mounted || !widget.visible || _connecting || _socket != null) return;
    _connecting = true;
    final WebSocket socket;
    try {
      final api = widget.session.api as TerminalApi;
      socket = await api.terminal(_cwd(widget.session));
    } catch (_) {
      if (mounted) _disconnected();
      return;
    } finally {
      _connecting = false;
    }
    if (!mounted) {
      socket.close().ignore();
      return;
    }
    // Every WebSocket owns a new shell. Never carry over parser modes, a
    // partially composed IME edit or a pending paste from the previous one.
    final terminal = Terminal(
      maxLines: 5000,
      onOutput: _input,
      onResize: (cols, rows, _, _) => _resize(cols, rows),
    );
    setState(() {
      _socket = socket;
      _terminal = terminal;
    });
    void lost() {
      if (mounted && _socket == socket) _disconnected();
    }

    _output = socket
        .map<List<int>>(
          (frame) => frame is String ? utf8.encode(frame) : frame as List<int>,
        )
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (text) {
            _failures = 0;
            terminal.write(text);
          },
          onError: (_) => lost(),
          onDone: lost,
          cancelOnError: true,
        );
  }

  void _release() {
    _retry?.cancel();
    _terminal?.onOutput = null;
    _terminal?.onResize = null;
    unawaited(_output?.cancel());
    _output = null;
    final socket = _socket;
    _socket = null;
    socket?.close().ignore();
  }

  void _disconnected() {
    _release();
    setState(() => _failures++);
    if (widget.visible) {
      final delay = Duration(seconds: 1 << (_failures - 1).clamp(0, 5));
      _retry = Timer(delay, _connect);
    }
  }

  bool _send(Object frame) {
    final socket = _socket;
    if (socket == null || !widget.visible) return false;
    if (socket.readyState == WebSocket.open) {
      try {
        socket.add(frame);
        return true;
      } catch (_) {
        // A transport can fail between readyState and add.
      }
    }
    // Resize can run during layout, when setState isn't allowed.
    scheduleMicrotask(() {
      if (mounted && _socket == socket) _disconnected();
    });
    return false;
  }

  void _input(String data) {
    // The server decodes each binary frame independently and drops oversized frames.
    const limit = 1000000;
    final bytes = utf8.encode(data);
    var start = 0;
    while (start < bytes.length) {
      var end = (start + limit).clamp(0, bytes.length);
      while (end < bytes.length && bytes[end] & 0xc0 == 0x80) {
        end--;
      }
      if (!_send(Uint8List.sublistView(bytes, start, end))) return;
      start = end;
    }
  }

  void _resize(int cols, int rows) {
    _send(
      jsonEncode({
        'type': 'resize',
        'cols': cols.clamp(20, 500),
        'rows': rows.clamp(5, 200),
      }),
    );
  }

  @override
  void dispose() {
    _release();
    _focus.dispose();
    super.dispose();
  }

  bool get _mobile => switch (Theme.of(context).platform) {
    TargetPlatform.android || TargetPlatform.iOS => true,
    _ => false,
  };

  // Leave Ctrl+A and Ctrl+V available to the shell.
  late final _shortcuts =
      {
        ...defaultTerminalShortcuts,
        const SingleActivator(
          LogicalKeyboardKey.keyV,
          control: true,
          shift: true,
        ): const PasteTextIntent(
          SelectionChangedCause.keyboard,
        ),
      }..removeWhere(
        (key, _) => key is SingleActivator && key.control && !key.shift,
      );

  Widget _controls(Terminal? terminal) {
    if (terminal == null || _socket == null) {
      return Center(
        child: Text(
          _failures == 0 ? '正在连接终端…' : '终端已断开，正在重连新会话…',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return ExcludeFocus(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final (name, key, ctrl) in const [
              ('Ctrl+C', TerminalKey.keyC, true),
              ('Ctrl+D', TerminalKey.keyD, true),
              ('Esc', TerminalKey.escape, false),
              ('Tab', TerminalKey.tab, false),
              ('←', TerminalKey.arrowLeft, false),
              ('↑', TerminalKey.arrowUp, false),
              ('↓', TerminalKey.arrowDown, false),
              ('→', TerminalKey.arrowRight, false),
              ('Enter', TerminalKey.enter, false),
              ('Ctrl+Z', TerminalKey.keyZ, true),
              ('Ctrl+L', TerminalKey.keyL, true),
            ])
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                onPressed: widget.visible
                    ? () => terminal.keyInput(key, ctrl: ctrl)
                    : null,
                child: Text(name),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.visible && _socket != null;
    final terminal = _terminal;
    final surface = terminal == null
        ? const SizedBox.expand()
        : TerminalView(
            terminal,
            key: ObjectKey(terminal),
            padding: const EdgeInsets.all(6),
            focusNode: _focus,
            autofocus: !_mobile && widget.visible,
            readOnly: !enabled,
            deleteDetection: _mobile,
            shortcuts: _shortcuts,
          );
    return ExcludeFocus(
      excluding: !enabled,
      child: LayoutBuilder(
        builder: (context, box) => Column(
          children: [
            Expanded(child: surface),
            if (box.maxHeight >= 80)
              SizedBox(height: 48, child: _controls(terminal)),
          ],
        ),
      ),
    );
  }
}
