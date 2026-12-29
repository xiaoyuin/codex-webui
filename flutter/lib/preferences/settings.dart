part of '../preferences.dart';

enum _Page {
  general(
    '通用',
    'General',
    Icons.tune,
    '权限 项目 通知 发送 语言 permissions project notifications enter language',
  ),
  appearance(
    '外观',
    'Appearance',
    Icons.contrast,
    '主题 字号 语言 对话详情 theme font language conversation detail',
  ),
  config(
    '配置',
    'Configuration',
    Icons.terminal,
    '模型 推理 审批 model effort approval',
  ),
  profile('个人资料', 'Profile', Icons.person_outline, '账户 账号 退出 account logout'),
  usage('用量', 'Usage', Icons.donut_large_outlined, '额度 限制 quota limits'),
  keys('键盘快捷键', 'Keyboard shortcuts', Icons.keyboard_outlined),
  help('帮助', 'Help', Icons.help_outline),
  plugins('插件', 'Plugins', Icons.extension_outlined),
  skills('技能', 'Skills', Icons.description_outlined),
  browser('浏览器', 'Browser', Icons.language),
  computer('电脑使用', 'Computer use', Icons.computer),
  connections('连接', 'Connections', Icons.lan_outlined, '断开 disconnect'),
  cloud('云端偏好', 'Cloud preferences', Icons.cloud_outlined),
  environments('云端环境', 'Cloud environments', Icons.cloud_queue),
  review('代码审查', 'Code review', Icons.difference_outlined),
  git('Git', 'Git', Icons.account_tree_outlined),
  hooks('钩子', 'Hooks', Icons.webhook),
  worktrees('工作树', 'Worktrees', Icons.folder_copy_outlined),
  archived('已归档的对话', 'Archived chats', Icons.archive_outlined);

  const _Page(this.zh, this.en, this.icon, [this.tags = '']);
  final String zh, en, tags;
  final IconData icon;
}

/// Push as a route. [disconnect] belongs to the shell and should dismiss the
/// settings and workspace routes and close the local bridge. It is separate
/// from signing the host out of ChatGPT.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.session,
    required this.prefs,
    required this.disconnect,
    this.switchAccount,
  });
  final Session session;
  final Preferences prefs;
  final VoidCallback disconnect;
  final VoidCallback? switchAccount;
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _search = TextEditingController();
  _Page? _selected;
  Preferences get prefs => widget.prefs;
  Session get s => widget.session;
  String t(String zh, String en) => prefs.language == 'zh' ? zh : en;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([prefs, s]),
    builder: (context, _) {
      final size = MediaQuery.sizeOf(context);
      final compact =
          size.width < 720 || (size.width <= 960 && size.height <= 540);
      final page = _selected ?? _Page.general;
      final detail = compact && _selected != null;
      void back() => setState(() => _selected = null);
      return PopScope(
        canPop: !detail,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && detail) back();
        },
        child: Scaffold(
          appBar: AppBar(
            leading: detail ? BackButton(onPressed: back) : null,
            title: Text(detail ? t(page.zh, page.en) : t('设置', 'Settings')),
            actions: [
              if (widget.switchAccount != null)
                IconButton(
                  tooltip: t('切换账户', 'Switch account'),
                  icon: const Icon(Icons.switch_account_outlined),
                  onPressed: widget.switchAccount,
                ),
            ],
          ),
          body: SafeArea(
            top: false,
            child: compact
                ? (detail ? _content(page, false) : _navigation(null))
                : Row(
                    children: [
                      SizedBox(width: 256, child: _navigation(page)),
                      const VerticalDivider(width: 1),
                      Expanded(child: _content(page, true)),
                    ],
                  ),
          ),
        ),
      );
    },
  );

  Widget _navigation(_Page? selected) {
    final q = _search.text.trim().toLowerCase();
    final visible = _Page.values.where(
      (p) => '${p.zh} ${p.en} ${p.tags}'.toLowerCase().contains(q),
    );
    final groups = {
      t('个人', 'Personal'): _Page.general,
      t('集成', 'Integrations'): _Page.plugins,
      t('开发', 'Coding'): _Page.connections,
      t('归档', 'Archived'): _Page.archived,
    };
    final sections = <String, List<_Page>>{};
    for (final p in visible) {
      final label = groups.entries
          .lastWhere((e) => e.value.index <= p.index)
          .key;
      (sections[label] ??= []).add(p);
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextField(
            controller: _search,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              border: OutlineInputBorder(
                borderSide: BorderSide.none,
                borderRadius: BorderRadius.circular(12),
              ),
              hintText: t('搜索设置…', 'Search settings…'),
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: t('清除', 'Clear'),
                      onPressed: () => setState(_search.clear),
                      icon: const Icon(Icons.clear),
                    ),
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            children: [
              if (sections.isEmpty) _heading(t('没有找到结果', 'No results found')),
              for (final entry in sections.entries) ...[
                _heading(entry.key),
                for (final p in entry.value)
                  ListTile(
                    dense: true,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    leading: Icon(p.icon, size: 20),
                    title: Text(t(p.zh, p.en)),
                    trailing: selected == null
                        ? const Icon(Icons.chevron_right, size: 18)
                        : null,
                    selected: p == selected,
                    selectedTileColor: Theme.of(
                      context,
                    ).colorScheme.secondaryContainer,
                    onTap: () {
                      FocusScope.of(context).unfocus();
                      setState(() => _selected = p);
                    },
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _heading(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
    child: Text(
      title,
      style: Theme.of(context).textTheme.labelLarge?.copyWith(
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );

  Widget _content(_Page page, bool wide) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 720),
      child: ListView(
        key: ValueKey(page),
        padding: EdgeInsets.fromLTRB(wide ? 24 : 4, 4, wide ? 24 : 4, 32),
        children: [
          if (wide)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                t(page.zh, page.en),
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ),
          ..._rows(page),
        ],
      ),
    ),
  );

  Widget _info(String label, String value) =>
      ListTile(title: Text(label), subtitle: Text(value));
  Future<void> _save(Future<void> result) async {
    try {
      await result;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t('无法保存设置', 'Could not save settings'))),
        );
      }
    }
  }

  Widget _options<T>(
    T selected,
    Map<T, String> items,
    Future<void> Function(T) update,
  ) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Wrap(
      spacing: 8,
      children: [
        for (final item in items.entries)
          ChoiceChip(
            label: Text(item.value),
            selected: item.key == selected,
            onSelected: (_) => _save(update(item.key)),
          ),
      ],
    ),
  );

  List<Widget> get _language => [
    _heading(t('界面语言', 'Language')),
    _options(prefs.usesSystemLanguage ? 'system' : prefs.language, {
      'system': t('跟随系统', 'System default'),
      'zh': '简体中文',
      'en': 'English',
    }, prefs.setLanguage),
  ];
  String get _access => switch (s.access) {
    'default' => t('请求审批', 'Ask for approval'),
    'guardian-approvals' => t('自动审核', 'Approve for me'),
    'full-access' => t('完全访问', 'Full access'),
    _ => s.access,
  };
  Future<void> _visibility(bool enabled) async {
    if (enabled &&
        !await _confirm(
          context,
          t,
          t('显示完全访问选项？', 'Show full access?'),
          t(
            '选中完全访问后，Codex 可在主机上读写任意文件、执行命令并联网，无需逐次审批。此处只显示选项，不授予权限。',
            'When selected, Codex can change files anywhere on the host, run commands and access the internet without approval. This only shows the option.',
          ),
        )) {
      return;
    }
    if (!mounted) return;
    if (!enabled && s.access == 'full-access') {
      try {
        await s.setAccess('default');
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                t(
                  '无法切换为请求审批，请先检查当前会话。',
                  'Could not switch to approval mode. Check the current chat.',
                ),
              ),
            ),
          );
        }
        return;
      }
      if (!mounted || s.access == 'full-access') return;
    }
    await _save(prefs.setShowFullAccess(enabled));
  }

  static final _docs = Uri.parse('https://developers.openai.com/codex/');
  Future<void> _openDocs() async {
    try {
      if (await launchUrl(_docs, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      /* Offer a selectable link instead. */
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(t('在浏览器中打开', 'Open in a browser')),
        content: SelectableText('$_docs'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: Text(t('关闭', 'Close')),
          ),
        ],
      ),
    );
  }

  List<Widget> _rows(_Page page) {
    final fallback = t('系统默认', 'System default');
    final none = t('无', 'None'), unset = t('未配置', 'Not configured');
    final server = s.api is Bridge ? (s.api as Bridge).base.origin : 'WebUI';
    // WebUI shows defaults here, not a live inventory. The bridge does not
    // expose configuration or plugin/skill management RPCs.
    List<Widget> defaults(List<Widget> values) => [
      _heading(
        t(
          '网页端默认值 · 只读，非主机实时配置',
          'WebUI defaults · read-only, not live host settings',
        ),
      ),
      ...values,
    ];
    switch (page) {
      case _Page.general:
        return [
          _heading(t('权限', 'Permissions')),
          SwitchListTile(
            title: Text(t('完全访问', 'Full access')),
            subtitle: Text(
              t('在输入框中显示不受限制的权限选项', 'Show unrestricted access in the composer'),
            ),
            value: prefs.showFullAccess,
            onChanged: _visibility,
          ),
          _info(t('当前模式', 'Selected mode'), _access),
          _info(
            t('项目', 'Project'),
            s.current?['projectless'] == true
                ? t('无项目', 'No project')
                : s.current?['cwd'] ??
                      s.project?['path'] ??
                      s.config['home'] ??
                      fallback,
          ),
          const Divider(),
          SwitchListTile(
            title: Text(t('任务通知', 'Task notifications')),
            subtitle: Text(
              t(
                '任务完成时提醒我，需允许系统通知。',
                'Notify me when a task completes. System permission is required.',
              ),
            ),
            value: prefs.notifications,
            onChanged: (v) => _save(prefs.setNotifications(v)),
          ),
          SwitchListTile(
            title: Text(t('按 Enter 发送', 'Submit on Enter')),
            subtitle: Text(
              t('使用 Shift + Enter 换行', 'Use Shift + Enter for a new line'),
            ),
            value: prefs.submitOnEnter,
            onChanged: (v) => _save(prefs.setSubmitOnEnter(v)),
          ),
          ..._language,
        ];
      case _Page.appearance:
        return [
          _heading(t('主题', 'Theme')),
          _options(prefs.themeMode, {
            ThemeMode.system: t('跟随系统', 'System'),
            ThemeMode.light: t('浅色', 'Light'),
            ThemeMode.dark: t('深色', 'Dark'),
          }, prefs.setThemeMode),
          _heading(t('对话详情', 'Conversation detail')),
          _options(prefs.conversationDetail, {
            'compact': t('简洁', 'Compact'),
            'standard': t('标准', 'Standard'),
            'detailed': t('详细', 'Detailed'),
          }, prefs.setConversationDetail),
          ..._language,
          _heading('${t('字号', 'Font size')} · ${prefs.fontSize.round()}'),
          Slider(
            min: 12,
            max: 24,
            divisions: 12,
            value: prefs.fontSize,
            onChanged: (v) => _save(prefs.setFontSize(v)),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              t('示例消息：今天要做什么？', 'Preview: What shall we work on?'),
              style: TextStyle(fontSize: prefs.fontSize),
            ),
          ),
        ];
      case _Page.config:
        final model = s.models
            .where(
              (m) => s.model == null
                  ? m['isDefault'] == true
                  : m['model'] == s.model,
            )
            .firstOrNull;
        return [
          _info(
            t('模型', 'Model'),
            model?['displayName'] ?? s.model ?? model?['model'] ?? fallback,
          ),
          _info(
            t('推理强度', 'Reasoning effort'),
            s.effort ?? model?['defaultReasoningEffort'] ?? fallback,
          ),
          _info(t('审批', 'Approval'), _access),
          _info(t('网络搜索', 'Web search'), t('自动', 'Automatic')),
        ];
      case _Page.profile:
      case _Page.usage:
        return [
          _AccountView(
            session: s,
            builder: (context, account) => _accountPanel(
              context,
              account,
              page == _Page.usage,
              t,
              widget.disconnect,
            ),
          ),
        ];
      case _Page.keys:
        return [
          _heading(t('输入框', 'Composer')),
          if (prefs.submitOnEnter) _info(t('发送', 'Send'), 'Enter'),
          _info(
            t('换行', 'New line'),
            prefs.submitOnEnter ? 'Shift + Enter' : 'Enter',
          ),
          _heading(t('网页端快捷键', 'WebUI shortcuts')),
          _info(t('新对话', 'New chat'), '⌘ / Ctrl + K'),
          _info(t('切换底部面板', 'Toggle bottom panel'), '⌘ / Ctrl + J'),
        ];
      case _Page.help:
        return [
          ListTile(
            leading: const Icon(Icons.menu_book_outlined),
            title: Text(t('Codex 文档', 'Codex documentation')),
            subtitle: Text('$_docs'),
            trailing: const Icon(Icons.open_in_new),
            onTap: _openDocs,
          ),
          ListTile(
            leading: const Icon(Icons.keyboard_outlined),
            title: Text(t('键盘快捷键', 'Keyboard shortcuts')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => setState(() => _selected = _Page.keys),
          ),
          _info(
            t('连接排查', 'Connection help'),
            t(
              '远程连接请使用 HTTPS。手机上的 localhost 指手机自身，不是运行 Codex 的电脑。',
              'Use HTTPS for remote connections. On a phone, localhost points to the phone, not the computer running Codex.',
            ),
          ),
          _info(
            t('任务通知', 'Task notifications'),
            t(
              '请在通用设置和系统通知设置中允许提醒。断开连接后，客户端无法接收任务事件。',
              'Enable notifications in General and in system settings. The client cannot receive task events while disconnected.',
            ),
          ),
        ];
      case _Page.plugins:
        return defaults([
          _info(t('已安装插件', 'Installed plugins'), none),
          _info(t('插件来源', 'Plugin sources'), unset),
        ]);
      case _Page.skills:
        return defaults([_info(t('已安装技能', 'Installed skills'), unset)]);
      case _Page.browser:
        return defaults([
          _info(t('浏览器访问', 'Browser access'), unset),
          _info(
            t('网络访问', 'Network access'),
            t('继承权限设置', 'Inherited from permissions'),
          ),
        ]);
      case _Page.computer:
        return defaults([_info(t('电脑使用', 'Computer use'), unset)]);
      case _Page.connections:
        return [
          _info(t('服务器', 'Server'), server),
          _info(
            t('连接状态', 'Connection status'),
            s.offline ? t('离线', 'Offline') : t('已连接', 'Connected'),
          ),
          _disconnect(context, t, widget.disconnect),
          ...defaults([_info(t('已连接的服务', 'Connected services'), none)]),
        ];
      case _Page.cloud:
        return defaults([
          _info(t('差异视图', 'Diff view'), t('统一', 'Unified')),
          _info(t('分支格式', 'Branch format'), t('默认', 'Default')),
        ]);
      case _Page.environments:
        return defaults([_info(t('环境', 'Environments'), none)]);
      case _Page.review:
        return defaults([_info(t('审查说明', 'Review instructions'), unset)]);
      case _Page.git:
        return defaults([_info(t('Git 集成', 'Git integration'), fallback)]);
      case _Page.hooks:
        return defaults([_info(t('已配置的钩子', 'Configured hooks'), none)]);
      case _Page.worktrees:
        return defaults([
          _info(t('工作树行为', 'Worktree behavior'), t('默认', 'Default')),
        ]);
      case _Page.archived:
        return [_Archive(key: ObjectKey(s), session: s, t: t, prefs: prefs)];
    }
  }
}
