import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:image_picker/image_picker.dart' show ImagePicker, ImageSource;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'commands.dart';
import 'alerts.dart';
import 'labels.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'browser_pane.dart';
import 'files_review.dart';
import 'file_actions.dart';
import 'terminal_pane.dart';
import 'preferences.dart';
import 'session.dart';
import 'transcript.dart';
import 'work_status.dart';

part 'composer_attachments.dart';

class Workspace extends StatefulWidget {
  const Workspace({
    super.key,
    required this.session,
    this.prefs,
    this.forget,
    this.onSwitch,
    this.onRetryLogin,
    this.accountDrafts,
    this.attachmentDrafts,
  });
  final Future<void> Function()? onSwitch;
  final VoidCallback? onRetryLogin;
  final Map<String, String>? accountDrafts;
  final AttachmentDrafts? attachmentDrafts;
  final Preferences? prefs;
  final Future<void> Function()? forget;
  final Session session;
  @override
  State<Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<Workspace> with WidgetsBindingObserver {
  Session get s => widget.session;
  String tr(String value) => label(widget.prefs?.language, value);
  final alerts = CompletionAlerts();
  final scaffold = GlobalKey<ScaffoldState>();
  final input = TextEditingController(), scroll = ScrollController();
  late final drafts = widget.accountDrafts ?? <String, String>{};
  final _draftSelections = <String, TextSelection>{};
  late final _attachments =
      (widget.attachmentDrafts ?? AttachmentDrafts())._byThread;
  List<_Attachment> get attachments => _attachments[draftKey] ?? const [];
  final folded = <String>{};
  final focus = FocusNode();
  bool left = true, search = false, uploading = false, picking = false;
  bool get _busy => uploading || picking || s.sending;
  bool get _composerLocked =>
      _busy ||
      s.loading ||
      s.readingCopy ||
      s.offline ||
      s.compacting ||
      s.archived ||
      s.externalTurn && !s.desktopQueueAvailable;
  bool get _authorizeFirst => s.needsFullConfirmation;
  bool get _submissionBlocked => s.pending.isNotEmpty || _authorizeFirst;
  String query = '';
  String? panel;
  double width = 400;
  Obj? child;
  List<Obj> detail = [];
  String? problem;
  int selection = 0;
  bool reading = false;
  final _plans = <String>{};
  final _mentions = <String, List<String>>{};
  List<String> get mentions => _mentions.putIfAbsent(draftKey, () => []);
  int _completionId = 0, highlight = 0;
  Timer? _debounce, _live;
  MatchInfo? _match;
  List<Obj> suggestions = [];
  String? suggestionNote, readerCursor;
  final usage = <String, Obj>{}, plans = <String, List<Obj>>{};
  final panelWidths = <String, double>{};
  StreamSubscription<Obj>? subscription;
  String? _searchError;
  Timer? _searchTimer;
  bool archived = false;
  int _queryId = 0;
  int _navigation = 0;
  List<Obj>? results;

  SharedPreferences? _prefs;
  bool _readingUpdate = false;
  String _scope = '';
  String get _widthKey => panel == 'info' ? 'summaryWidth' : 'toolsWidth';
  void dismissMenu() {
    _completionId++;
    _debounce?.cancel();
    _match = null;
    suggestions = [];
    suggestionNote = null;
    highlight = 0;
  }

  void draftChanged(String value) {
    dismissMenu();
    final match = completion(value, input.selection.extentOffset);
    setState(() {
      _match = match;
    });
    if (match == null) return;
    if (match.slash) {
      suggestions = [
        for (final key in commandMatches(
          value,
          input.selection.extentOffset,
          active: s.id != null,
        ))
          {'id': key, 'title': '/$key', 'description': catalog[key]},
      ];
      return;
    }
    final n = _completionId;
    final query = match.query.trim();
    final cwd = s.current?['cwd'] ?? s.project?['path'];
    final tasks = [
      for (final t
          in s.threads
              .where(
                (t) =>
                    query.isNotEmpty &&
                    titleOf(t).toLowerCase().contains(query.toLowerCase()),
              )
              .take(5))
        {
          'id': t['id'],
          'title': titleOf(t),
          'description': tr('对话'),
          'token': titleOf(t),
        },
    ];
    suggestions = [
      if (cwd == null)
        {'id': 'project', 'title': tr('选择项目'), 'description': tr('选择项目以引用文件')},
      ...tasks,
    ];
    if (cwd == null || query.isEmpty || s.api is! WebApi) {
      if (suggestions.isEmpty) suggestionNote = tr('输入文件名以搜索');
      return;
    }
    suggestionNote = tr('搜索文件…');
    _debounce = Timer(const Duration(milliseconds: 160), () async {
      try {
        final data = await (s.api as WebApi).getJson('/api/files/search', {
          'cwd': cwd,
          'query': query,
        });
        if (!mounted || n != _completionId) return;
        setState(() {
          suggestions = [
            for (final f in rows(data['items']))
              if (f['path'] is String)
                {
                  'id': 'file:${f['path']}',
                  'title': f['path'].split('/').last,
                  'description': f['path'],
                  'token': f['path'],
                },
            ...tasks,
          ];
          highlight = 0;
          suggestionNote = suggestions.isEmpty ? tr('未找到文件或对话') : null;
        });
      } catch (_) {
        if (mounted && n == _completionId) {
          setState(() => suggestionNote = tr('文件搜索不可用'));
        }
      }
    });
  }

  Future<void> pickSuggestion(Obj item) async {
    final m = _match;
    if (m == null) return;
    setState(dismissMenu);
    if (item['token'] != null) {
      final token = '@${item['token']}';
      if (!mentions.contains(token)) mentions.add(token);
      final text = input.text.replaceRange(m.start, m.end, '$token ');
      input.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: m.start + token.length + 1),
      );
      focus.requestFocus();
      return;
    }
    if (item['id'] == 'compact') {
      if (_rejectAttachedCompact()) return;
      final draft = input.text;
      final id = s.id;
      try {
        if (s.turn != null || s.compacting || s.sending || s.id == null) {
          throw StateError(tr('请选择空闲会话'));
        }
        await s.compact();
        if (mounted && s.id == id && input.text == draft) input.clear();
      } catch (e) {
        s.error = displayError(e);
        s.emit();
      }
      return;
    }
    if (m.slash) input.clear();
    switch (item['id']) {
      case 'plan':
        setState(() {
          if (!_plans.add(draftKey)) _plans.remove(draftKey);
        });
      case 'model':
      case 'reasoning':
        await models();
      case 'project':
        await projects();
      case 'init':
        input.text = '/init ';
      case 'status':
        show('info');
      case 'mcp':
        notice(tr('当前 WebUI 未提供 MCP 状态接口。'));
    }
  }

  void notice(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
      );
  }

  Widget menu() => ConstrainedBox(
    constraints: BoxConstraints(
      maxHeight: math.min(
        216,
        math.max(
          64,
          (MediaQuery.sizeOf(context).height -
                  MediaQuery.viewInsetsOf(context).bottom) *
              .3,
        ),
      ),
    ),
    child: Material(
      elevation: 3,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: ListView(
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        children: [
          for (final (i, item) in suggestions.indexed)
            ListTile(
              key: Key('mention:${item['id']}'),
              dense: true,
              selected: i == highlight,
              selectedTileColor: soft,
              title: Text(
                item['title'],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                item['description'],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => pickSuggestion(item),
            ),
          if (suggestionNote != null)
            Padding(
              padding: const EdgeInsets.all(10),
              child: Text(suggestionNote!),
            ),
        ],
      ),
    ),
  );
  void _event(Obj event) {
    final payload = event['payload'];
    if (payload is! Obj) return;
    final p = payload['params'];
    if (p is! Obj) return;
    final key = p['threadId'];
    if (key == null) return;
    if (payload['method'] == 'turn/completed' &&
        p['turn'] is Obj &&
        widget.prefs?.notifications == true) {
      final name = s.threads.where((t) => t['id'] == key).firstOrNull;
      unawaited(
        alerts.completed(
          p['turn'],
          enabled: true,
          name: name == null ? 'Codex' : titleOf(name),
        ),
      );
    }
    if (payload['method'] == 'thread/tokenUsage/updated' &&
        p['tokenUsage'] is Obj) {
      usage[key] = p['tokenUsage'];
      update();
    }
    if (payload['method'] == 'turn/plan/updated') {
      plans[key] = rows(p['plan']);
      update();
    }
    if (child?['id'] == key &&
        panel == 'agents' &&
        !reading &&
        !_readingUpdate) {
      _live ??= Timer(const Duration(milliseconds: 640), () {
        _live = null;
        unawaited(refreshChild());
      });
    }
  }

  Future<void> refreshChild({bool earlier = false}) async {
    if (_readingUpdate || child == null || panel != 'agents') return;
    final n = selection, key = child!['id'];
    _readingUpdate = true;
    try {
      final page = await s.history(key, before: earlier ? readerCursor : null);
      if (!mounted || n != selection) return;
      setState(() {
        detail = {
          for (final t
              in (earlier
                  ? [...page.items, ...detail]
                  : [...detail, ...page.items]))
            t['id']: t,
        }.values.toList();
        if (earlier) readerCursor = page.next;
      });
    } catch (e) {
      if (mounted && n == selection) notice(displayError(e));
    } finally {
      _readingUpdate = false;
    }
  }

  Future<void> restoreWorkspace() async {
    if (s.api is! Bridge) return;
    final navigation = _navigation;
    try {
      final prefs = _prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      _scope = (s.api as Bridge).base.origin;
      setState(() {
        left = prefs.getBool('sidebar') ?? true;
        for (final k in ['toolsWidth', 'summaryWidth']) {
          panelWidths[k] = prefs.getDouble(k) ?? 400;
        }
        folded.addAll(prefs.getStringList('folded:$_scope') ?? []);
      });
      final id = prefs.getString('thread:$_scope');
      if (navigation != _navigation) return;
      if (id != null && s.id == null && input.text.isEmpty) {
        if (s.restoreId != id &&
            s.cursor != null &&
            !s.threads.any((t) => t['id'] == id)) {
          s.restoreId = id;
          await s.load();
          if (!mounted ||
              navigation != _navigation ||
              s.id != null ||
              input.text.isNotEmpty) {
            return;
          }
        }
        s.restoreId = null;
        final t = s.threads.where((t) => t['id'] == id).firstOrNull;
        if (t != null && !s.deleting(id)) {
          await _openDraft(t);
          return;
        }
      }
    } catch (_) {
      /* Local UI preferences must not prevent connecting. */
    }
    if (mounted &&
        navigation == _navigation &&
        s.id == null &&
        input.text.isEmpty) {
      _loadDraft('@new');
    }
  }

  void setLeft(bool next) {
    setState(() => left = next);
    _prefs?.setBool('sidebar', next);
  }

  void navigateSearch(String text) {
    query = text;
    _searchTimer?.cancel();
    final gen = ++_queryId;
    setState(() {
      results = null;
      _searchError = null;
    });
    if (text.isEmpty && !archived) return;
    _searchTimer = Timer(const Duration(milliseconds: 230), () async {
      try {
        final list = await s.searchThreads(text, archived: archived);
        if (mounted && gen == _queryId) setState(() => results = list);
      } catch (e) {
        if (mounted && gen == _queryId) {
          setState(() => _searchError = displayError(e));
        }
      }
    });
  }

  Future<void> removeThread(Obj row) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('删除此对话？')),
        content: Text('将从服务器删除「${titleOf(row)}」。此操作无法撤销。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('取消'))),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    await s.guard(() async {
      final selected = s.id == row['id'];
      final navigation = _navigation;
      await s.deleteThread(row);
      if (!mounted) return;
      // A manual new chat also has a null id, but owns a different draft.
      if (selected && navigation == _navigation && s.id == null) {
        input.clear();
        _prefs?.remove('thread:$_scope');
        show(null);
      }
      drafts.remove(row['id']);
      _draftSelections.remove(row['id']);
      _attachments.remove(row['id']);
      _mentions.remove(row['id']);
      navigateSearch(query);
    });
  }

  String get draftKey => s.id ?? '@new';
  ColorScheme get colors => Theme.of(context).colorScheme;
  Color get soft => colors.onSurface.withValues(alpha: .045);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(keypress);
    s.addListener(update);
    scroll.addListener(recheckRead);
    subscription = s.api.events.listen(_event);
    unawaited(restoreWorkspace());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(keypress);
    s.removeListener(update);
    _visible?.cancel();
    _debounce?.cancel();
    _searchTimer?.cancel();
    _live?.cancel();
    subscription?.cancel();
    input.dispose();
    scroll.dispose();
    focus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(s.flushHistory());
    if (state == AppLifecycleState.resumed) {
      unawaited(s.offline ? s.reconnect() : s.guard(s.sync));
    }
  }

  Timer? _visible;
  void recheckRead() {
    _visible?.cancel();
    if (s.id == null || !s.unread(s.id!)) return;
    final target = s.id;
    _visible = Timer(const Duration(milliseconds: 420), () {
      if (!mounted ||
          s.id != target ||
          panel != null ||
          s.pending.isNotEmpty ||
          scaffold.currentState?.isDrawerOpen == true ||
          ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          !scroll.hasClients ||
          scroll.position.viewportDimension < 50 ||
          scroll.offset > 1) {
        return;
      }
      unawaited(s.acknowledge());
    });
  }

  void update() {
    if (mounted) setState(() {});
  }

  bool keypress(KeyEvent e) {
    if (e is KeyDownEvent &&
        ModalRoute.of(context)?.isCurrent == true &&
        input.value.composing.isCollapsed) {
      final kb = HardwareKeyboard.instance;
      if ((kb.isControlPressed || kb.isMetaPressed) &&
          !kb.isAltPressed &&
          !kb.isShiftPressed) {
        if (e.logicalKey == LogicalKeyboardKey.keyK) {
          choose(null);
          return true;
        }
        if (e.logicalKey == LogicalKeyboardKey.keyJ) {
          show(panel == null ? 'launcher' : null);
          return true;
        }
      }
      if (_match != null && focus.hasFocus) {
        if (e.logicalKey == LogicalKeyboardKey.escape) {
          setState(dismissMenu);
          return true;
        }
        if (suggestions.isNotEmpty) {
          if (e.logicalKey == LogicalKeyboardKey.arrowDown ||
              e.logicalKey == LogicalKeyboardKey.arrowUp) {
            setState(
              () => highlight =
                  (highlight +
                      (e.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1)) %
                  suggestions.length,
            );
            return true;
          }
          if (e.logicalKey == LogicalKeyboardKey.tab) {
            unawaited(pickSuggestion(suggestions[highlight]));
            return true;
          }
        }
      }
    }
    if (e is! KeyDownEvent ||
        e.logicalKey != LogicalKeyboardKey.escape ||
        ModalRoute.of(context)?.isCurrent != true ||
        !input.value.composing.isCollapsed) {
      return false;
    }
    final k = HardwareKeyboard.instance;
    if (k.isMetaPressed ||
        k.isControlPressed ||
        k.isAltPressed ||
        k.isShiftPressed) {
      return false;
    }
    if (panel == 'terminal' && !focus.hasFocus) return false;
    if (scaffold.currentState?.isDrawerOpen == true) {
      scaffold.currentState?.closeDrawer();
    } else if (child != null) {
      back();
    } else if (panel != null) {
      show(null);
    } else if (s.canStop) {
      unawaited(s.guard(s.stop));
    } else {
      return false;
    }
    return true;
  }

  void back() {
    setState(() {
      selection++;
      readerCursor = null;
      _live?.cancel();
      _live = null;
      child = null;
      detail = [];
      problem = null;
      reading = false;
    });
  }

  void show(String? next) {
    back();
    if (['terminal', 'browser', 'files', 'agents'].contains(next)) {
      lastTool = next!;
    }
    if (next == 'terminal') terminalMounted = true;
    if (next == 'browser') browserMounted = true;
    focus.unfocus();
    setState(() {
      panel = next;
      width = panelWidths[_widthKey] ?? 400;
      dismissMenu();
    });
    if (next == 'agents') unawaited(s.guard(s.loadAgents));
    if (next == 'info') unawaited(loadWorkspaceContext());
  }

  Future<void> inspect(Obj agent) async {
    final n = ++selection;
    setState(() {
      child = agent;
      reading = true;
      detail = [];
      problem = null;
    });
    try {
      final info = await s.api.call('thread/read', {
        'threadId': agent['id'],
        'includeTurns': false,
      });
      final row = info['thread'] as Obj;
      if (row['id'] != agent['id'] ||
          row['parentThreadId'] != null && row['parentThreadId'] != s.id) {
        throw StateError(tr('子会话不匹配'));
      }
      final history = await s.history(agent['id']);
      if (mounted && n == selection) {
        child = {...agent, ...row};
        detail = history.items;
        readerCursor = history.next;
      }
    } catch (e) {
      if (n == selection) problem = displayError(e);
    } finally {
      if (mounted && n == selection) setState(() => reading = false);
    }
  }

  void _saveDraft(String key) {
    drafts[key] = input.text;
    _draftSelections[key] = input.selection;
  }

  void _loadDraft(String key) {
    dismissMenu();
    input.value = TextEditingValue(
      text: drafts[key] ?? '',
      selection:
          _draftSelections.remove(key) ??
          const TextSelection.collapsed(offset: -1),
    );
  }

  Future<void> _openDraft(Obj row) async {
    final navigation = _navigation;
    final key = row['id'] as String;
    _loadDraft(key);
    await s.guard(() => s.open(row));
    if (!mounted || navigation != _navigation || s.id != null) return;
    // A failed open resets Session to new chat. Edits made while loading
    // still belong to the requested thread, not the now-active attachments.
    _saveDraft(key);
    _loadDraft('@new');
  }

  void choose(Obj? row) {
    if (_busy || s.deleting(row?['id'])) return;
    s.restoreId = null;
    _navigation++;
    terminalMounted = false;
    scaffold.currentState?.closeDrawer();
    show(null);
    _saveDraft(draftKey);
    if (scroll.hasClients) scroll.jumpTo(0);
    if (row == null) {
      _prefs?.remove('thread:$_scope');
      _loadDraft('@new');
      s.fresh();
    } else {
      _prefs?.setString('thread:$_scope', row['id']);
      unawaited(_openDraft(row));
    }
  }

  bool _rejectAttachedCompact() {
    if (attachments.isEmpty) return false;
    notice(
      localized(
        '压缩会话前请移除附件。',
        'Remove attachments before compacting the chat.',
      ),
    );
    return true;
  }

  Future<void> send(Object contextAtBuild, {bool queue = false}) async {
    // Bind the action to the rendered turn. Enter and normal sends never
    // consent to queueing, even if a writer conflict is discovered later.
    if (contextAtBuild != s.sendContext ||
        queue != s.externalTurn ||
        _composerLocked ||
        _submissionBlocked) {
      return;
    }
    final text = input.text, key = draftKey;
    final target = s.id;
    if (text.trim().isEmpty && attachments.isEmpty) return;
    if (text.trim() == '/compact' && _rejectAttachedCompact()) return;
    try {
      if (!queue &&
          _match?.slash == true &&
          catalog.containsKey(_match!.query) &&
          suggestions.isNotEmpty) {
        await pickSuggestion(
          suggestions.firstWhere((o) => o['id'] == _match!.query),
        );
        return;
      }
      dismissMenu();
      if (queue &&
          (attachments.isNotEmpty ||
              mentions.isNotEmpty ||
              !Session.queueText(text))) {
        notice(
          localized(
            '仅可将纯文字排到下一轮。',
            'Only plain text can be queued for the next turn.',
          ),
        );
        return;
      }
      // Send never requests a permission change. Only the shield can do that.
      final images = <String>[], files = <String>[];
      if (attachments.isNotEmpty) {
        final selection = s.sendContext, project = s.project;
        setState(() {
          s.error = null;
          uploading = true;
        });
        for (final item in attachments) {
          final path = await (s.api as Bridge).upload(item.name, item.bytes);
          (item.isImage ? images : files).add(path);
          if (!mounted || s.id != target) return;
          if (s.loading ||
              s.offline ||
              s.readingCopy ||
              s.sendContext != selection ||
              s.project != project) {
            throw FormatException(
              localized(
                '会话状态已变化，请确认后重新发送。',
                'The chat changed. Review your draft and send again.',
              ),
            );
          }
        }
        setState(() => uploading = false);
      }
      final result = await s.send(
        text,
        images: images,
        files: files,
        confirmQueue: queue
            ? () async => mounted && s.externalTurn && input.text == text
            : null,
      );
      if (!mounted || result == SendResult.cancelled) return;
      if (s.id != null) _prefs?.setString('thread:$_scope', s.id!);
      if (s.id != target && (target != null || text.trim() == '/compact')) {
        return;
      }
      if (result == SendResult.queued) {
        notice(
          localized('已排队，尚未发送。', 'Queued for the next turn. Not sent yet.'),
        );
      }
      _attachments.remove(key);
      if (input.text == text) {
        input.clear();
        drafts.remove(key);
        _mentions.remove(key);
      }
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (e) {
      if (!mounted) return;
      // thread/start can succeed even when the following turn/start fails.
      // Keep the unsent draft with the newly assigned thread, not @new.
      if (target == null && s.id != null) {
        final pending = _attachments.remove(key);
        if (pending != null) _attachments[draftKey] = pending;
        drafts.remove(key);
        drafts[draftKey] = input.text;
        _prefs?.setString('thread:$_scope', s.id!);
      }
      if (target != null && s.id != target) return;
      s.error = e is QueueUncertain
          ? localized(
              e.message,
              'Queue status unknown. Check on desktop before sending again to avoid duplicates.',
            )
          : displayError(e);
      s.emit();
    } finally {
      if (mounted && uploading) setState(() => uploading = false);
    }
  }

  Future<void> attach({
    _Source source = _Source.files,
    List<XFile>? dropped,
  }) async {
    if (s.api is! Bridge || _composerLocked || s.externalTurn) return;
    setState(() => picking = true);
    try {
      final key = draftKey;
      final added = await _readAttachments(source, dropped);
      if (!mounted || key != draftKey || added.isEmpty) return;
      setState(() => _attachments[key] = [...attachments, ...added]);
    } catch (e) {
      if (!mounted) return;
      s.error = e is FormatException
          ? e.message
          : localized(
              '无法读取附件，请检查权限后重试。',
              'Could not read attachments. Check permissions and try again.',
            );
      s.emit();
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Widget icon(
    IconData i,
    String tip,
    VoidCallback? tap, {
    bool selected = false,
  }) => IconButton(
    tooltip: tip,
    onPressed: tap,
    iconSize: 20,
    style: IconButton.styleFrom(
      backgroundColor: selected ? soft : null,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: Icon(i),
  );
  Widget? badge(Iterable<Obj> list, {bool single = false}) {
    if (single && list.any((t) => s.running.contains(t['id']))) {
      return const SizedBox.square(
        dimension: 13,
        child: CircularProgressIndicator(strokeWidth: 1.6),
      );
    }
    if (list.any((t) => s.failures.contains(t['id']))) {
      return Icon(Icons.error_outline, color: colors.error, size: 16);
    }
    if (list.any((t) => s.unread(t['id']) && !s.running.contains(t['id']))) {
      return const CircleAvatar(radius: 4, backgroundColor: Color(0xff287bec));
    }
    return null;
  }

  Widget nav(bool mobile) {
    final filtered =
        results ??
        (archived ? <Obj>[] : s.threads)
            .where(
              (t) => titleOf(t).toLowerCase().contains(query.toLowerCase()),
            )
            .toList();
    final groups = <String?, List<Obj>>{};
    for (final t in filtered) {
      (groups[group(t)] ??= []).add(t);
    }
    Widget row(
      String text,
      VoidCallback tap, {
      Widget? leading,
      Widget? trailing,
      bool selected = false,
      bool bold = false,
    }) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: Material(
        color: selected
            ? (colors.brightness == Brightness.dark
                  ? const Color(0xff203f62)
                  : const Color(0xffdceaff))
            : Colors.transparent,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: tap,
          child: SizedBox(
            height: mobile ? 40 : 36,
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 18,
                  decoration: BoxDecoration(
                    color: selected ? const Color(0xff3484ee) : null,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                SizedBox(width: 33, child: Center(child: leading)),
                Expanded(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: selected || bold
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                ),
                ?trailing,
                const SizedBox(width: 9),
              ],
            ),
          ),
        ),
      ),
    );
    Widget thread(Obj t) => GestureDetector(
      onLongPress: () => removeThread(t),
      onSecondaryTap: () => removeThread(t),
      child: row(
        titleOf(t),
        () => choose(t),
        selected: s.id == t['id'],
        leading: badge([t], single: true),
      ),
    );
    Widget heading(String name) => Padding(
      padding: const EdgeInsets.fromLTRB(18, 17, 8, 6),
      child: Text(
        name,
        style: TextStyle(
          color: colors.onSurfaceVariant,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
    return ColoredBox(
      color: colors.brightness == Brightness.dark
          ? const Color(0xff191919)
          : const Color(0xfff7f7f7),
      child: Column(
        children: [
          SizedBox(
            height: 52,
            child: Row(
              children: [
                const SizedBox(width: 6),
                icon(Icons.view_sidebar_outlined, tr('收起侧栏'), () {
                  if (mobile) {
                    scaffold.currentState?.closeDrawer();
                  } else {
                    setLeft(false);
                  }
                }),
                const Spacer(),
                icon(
                  Icons.search,
                  tr('搜索对话'),
                  () => setState(() {
                    search = !search;
                    query = '';
                    results = null;
                    _searchError = null;
                    archived = false;
                    _queryId++;
                    _searchTimer?.cancel();
                  }),
                ),
                const SizedBox(width: 6),
              ],
            ),
          ),
          if (search)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                autofocus: true,
                onChanged: navigateSearch,
                decoration: InputDecoration(
                  suffixIcon: icon(Icons.inventory_2_outlined, tr('已归档'), () {
                    archived = !archived;
                    navigateSearch(query);
                  }, selected: archived),
                  hintText: archived ? tr('搜索已归档对话') : tr('搜索全部对话'),
                  isDense: true,
                ),
              ),
            ),
          row(
            tr('新对话'),
            () => choose(null),
            leading: const Icon(Icons.add, size: 20),
            bold: true,
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => s.guard(s.sync),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  if (_searchError != null) Text(_searchError!),
                  if (groups.keys.any((k) => k != null)) heading(tr('项目')),
                  for (final g in groups.entries)
                    if (g.key != null) ...[
                      row(
                        g.value.first['sidebarProject']?['name'] ??
                            s.projects
                                .where((p) => p['id'] == g.key)
                                .firstOrNull?['name'] ??
                            tr('项目'),
                        () => setState(() {
                          if (!folded.add(g.key!)) folded.remove(g.key);
                          _prefs?.setStringList(
                            'folded:$_scope',
                            folded.toList(),
                          );
                        }),
                        leading: const Icon(Icons.folder_outlined, size: 18),
                        bold: true,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (folded.contains(g.key))
                              ...<Widget?>[badge(g.value)].whereType<Widget>(),
                            Icon(
                              folded.contains(g.key)
                                  ? Icons.chevron_right
                                  : Icons.expand_more,
                              size: 18,
                            ),
                          ],
                        ),
                      ),
                      if (!folded.contains(g.key) || query.isNotEmpty)
                        for (final t in g.value) thread(t),
                    ],
                  if (groups[null] != null) ...[
                    heading(tr('对话')),
                    for (final t in groups[null]!) thread(t),
                  ],
                  if (s.cursor != null && results == null && !archived)
                    TextButton(
                      onPressed: () => s.guard(() => s.load(more: true)),
                      child: Text(tr('加载更早的对话')),
                    ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          if (widget.prefs != null)
            Row(
              children: [
                Expanded(
                  child: AccountFooter(session: s, onSettings: settings),
                ),
                if (widget.onSwitch != null)
                  icon(
                    Icons.switch_account_outlined,
                    widget.prefs?.language == 'en' ? 'Switch account' : '切换账户',
                    switchAccount,
                  ),
              ],
            )
          else
            row(
              tr('设置'),
              settings,
              leading: const Icon(Icons.settings_outlined, size: 18),
              trailing: icon(Icons.refresh, tr('刷新'), () => s.guard(s.sync)),
            ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Future<void> switchAccount() async {
    if (_busy) {
      notice(
        widget.prefs?.language == 'en'
            ? 'Wait for the current send or upload.'
            : '请等待发送或上传结束。',
      );
      return;
    }
    if (terminalMounted) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(
            widget.prefs?.language == 'en'
                ? 'Switch and close this terminal?'
                : '切换账户并关闭此终端？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: Text(tr('取消')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(tr('确认')),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    drafts[draftKey] = input.text;
    try {
      await widget.onSwitch?.call();
    } catch (_) {
      if (mounted) notice('无法保存账户设置');
      return;
    }
    if (!mounted) return;
    final nav = Navigator.of(context);
    scaffold.currentState?.closeDrawer();
    if (ModalRoute.of(context)?.isCurrent == true) nav.pop();
  }

  Future<void> settings() async {
    if (widget.prefs != null) {
      scaffold.currentState?.closeDrawer();
      final prefs = widget.prefs!;
      final was = prefs.notifications;
      final disconnect = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (c) => SettingsScreen(
            session: s,
            prefs: prefs,
            switchAccount: widget.onSwitch == null
                ? null
                : () => Navigator.pop(c, false),
            disconnect: () {
              Navigator.of(
                c,
              ).popUntil((r) => r.settings.name == '/settings' || r.isFirst);
              if (c.mounted && ModalRoute.of(c)?.isCurrent == true) {
                Navigator.pop(c, true);
              }
            },
          ),
          settings: const RouteSettings(name: '/settings'),
        ),
      );
      if (!mounted) return;
      if (disconnect == false) {
        await switchAccount();
        return;
      }
      if (disconnect == true) {
        try {
          await widget.forget?.call();
        } catch (_) {
          if (mounted) notice('设备未能清除保存的会话，请在系统设置中重试。');
        }
        if (mounted) Navigator.of(context).pop();
        return;
      }
      if (!was && prefs.notifications) await alerts.enable();
      update();
      return;
    }
    final exit = await showDialog<bool>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(tr('设置')),
        children: [
          ListTile(
            title: Text(tr('服务器')),
            subtitle: Text(
              s.api is Bridge ? (s.api as Bridge).base.origin : 'WebUI',
            ),
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: Text(tr('断开连接')),
            onTap: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (exit == true && mounted) {
      scaffold.currentState?.closeDrawer();
      Navigator.of(context).pop();
    }
  }

  Future<void> projects() async {
    final old = s.id;
    String term = '';
    final choices = s.projects;
    bool creating = false, waiting = false;
    String name = "";
    String? message;
    final value = await showDialog<Obj>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, refresh) => Dialog(
          alignment: Alignment.bottomCenter,
          insetPadding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 340, maxHeight: 380),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.all(10),
              children: [
                TextField(
                  onChanged: (x) => refresh(() => term = x),
                  decoration: InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: tr('搜索项目'),
                    border: InputBorder.none,
                  ),
                ),
                if (creating) ...[
                  TextField(
                    autofocus: true,
                    maxLength: 80,
                    onChanged: (v) => name = v,
                    decoration: InputDecoration(
                      labelText: tr('项目名称'),
                      errorText: message,
                    ),
                  ),
                  Row(
                    children: [
                      TextButton(
                        onPressed: waiting
                            ? null
                            : () => refresh(() => creating = false),
                        child: Text(tr('取消')),
                      ),
                      FilledButton(
                        onPressed: waiting
                            ? null
                            : () async {
                                if (name.trim().isEmpty) return;
                                refresh(() => waiting = true);
                                try {
                                  final p = await s.createProject(name.trim());
                                  if (c.mounted) Navigator.pop(c, p);
                                } catch (e) {
                                  if (c.mounted) {
                                    refresh(() {
                                      waiting = false;
                                      message = displayError(e);
                                    });
                                  }
                                }
                              },
                        child: Text(tr('创建')),
                      ),
                    ],
                  ),
                ] else ...[
                  for (final p in choices)
                    if (titleOf(p).toLowerCase().contains(term.toLowerCase()))
                      ListTile(
                        leading: const Icon(Icons.folder_outlined),
                        title: Text(titleOf(p)),
                        trailing:
                            (p['id'] != null
                                ? (p['id'] == s.project?['id'])
                                : (p['path'] == s.project?['path']))
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () => Navigator.pop(c, p),
                      ),
                  const Divider(),
                  ListTile(
                    leading: const Icon(Icons.add),
                    title: Text(tr('新建项目')),
                    onTap: () => refresh(() => creating = true),
                  ),
                  ListTile(
                    title: Text(tr('不在项目中')),
                    leading: const Icon(Icons.chat_bubble_outline),
                    onTap: () => Navigator.pop(c, <String, dynamic>{}),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    if (value != null && mounted) {
      if (s.id != old) return;
      if (old != null) choose(null);
      setState(() => s.project = value.isEmpty ? null : value);
    }
  }

  Obj? workspaceContext;
  Future<void> loadWorkspaceContext() async {
    final key = s.id, root = s.current?['cwd'] ?? s.project?['path'];
    workspaceContext = null;
    if (root == null || s.api is! WebApi) return;
    try {
      final data = await (s.api as WebApi).getJson('/api/workspace/context', {
        'cwd': root,
      });
      if (mounted &&
          key == s.id &&
          root == (s.current?['cwd'] ?? s.project?['path'])) {
        setState(() => workspaceContext = data);
      }
    } catch (_) {
      /* Not all thread roots are available to the gateway. */
    }
  }

  Future<void> permissions() async {
    final selection = s.sendContext;
    final catalog = s.api is Bridge
        ? s.api
              .call('permissionProfile/list', {
                'cwd':
                    s.current?['cwd'] ?? s.project?['path'] ?? s.config['home'],
                'limit': 100,
              })
              .catchError((Object _) => <String, dynamic>{})
        : Future.value(<String, dynamic>{});
    final mode = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(tr('权限')),
        children: [
          for (final m in accessNames.entries)
            if (m.key != 'full-access' ||
                widget.prefs?.showFullAccess != false ||
                s.access == m.key)
              ListTile(
                title: Text(m.value),
                trailing: m.key == s.access ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(c, m.key),
              ),
          FutureBuilder<Obj>(
            future: catalog,
            builder: (_, snap) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final p in rows(snap.data?['data']))
                  if (p['name'] is String && p['allowed'] == false)
                    ListTile(
                      enabled: false,
                      title: Text(p['name']),
                      subtitle: const Text('此网关不支持选择此配置'),
                    ),
              ],
            ),
          ),
        ],
      ),
    );
    if (mode == null ||
        !mounted ||
        selection != s.sendContext ||
        (s.access == mode && !s.needsFullConfirmation)) {
      return;
    }
    if (mode == 'full-access' && !await _confirmFull()) return;
    if (!mounted || selection != s.sendContext) return;
    await s.guard(() => s.setAccess(mode));
  }

  Future<bool> _confirmFull() async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(tr('为此会话开启完全访问？')),
          content: Text(
            localized(
              'Codex 将不受沙盒限制，且不再请求审批。正在执行的任务不会改变权限。',
              'Codex will run without sandbox restrictions or approval prompts. This will not change a running task.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: Text(tr('取消')),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(tr('开启完全访问')),
            ),
          ],
        ),
      ) ==
      true;

  Map<String, String> get accessNames => {
    'default': tr('请求审批'),
    'guardian-approvals': tr('自动审核'),
    'full-access': tr('完全访问'),
  };
  Future<void> models() async {
    final value = await showDialog<Obj>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(tr('模型与推理强度')),
        children: [
          for (final m in s.models)
            if (m['hidden'] != true)
              ListTile(
                title: Text(m['displayName'] ?? m['model']),
                subtitle: Wrap(
                  spacing: 5,
                  children: [
                    for (final e in rows(m['supportedReasoningEfforts']))
                      ActionChip(
                        label: Text(e['reasoningEffort']),
                        onPressed: () => Navigator.pop(c, <String, dynamic>{
                          'model': m['model'],
                          'effort': e['reasoningEffort'],
                        }),
                      ),
                  ],
                ),
                onTap: () => Navigator.pop(c, <String, dynamic>{
                  'model': m['model'],
                  'effort': m['defaultReasoningEffort'],
                }),
              ),
        ],
      ),
    );
    if (value != null && mounted) {
      setState(() {
        s.selectModel(value['model'], value['effort']);
      });
    }
  }

  Widget usageMeter() {
    final p = usage[s.id],
        window = p?['modelContextWindow'],
        tokens = p?['last']?['totalTokens'];
    if (window is! num || tokens is! num || window <= 0) {
      return const SizedBox();
    }
    final ratio = (tokens / window).clamp(0.0, 1.0);
    return Tooltip(
      message: '上下文 $tokens / $window · ${(ratio * 100).round()}%',
      child: Padding(
        padding: const EdgeInsets.all(5),
        child: SizedBox.square(
          dimension: 17,
          child: CircularProgressIndicator(
            value: ratio,
            backgroundColor: soft,
            strokeWidth: 2,
          ),
        ),
      ),
    );
  }

  Widget composer(bool mobile, double availableHeight) {
    final compact = availableHeight < 205 && attachments.isNotEmpty;
    final info =
        s.models.where((m) => m['model'] == s.model).firstOrNull ??
        (s.model == null
            ? s.models.where((m) => m['isDefault'] == true).firstOrNull
            : null);
    final name = info?['displayName'] ?? s.model ?? tr('默认模型');
    final level = s.effort ?? info?['defaultReasoningEffort'];
    final locked = _composerLocked;
    final selection = s.sendContext;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        mobile ? 8 : 20,
        6,
        mobile ? 8 : 20,
        compact
            ? 2
            : mobile
            ? 9
            : 18,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (suggestions.isNotEmpty || suggestionNote != null) menu(),
          if (mentions.isNotEmpty || _plans.contains(draftKey))
            SizedBox(
              height: 42,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  if (_plans.contains(draftKey))
                    InputChip(
                      label: Text(tr('计划模式')),
                      onDeleted: () => setState(() => _plans.remove(draftKey)),
                    ),
                  for (final token in mentions)
                    InputChip(
                      label: Text(token),
                      deleteButtonTooltipMessage: tr('移除引用'),
                      onDeleted: () => setState(() => mentions.remove(token)),
                    ),
                ],
              ),
            ),
          if (s.current == null)
            Row(
              children: [
                const SizedBox(width: 8),
                const Icon(Icons.computer_outlined, size: 16),
                Text(tr('  这台电脑  '), style: TextStyle(fontSize: 13)),
                Flexible(
                  child: TextButton.icon(
                    onPressed: locked ? null : projects,
                    icon: const Icon(Icons.folder_outlined, size: 16),
                    label: Text(
                      s.project == null ? tr('不在项目中') : titleOf(s.project!),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          Container(
            padding: EdgeInsets.fromLTRB(
              8,
              compact ? 0 : 5,
              8,
              compact ? 0 : 6,
            ),
            decoration: BoxDecoration(
              color: colors.surface,
              border: Border.all(
                color: colors.onSurface.withValues(alpha: .09),
              ),
              borderRadius: BorderRadius.circular(24),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x14000000),
                  blurRadius: 14,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_authorizeFirst && !locked)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
                    child: Text(
                      localized(
                        '请先点盾牌确认完全访问或切换权限。',
                        'Use the shield to confirm full access or change permissions first.',
                      ),
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (attachments.isNotEmpty)
                  attachmentStrip(
                    compact,
                    _busy || s.archived
                        ? null
                        : (item) => setState(() {
                            attachments.remove(item);
                            if (attachments.isEmpty) {
                              _attachments.remove(draftKey);
                            }
                          }),
                  ),
                Focus(
                  onKeyEvent: (_, e) {
                    if (e is! KeyDownEvent ||
                        e.logicalKey != LogicalKeyboardKey.enter ||
                        HardwareKeyboard.instance.isShiftPressed ||
                        !input.value.composing.isCollapsed) {
                      return KeyEventResult.ignored;
                    }
                    if (_match != null && suggestions.isNotEmpty) {
                      unawaited(pickSuggestion(suggestions[highlight]));
                      return KeyEventResult.handled;
                    }
                    if (mobile || widget.prefs?.submitOnEnter == false) {
                      return KeyEventResult.ignored;
                    }
                    unawaited(send(selection));
                    return KeyEventResult.handled;
                  },
                  child: TextField(
                    key: const Key('draft'),
                    readOnly: s.archived,
                    onChanged: draftChanged,
                    controller: input,
                    focusNode: focus,
                    minLines: 1,
                    maxLines: compact
                        ? 1
                        : MediaQuery.sizeOf(context).height -
                                  MediaQuery.viewInsetsOf(context).bottom <
                              440
                        ? 2
                        : 5,
                    style: const TextStyle(fontSize: 16),
                    decoration: InputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: compact ? 2 : 10,
                      ),
                      border: InputBorder.none,
                      hintText: s.archived
                          ? tr('归档对话仅供查看')
                          : s.externalTurn
                          ? tr('其他客户端正在执行此轮')
                          : _plans.contains(draftKey)
                          ? tr('描述需要规划的任务…')
                          : s.turn != null
                          ? tr('追加指令')
                          : s.id == null
                          ? tr('有什么可以帮你？')
                          : tr('继续提问…'),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Builder(
                      builder: (anchor) => icon(
                        Icons.add_circle_outline,
                        tr('添加附件'),
                        locked || s.externalTurn
                            ? null
                            : () => attachmentMenu(anchor),
                      ),
                    ),
                    icon(
                      s.access == 'full-access' && !s.needsFullConfirmation
                          ? Icons.warning_amber_rounded
                          : Icons.shield_outlined,
                      accessNames[s.access]!,
                      locked ? null : permissions,
                    ),
                    if (!mobile)
                      TextButton(
                        onPressed: locked ? null : permissions,
                        child: Text(
                          accessNames[s.access]!,
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    Expanded(
                      child: InkWell(
                        onTap: locked ? null : models,
                        child: SizedBox(
                          height: 40,
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                              if (level != null)
                                Text(
                                  ' $level',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xffa052de),
                                  ),
                                ),
                              const Icon(Icons.expand_more, size: 16),
                            ],
                          ),
                        ),
                      ),
                    ),
                    usageMeter(),
                    if (MediaQuery.sizeOf(context).width > 365)
                      icon(
                        Icons.mic_none,
                        tr('听写'),
                        () => notice(tr('请使用系统键盘的听写功能。')),
                      ),
                    ValueListenableBuilder(
                      valueListenable: input,
                      builder: (_, value, _) {
                        final hasContent =
                            value.text.trim().isNotEmpty ||
                            attachments.isNotEmpty;
                        final canSubmit =
                            !locked && hasContent && !_submissionBlocked;
                        if (s.externalTurn) {
                          if (!s.desktopQueueAvailable) {
                            return icon(
                              Icons.lock_outline,
                              tr('其他客户端正在执行此轮'),
                              null,
                            );
                          }
                          return FilledButton(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              backgroundColor: colors.onSurface,
                              foregroundColor: colors.surface,
                            ),
                            onPressed: canSubmit
                                ? () => send(selection, queue: true)
                                : null,
                            child: Text(localized('下一轮', 'Queue')),
                          );
                        }
                        final stop = s.canStop && (!hasContent || s.compacting);
                        void submit() {
                          if (stop) {
                            if (selection == s.sendContext) {
                              unawaited(s.guard(s.stop));
                            }
                          } else {
                            unawaited(send(selection));
                          }
                        }

                        return SizedBox.square(
                          dimension: 36,
                          child: IconButton.filled(
                            padding: EdgeInsets.zero,
                            tooltip: stop
                                ? tr('停止')
                                : s.ownsTurn
                                ? tr('追加指令')
                                : tr('发送'),
                            style: IconButton.styleFrom(
                              backgroundColor: colors.onSurface,
                              foregroundColor: colors.surface,
                              disabledBackgroundColor: colors.onSurface
                                  .withValues(alpha: .14),
                            ),
                            onPressed: stop || canSubmit ? submit : null,
                            icon: Icon(
                              stop
                                  ? Icons.stop_rounded
                                  : s.ownsTurn
                                  ? Icons.subdirectory_arrow_left
                                  : Icons.arrow_upward,
                              size: 21,
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static const _tools = {
    'review': ('Review', Icons.difference_outlined),
    'terminal': ('Terminal', Icons.terminal),
    'browser': ('Browser', Icons.public),
    'files': ('Files', Icons.folder_outlined),
    'agents': ('Subagents', Icons.account_tree_outlined),
  };
  String lastTool = 'agents';
  bool terminalMounted = false, browserMounted = false;
  Widget toolTabs() => Material(
    color: colors.surface,
    child: Column(
      children: [
        SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final key in ['launcher', 'review', lastTool])
                        TextButton(
                          style: TextButton.styleFrom(
                            backgroundColor: panel == key ? soft : null,
                            foregroundColor: colors.onSurface,
                          ),
                          onPressed: () => show(key),
                          child: Text(
                            key == 'launcher' ? tr('新标签页') : _tools[key]!.$1,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              icon(Icons.add, tr('新标签页'), () => show('launcher')),
              icon(Icons.close, tr('关闭面板'), () => show(null)),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (terminalMounted)
                Offstage(
                  offstage: panel != 'terminal',
                  child: TerminalPane(session: s, visible: panel == 'terminal'),
                ),
              if (browserMounted)
                Offstage(
                  offstage: panel != 'browser',
                  child: const BrowserPane(),
                ),
              if (panel == 'launcher')
                ListView(
                  padding: const EdgeInsets.all(12),
                  children: [
                    for (final entry in _tools.entries)
                      ListTile(
                        leading: Icon(entry.value.$2),
                        title: Text(entry.value.$1),
                        onTap: () => show(entry.key),
                      ),
                  ],
                ),
              if (panel == 'files')
                FilesPane(
                  key: ValueKey((s.id, s.project?['path'])),
                  saveFile: saveBytes,
                  session: s,
                ),
              if (panel == 'review')
                ReviewPane(key: ValueKey(s.id), session: s),
              if (panel == 'agents') right(),
            ],
          ),
        ),
      ],
    ),
  );
  Widget right() {
    final summary = panel == 'info';
    return Material(
      color: colors.surface,
      child: Column(
        children: [
          SizedBox(
            height: 52,
            child: Row(
              children: [
                const SizedBox(width: 12),
                if (child != null)
                  icon(Icons.chevron_left, tr('返回子 Agent 列表'), back),
                Expanded(
                  child: Text(
                    summary
                        ? tr('会话信息')
                        : child != null
                        ? titleOf(child!)
                        : 'Subagents',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                if (!summary)
                  icon(
                    Icons.refresh,
                    tr('刷新面板'),
                    () =>
                        child == null ? s.guard(s.loadAgents) : inspect(child!),
                  ),
                if (summary) icon(Icons.close, tr('关闭面板'), () => show(null)),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: summary
                ? ListView(
                    children: [
                      ListTile(
                        title: Text(
                          s.current == null ? tr('新对话') : titleOf(s.current!),
                        ),
                        subtitle: Text(
                          s.current?['sidebarProject']?['name'] ??
                              s.project?['name'] ??
                              tr('不在项目中'),
                        ),
                      ),
                      if (workspaceContext != null)
                        ListTile(
                          leading: const Icon(Icons.account_tree_outlined),
                          title: Text(workspaceContext!['branch'] ?? '—'),
                          subtitle: Text(
                            workspaceContext!['environment'] ?? '',
                          ),
                        ),
                      ListTile(
                        title: Text(tr('模型')),
                        subtitle: Text(
                          [s.model ?? tr('默认'), ?s.effort].join(' · '),
                        ),
                      ),
                      ListTile(
                        title: Text(tr('权限选择')),
                        subtitle: Text(accessNames[s.access]!),
                      ),
                      ListTile(
                        title: Text(tr('压缩上下文')),
                        leading: const Icon(Icons.compress),
                        enabled:
                            s.id != null && s.turn == null && !s.compacting,
                        onTap: () {
                          show(null);
                          unawaited(s.guard(s.compact));
                        },
                      ),
                      if (s.id != null)
                        ListTile(
                          title: Text(tr('会话 ID')),
                          subtitle: SelectableText(s.id!),
                        ),
                      if (usage[s.id] != null)
                        ListTile(
                          leading: usageMeter(),
                          title: Text(
                            "上下文 ${usage[s.id]?['last']?['totalTokens'] ?? '—'} / ${usage[s.id]?['modelContextWindow'] ?? '—'}",
                          ),
                        ),
                      for (final step in plans[s.id] ?? <Obj>[])
                        ListTile(
                          title: Text(step['step'] ?? ''),
                          leading: Icon(
                            step['status'] == 'completed'
                                ? Icons.check_circle_outline
                                : Icons.circle_outlined,
                          ),
                        ),
                      if (s.agents.isNotEmpty)
                        ListTile(
                          title: Text('Subagents · ${s.agents.length}'),
                          onTap: () => show('agents'),
                        ),
                      ListTile(
                        title: Text(tr('刷新会话')),
                        leading: const Icon(Icons.refresh),
                        onTap: () => s.guard(s.sync),
                      ),
                    ],
                  )
                : child != null
                ? reading
                      ? const Center(child: CircularProgressIndicator())
                      : problem != null
                      ? Center(child: Text(problem!))
                      : Transcript(
                          api: s.api,
                          thread: child!,
                          turns: detail,
                          detail:
                              widget.prefs?.conversationDetail ?? 'standard',
                          english: widget.prefs?.language == 'en',
                          earlier: readerCursor == null
                              ? null
                              : () => refreshChild(earlier: true),
                        )
                : s.agents.isEmpty
                ? Center(child: Text(tr('暂无子 Agent')))
                : ListView(
                    children: [
                      for (final a in s.agents)
                        ListTile(
                          leading: Icon(
                            Icons.circle,
                            size: 9,
                            color: status(a) == 'active'
                                ? colors.primary
                                : Colors.grey,
                          ),
                          title: Text(titleOf(a)),
                          subtitle: Text(a['agentRole'] ?? status(a) ?? ''),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => inspect(a),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget approval(Obj req) {
    final p = req['params'];
    final permissions = req['method'] == 'item/permissions/requestApproval';
    final decisions = approvalChoices(req);
    Widget button(MapEntry<String, Obj> choice) => TextButton(
      onPressed: () => s.guard(() async {
        if (p['threadId'] != s.id || !s.pending.contains(req)) return;
        final id = req['id'] as int;
        if (choice.key.contains('规则')) {
          final ok = await showDialog<bool>(
            context: context,
            builder: (c) => AlertDialog(
              title: Text(choice.key),
              content: SingleChildScrollView(
                child: SelectableText(
                  const JsonEncoder.withIndent('  ').convert(choice.value),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: Text(tr('取消')),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: Text(tr('确认')),
                ),
              ],
            ),
          );
          if (ok != true ||
              !mounted ||
              p['threadId'] != s.id ||
              !s.pending.contains(req)) {
            return;
          }
        }
        final api = s.api;
        if (api is Bridge) {
          await api.respond(id, choice.value);
        } else {
          api.answer(id, choice.value);
        }
        await s.loadPending();
      }),
      child: Text(tr(choice.key)),
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(tr('等待审批'), style: TextStyle(fontWeight: FontWeight.bold)),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 88),
              child: SingleChildScrollView(
                child: SelectableText(
                  [
                    p['reason'],
                    p['grantRoot'],
                    p['networkApprovalContext'],
                    p['command'],
                    p['cwd'],
                    if (permissions) p['permissions'],
                  ].whereType<Object>().join('\n'),
                ),
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final option in decisions.entries) button(option),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget chat(bool mobile) {
    final t = s.current;
    final subtitle = t?['sidebarProject']?['name'];
    return Column(
      children: [
        SizedBox(
          height: 52,
          child: Row(
            children: [
              const SizedBox(width: 5),
              if (mobile || !left) ...[
                Badge(
                  isLabelVisible: badge(s.threads) != null,
                  backgroundColor: s.failures.isNotEmpty
                      ? colors.error
                      : colors.primary,
                  child: icon(Icons.view_sidebar_outlined, tr('会话列表'), () {
                    if (mobile) {
                      scaffold.currentState?.openDrawer();
                    } else {
                      setLeft(true);
                    }
                  }),
                ),
                icon(Icons.search, tr('搜索'), () {
                  setState(() {
                    search = true;
                    left = true;
                  });
                  if (mobile) scaffold.currentState?.openDrawer();
                }),
              ] else
                const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: mobile
                      ? CrossAxisAlignment.center
                      : CrossAxisAlignment.start,
                  children: [
                    Text(
                      t == null ? tr('新对话') : titleOf(t),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                      ),
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle,
                        style: TextStyle(
                          color: colors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
              icon(
                Icons.info_outline,
                tr('会话信息'),
                () => show(panel == 'info' ? null : 'info'),
                selected: panel == 'info',
              ),
              icon(
                Icons.vertical_split_outlined,
                tr('子 Agent'),
                () => show(
                  panel != null && panel != 'info'
                      ? null
                      : s.agents.isNotEmpty
                      ? 'agents'
                      : 'launcher',
                ),
                selected: panel != null && panel != 'info',
              ),
              const SizedBox(width: 5),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: LayoutBuilder(
                builder: (context, b) {
                  final tiny = b.maxHeight < 290;
                  return Column(
                    children: [
                      Expanded(
                        child: t == null
                            ? Center(
                                child: Text(
                                  tr('有什么可以帮你？'),
                                  style: TextStyle(
                                    fontSize: 23,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              )
                            : s.loading && s.turns.isEmpty
                            ? const Center(child: CircularProgressIndicator())
                            : Transcript(
                                key: ValueKey(s.id),
                                api: s.api,
                                thread: t,
                                turns: s.turns,
                                detail:
                                    widget.prefs?.conversationDetail ??
                                    'standard',
                                english: widget.prefs?.language == 'en',
                                agents: s.agents,
                                onAgent: (id) {
                                  final t = s.agents
                                      .where((a) => a['id'] == id)
                                      .firstOrNull;
                                  show('agents');
                                  if (t != null) unawaited(inspect(t));
                                },
                                onFile: (path) =>
                                    previewReference(context, s, path),
                                onQuote: (text) {
                                  input.text +=
                                      '${input.text.isEmpty ? '' : '\n'}> ${text.replaceAll('\n', '\n> ')}\n';
                                  focus.requestFocus();
                                },
                                scroll: scroll,
                                earlier: s.older == null
                                    ? null
                                    : () => s.guard(s.earlier),
                              ),
                      ),
                      if (s.agents.isNotEmpty && !tiny)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () => show('agents'),
                            icon: const Icon(
                              Icons.account_tree_outlined,
                              size: 16,
                            ),
                            label: Text('${s.agents.length} 个子 Agent  ›'),
                          ),
                        ),
                      if (s.pending.isNotEmpty)
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: b.maxHeight * .35,
                          ),
                          child: SingleChildScrollView(
                            child: approval(s.pending.first),
                          ),
                        ),
                      if (s.error != null || s.offline)
                        Row(
                          children: [
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                s.error ??
                                    (s.historyCache != null
                                        ? (widget.prefs?.language == 'en'
                                              ? 'Offline · saved history'
                                              : '离线 · 正在显示本地记录')
                                        : tr('连接中断，正在重连…')),
                                maxLines: tiny ? 1 : 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.error,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            icon(Icons.refresh, tr('重新连接'), () {
                              widget.onRetryLogin?.call();
                              unawaited(
                                s.offline ? s.reconnect() : s.guard(s.sync),
                              );
                            }),
                            if (!s.offline)
                              icon(
                                Icons.close,
                                tr('关闭提示'),
                                () => setState(() => s.error = null),
                              ),
                          ],
                        )
                      else if ((s.turn != null ||
                              s.compacting ||
                              uploading ||
                              s.sending) &&
                          !tiny)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(
                            start: 8,
                            end: 8,
                            bottom: 6,
                          ),
                          child: WorkStatus(
                            uploading
                                ? tr('正在上传')
                                : s.retry ??
                                      (s.compacting
                                          ? tr('压缩中')
                                          : s.started
                                          ? workLabel(
                                                  s.turns,
                                                  s.turn,
                                                  english:
                                                      widget.prefs?.language ==
                                                      'en',
                                                ) ??
                                                tr('执行中')
                                          : tr('等待 Codex 开始')),
                            animate: s.retry == null && s.pending.isEmpty,
                          ),
                        ),
                      Flexible(
                        flex: 0,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: math.max(
                              0,
                              b.maxHeight -
                                  (s.pending.isNotEmpty
                                      ? b.maxHeight * .35
                                      : 0) -
                                  (s.error != null || s.offline ? 62 : 0) -
                                  (s.agents.isNotEmpty && !tiny ? 48 : 0) -
                                  (tiny ? 0 : 28),
                            ),
                          ),
                          child: SingleChildScrollView(
                            reverse: true,
                            child: composer(mobile, b.maxHeight),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile =
        MediaQuery.sizeOf(context).width < 800 ||
        (MediaQuery.sizeOf(context).width < 960 &&
            MediaQuery.sizeOf(context).height < 540);
    final side = !mobile && left;
    final available = MediaQuery.sizeOf(context).width - (side ? 274 : 0);
    final overlay = available < 815 || mobile;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) recheckRead();
    });
    return DropTarget(
      onDragDone: (d) {
        if (panel == null && ModalRoute.of(context)?.isCurrent == true) {
          unawaited(attach(dropped: d.files));
        }
      },
      child: Scaffold(
        onDrawerChanged: (_) => recheckRead(),
        key: scaffold,
        drawer: mobile
            ? Drawer(
                width: math.min(326, MediaQuery.sizeOf(context).width * .83),
                shape: const RoundedRectangleBorder(),
                child: SafeArea(child: nav(true)),
              )
            : null,
        body: SafeArea(
          child: Stack(
            children: [
              Row(
                children: [
                  if (side) SizedBox(width: 274, child: nav(false)),
                  Expanded(
                    child: ExcludeFocus(
                      excluding: overlay && panel != null,
                      child: ExcludeSemantics(
                        excluding: overlay && panel != null,
                        child: IgnorePointer(
                          ignoring: overlay && panel != null,
                          child: chat(mobile),
                        ),
                      ),
                    ),
                  ),
                  if (panel != null && !overlay) ...[
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragEnd: (_) {
                          panelWidths[_widthKey] = width;
                          _prefs?.setDouble(_widthKey, width);
                        },
                        onDoubleTap: () => setState(() {
                          width = 400;
                          panelWidths[_widthKey] = width;
                          _prefs?.setDouble(_widthKey, width);
                        }),
                        onHorizontalDragUpdate: (d) => setState(
                          () => width = (width - d.delta.dx).clamp(
                            270,
                            available - 540,
                          ),
                        ),
                        child: const VerticalDivider(width: 8, thickness: 1),
                      ),
                    ),
                    SizedBox(
                      width: width.clamp(270, available - 540),
                      child: panel == 'info' ? right() : toolTabs(),
                    ),
                  ],
                ],
              ),
              if (panel != null && overlay)
                Positioned.fill(child: panel == 'info' ? right() : toolTabs()),
            ],
          ),
        ),
      ),
    );
  }
}
