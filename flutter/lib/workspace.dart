import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'bridge.dart';
import 'session.dart';
import 'transcript.dart';

class Workspace extends StatefulWidget {
  const Workspace({super.key, required this.session});
  final Session session;
  @override
  State<Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<Workspace> with WidgetsBindingObserver {
  Session get s => widget.session;
  final scaffold = GlobalKey<ScaffoldState>();
  final input = TextEditingController(), scroll = ScrollController();
  final drafts = <String, String>{}, folded = <String>{};
  final focus = FocusNode();
  bool left = true, search = false, uploading = false;
  String query = '';
  String? panel;
  double width = 400;
  Obj? child;
  List<Obj> detail = [];
  String? problem;
  int selection = 0;
  bool reading = false;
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
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(keypress);
    s.removeListener(update);
    _visible?.cancel();
    input.dispose();
    scroll.dispose();
    focus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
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
    if (scaffold.currentState?.isDrawerOpen == true) {
      scaffold.currentState?.closeDrawer();
    } else if (child != null) {
      back();
    } else if (panel != null) {
      show(null);
    } else if (s.turn != null) {
      unawaited(s.guard(s.stop));
    } else {
      return false;
    }
    return true;
  }

  void back() {
    setState(() {
      selection++;
      child = null;
      detail = [];
      problem = null;
      reading = false;
    });
  }

  void show(String? next) {
    back();
    focus.unfocus();
    setState(() => panel = next);
    if (next == 'agents') unawaited(s.guard(s.loadAgents));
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
        throw StateError('子会话不匹配');
      }
      final history = await s.history(agent['id']);
      if (mounted && n == selection) {
        child = {...agent, ...row};
        detail = history.items;
      }
    } catch (e) {
      if (n == selection) problem = displayError(e);
    } finally {
      if (mounted && n == selection) setState(() => reading = false);
    }
  }

  void choose(Obj? row) {
    if (s.sending || uploading) return;
    scaffold.currentState?.closeDrawer();
    show(null);
    drafts[draftKey] = input.text;
    input.text = drafts[row?['id'] ?? '@new'] ?? '';
    if (scroll.hasClients) scroll.jumpTo(0);
    if (row == null) {
      s.fresh();
    } else {
      unawaited(s.guard(() => s.open(row)));
    }
  }

  Future<void> send() async {
    final text = input.text, key = draftKey;
    final target = s.id;
    if (s.offline ||
        s.loading ||
        s.sending ||
        s.compacting ||
        uploading ||
        text.trim().isEmpty) {
      return;
    }
    try {
      await s.send(text);
      if (!mounted) return;
      if (s.id != target && (target != null || text.trim() == '/compact')) {
        return;
      }
      if (input.text == text) {
        input.clear();
        drafts.remove(key);
      }
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (e) {
      s.error = displayError(e);
      s.emit();
    }
  }

  Future<void> attach() async {
    if (s.api is! Bridge || uploading) return;
    setState(() => uploading = true);
    try {
      final file = await openFile();
      if (file == null || !mounted) return;
      if (await file.length() > 25 * 1024 * 1024) {
        throw const FormatException('文件超过 25 MiB');
      }
      final path = await (s.api as Bridge).upload(
        file.name,
        await file.readAsBytes(),
      );
      if (mounted) {
        input.text +=
            '${input.text.isEmpty ? '' : '\n'}Attached file: ${jsonEncode(path)}';
      }
    } catch (e) {
      s.error = displayError(e);
      s.emit();
    } finally {
      if (mounted) setState(() => uploading = false);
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
    final filtered = s.threads
        .where((t) => titleOf(t).toLowerCase().contains(query.toLowerCase()))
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
    Widget thread(Obj t) => row(
      titleOf(t),
      () => choose(t),
      selected: s.id == t['id'],
      leading: badge([t], single: true),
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
                icon(Icons.view_sidebar_outlined, '收起侧栏', () {
                  if (mobile) {
                    scaffold.currentState?.closeDrawer();
                  } else {
                    setState(() => left = false);
                  }
                }),
                const Spacer(),
                icon(
                  Icons.search,
                  '搜索对话',
                  () => setState(() {
                    search = !search;
                    query = '';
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
                onChanged: (v) => setState(() => query = v),
                decoration: const InputDecoration(
                  hintText: '搜索已加载的对话',
                  isDense: true,
                ),
              ),
            ),
          row(
            '新对话',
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
                  heading('项目'),
                  for (final g in groups.entries)
                    if (g.key != null) ...[
                      row(
                        g.value.first['sidebarProject']?['name'] ??
                            s.projects
                                .where((p) => p['id'] == g.key)
                                .firstOrNull?['name'] ??
                            '项目',
                        () => setState(() {
                          if (!folded.add(g.key!)) folded.remove(g.key);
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
                    heading('对话'),
                    for (final t in groups[null]!) thread(t),
                  ],
                  if (s.cursor != null)
                    TextButton(
                      onPressed: () => s.guard(() => s.load(more: true)),
                      child: const Text('加载更早的对话'),
                    ),
                ],
              ),
            ),
          ),
          const Divider(height: 1),
          row(
            '设置',
            settings,
            leading: const Icon(Icons.settings_outlined, size: 18),
            trailing: icon(Icons.refresh, '刷新', () => s.guard(s.sync)),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Future<void> settings() async {
    final exit = await showDialog<bool>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('设置'),
        children: [
          ListTile(
            title: const Text('服务器'),
            subtitle: Text(
              s.api is Bridge ? (s.api as Bridge).base.origin : 'WebUI',
            ),
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('断开连接'),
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
    String term = '';
    final choices = s.projects;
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
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: '搜索项目',
                    border: InputBorder.none,
                  ),
                ),
                for (final p in choices)
                  if (titleOf(p).toLowerCase().contains(term.toLowerCase()))
                    ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(titleOf(p)),
                      trailing: p['path'] == s.project?['path']
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(c, p),
                    ),
                const Divider(),
                ListTile(
                  title: const Text('不在项目中'),
                  leading: const Icon(Icons.chat_bubble_outline),
                  onTap: () => Navigator.pop(c, <String, dynamic>{}),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (value != null && mounted) {
      setState(() => s.project = value.isEmpty ? null : value);
    }
  }

  Future<void> permissions() async {
    final key = s.id;
    final mode = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('权限'),
        children: [
          for (final m in accessNames.entries)
            ListTile(
              title: Text(m.value),
              trailing: m.key == s.access ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(c, m.key),
            ),
        ],
      ),
    );
    if (mode == null || !mounted || key != s.id || s.access == mode) return;
    if (mode == 'full-access') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('为此会话开启完全访问？'),
          content: const Text('Codex 将不受沙盒限制，且不再请求审批。正在执行的任务不会改变权限。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('开启完全访问'),
            ),
          ],
        ),
      );
      if (ok != true || key != s.id) return;
    }
    await s.guard(() => s.setAccess(mode));
  }

  static const accessNames = {
    'default': '请求审批',
    'guardian-approvals': '自动审核',
    'full-access': '完全访问',
  };
  Future<void> models() async {
    final value = await showDialog<Obj>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('模型与推理强度'),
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
        s.model = value['model'];
        s.effort = value['effort'];
      });
    }
  }

  Widget composer(bool mobile) {
    final info =
        s.models.where((m) => m['model'] == s.model).firstOrNull ??
        (s.model == null
            ? s.models.where((m) => m['isDefault'] == true).firstOrNull
            : null);
    final name = info?['displayName'] ?? s.model ?? '默认模型';
    final level = s.effort ?? info?['defaultReasoningEffort'];
    final locked =
        s.sending || s.loading || s.offline || uploading || s.compacting;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        mobile ? 8 : 20,
        6,
        mobile ? 8 : 20,
        mobile ? 9 : 18,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (s.current == null)
            Row(
              children: [
                const SizedBox(width: 8),
                const Icon(Icons.computer_outlined, size: 16),
                const Text('  这台电脑  ', style: TextStyle(fontSize: 13)),
                Flexible(
                  child: TextButton.icon(
                    onPressed: locked ? null : projects,
                    icon: const Icon(Icons.folder_outlined, size: 16),
                    label: Text(
                      s.project == null ? '不在项目中' : titleOf(s.project!),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          Container(
            padding: const EdgeInsets.fromLTRB(8, 5, 8, 6),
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
                Focus(
                  onKeyEvent: (_, e) {
                    if (mobile ||
                        e is! KeyDownEvent ||
                        e.logicalKey != LogicalKeyboardKey.enter ||
                        HardwareKeyboard.instance.isShiftPressed ||
                        !input.value.composing.isCollapsed) {
                      return KeyEventResult.ignored;
                    }
                    unawaited(send());
                    return KeyEventResult.handled;
                  },
                  child: TextField(
                    key: const Key('draft'),
                    controller: input,
                    focusNode: focus,
                    minLines: 1,
                    maxLines:
                        MediaQuery.sizeOf(context).height -
                                MediaQuery.viewInsetsOf(context).bottom <
                            440
                        ? 2
                        : 5,
                    style: const TextStyle(fontSize: 16),
                    decoration: InputDecoration(
                      isDense: true,
                      contentPadding: const EdgeInsets.all(10),
                      border: InputBorder.none,
                      hintText: s.turn != null
                          ? '追加指令'
                          : s.id == null
                          ? '有什么可以帮你？'
                          : '继续提问…',
                    ),
                  ),
                ),
                Row(
                  children: [
                    icon(
                      Icons.add_circle_outline,
                      '添加附件',
                      locked ? null : attach,
                    ),
                    icon(
                      s.access == 'full-access'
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
                    if (s.turn != null)
                      icon(
                        Icons.stop_rounded,
                        '停止',
                        () => s.guard(s.stop),
                        selected: true,
                      ),
                    ValueListenableBuilder(
                      valueListenable: input,
                      builder: (_, value, _) {
                        final enabled = !locked && value.text.trim().isNotEmpty;
                        return SizedBox.square(
                          dimension: 36,
                          child: IconButton.filled(
                            padding: EdgeInsets.zero,
                            tooltip: s.turn != null ? '追加指令' : '发送',
                            style: IconButton.styleFrom(
                              backgroundColor: colors.onSurface,
                              foregroundColor: colors.surface,
                              disabledBackgroundColor: colors.onSurface
                                  .withValues(alpha: .14),
                            ),
                            onPressed: enabled ? send : null,
                            icon: Icon(
                              s.turn != null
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
                  icon(Icons.chevron_left, '返回子 Agent 列表', back),
                Expanded(
                  child: Text(
                    summary
                        ? '会话信息'
                        : child != null
                        ? titleOf(child!)
                        : 'Subagents',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                if (!summary)
                  icon(
                    Icons.refresh,
                    '刷新面板',
                    () =>
                        child == null ? s.guard(s.loadAgents) : inspect(child!),
                  ),
                icon(Icons.close, '关闭面板', () => show(null)),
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
                          s.current == null ? '新对话' : titleOf(s.current!),
                        ),
                        subtitle: Text(
                          s.current?['sidebarProject']?['name'] ??
                              s.project?['name'] ??
                              '不在项目中',
                        ),
                      ),
                      ListTile(
                        title: const Text('模型'),
                        subtitle: Text(
                          [s.model ?? '默认', ?s.effort].join(' · '),
                        ),
                      ),
                      ListTile(
                        title: const Text('权限选择'),
                        subtitle: Text(accessNames[s.access]!),
                      ),
                      ListTile(
                        title: const Text('压缩上下文'),
                        leading: const Icon(Icons.compress),
                        enabled:
                            s.id != null && s.turn == null && !s.compacting,
                        onTap: () {
                          show(null);
                          unawaited(s.guard(s.compact));
                        },
                      ),
                      ListTile(
                        title: const Text('刷新会话'),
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
                      : Transcript(api: s.api, thread: child!, turns: detail)
                : s.agents.isEmpty
                ? const Center(child: Text('暂无子 Agent'))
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
    final decisions = p['availableDecisions'];
    Widget button(bool yes) => TextButton(
      onPressed: () => s.guard(() async {
        if (p['threadId'] != s.id) return;
        s.api.answer(
          req['id'],
          permissions
              ? {'permissions': yes ? p['permissions'] : {}, 'scope': 'turn'}
              : {'decision': yes ? 'accept' : 'decline'},
        );
        await s.loadPending();
      }),
      child: Text(yes ? '仅允许本次' : '拒绝'),
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('等待审批', style: TextStyle(fontWeight: FontWeight.bold)),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 88),
              child: SingleChildScrollView(
                child: SelectableText(
                  [
                    p['reason'],
                    p['command'],
                    p['cwd'],
                    if (permissions) p['permissions'],
                  ].whereType<Object>().join('\n'),
                ),
              ),
            ),
            Row(
              children: [
                if (decisions == null || decisions.contains('decline'))
                  button(false),
                if (decisions == null || decisions.contains('accept'))
                  button(true),
              ],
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
                  child: icon(Icons.view_sidebar_outlined, '会话列表', () {
                    if (mobile) {
                      scaffold.currentState?.openDrawer();
                    } else {
                      setState(() => left = true);
                    }
                  }),
                ),
                icon(Icons.search, '搜索', () {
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
                      t == null ? '新对话' : titleOf(t),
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
                '会话信息',
                () => show(panel == 'info' ? null : 'info'),
                selected: panel == 'info',
              ),
              icon(
                Icons.vertical_split_outlined,
                '子 Agent',
                () => show(panel == 'agents' ? null : 'agents'),
                selected: panel == 'agents',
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
                            ? const Center(
                                child: Text(
                                  '有什么可以帮你？',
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
                      if (s.pending.isNotEmpty && !tiny)
                        approval(s.pending.first),
                      if (s.error != null || s.offline)
                        Row(
                          children: [
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                s.error ?? '连接中断，正在重连…',
                                maxLines: tiny ? 1 : 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: colors.error,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            icon(
                              Icons.refresh,
                              '重新连接',
                              () => s.offline ? s.reconnect() : s.guard(s.sync),
                            ),
                            if (!s.offline)
                              icon(
                                Icons.close,
                                '关闭提示',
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
                          padding: const EdgeInsets.only(left: 16, bottom: 6),
                          child: Row(
                            children: [
                              const SizedBox.square(
                                dimension: 13,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.5,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                uploading
                                    ? '正在上传'
                                    : s.retry ??
                                          (s.compacting
                                              ? '压缩中'
                                              : s.started
                                              ? '执行中'
                                              : '等待 Codex 开始'),
                                style: const TextStyle(fontSize: 13),
                              ),
                            ],
                          ),
                        ),
                      Flexible(
                        flex: 0,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: b.maxHeight),
                          child: SingleChildScrollView(
                            reverse: true,
                            child: composer(mobile),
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
    final mobile = MediaQuery.sizeOf(context).width < 800;
    final side = !mobile && left;
    final available = MediaQuery.sizeOf(context).width - (side ? 274 : 0);
    final overlay = available < 815 || mobile;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) recheckRead();
    });
    return Scaffold(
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
                Expanded(child: chat(mobile)),
                if (panel != null && !overlay) ...[
                  MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onDoubleTap: () => setState(() => width = 400),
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
                    child: right(),
                  ),
                ],
              ],
            ),
            if (panel != null && overlay) Positioned.fill(child: right()),
          ],
        ),
      ),
    );
  }
}
