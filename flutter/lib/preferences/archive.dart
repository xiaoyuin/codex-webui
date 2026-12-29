part of '../preferences.dart';

/// Keep archive browsing independent of the active chat and its draft.
class _Archive extends StatefulWidget {
  const _Archive({
    super.key,
    required this.session,
    required this.prefs,
    required this.t,
  });
  final Session session;
  final Preferences prefs;
  final _Translate t;
  @override
  State<_Archive> createState() => _ArchiveState();
}

class _ArchiveState extends State<_Archive> {
  late Future<List<Obj>> result;
  @override
  void initState() {
    super.initState();
    result = widget.session.searchThreads('', archived: true);
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    return FutureBuilder<List<Obj>>(
      future: result,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const LinearProgressIndicator();
        }
        final items = snapshot.data ?? [];
        return Column(
          children: [
            ListTile(
              title: Text(
                snapshot.hasError || widget.session.offline
                    ? t('无法加载归档', 'Could not load archives')
                    : items.isEmpty
                    ? t('没有归档对话', 'No archived chats')
                    : t('仅供查看', 'Read only'),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: t('刷新', 'Refresh'),
                onPressed: widget.session.offline
                    ? null
                    : () => setState(
                        () => result = widget.session.searchThreads(
                          '',
                          archived: true,
                        ),
                      ),
              ),
            ),
            for (final row in items)
              ListTile(
                title: Text(
                  titleOf(row),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: widget.session.offline
                    ? null
                    : () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _ArchivedChat(
                            session: widget.session,
                            thread: row,
                            prefs: widget.prefs,
                            t: t,
                          ),
                        ),
                      ),
              ),
          ],
        );
      },
    );
  }
}

class _ArchivedChat extends StatefulWidget {
  const _ArchivedChat({
    required this.session,
    required this.prefs,
    required this.thread,
    required this.t,
  });
  final Session session;
  final Preferences prefs;
  final Obj thread;
  final _Translate t;
  @override
  State<_ArchivedChat> createState() => _ArchivedChatState();
}

class _ArchivedChatState extends State<_ArchivedChat> {
  List<Obj> turns = [];
  String? cursor;
  bool busy = false, failed = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (busy) return;
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      final page = await widget.session.history(
        widget.thread['id'],
        before: cursor,
      );
      if (!mounted) return;
      turns = {
        for (final turn in [...page.items, ...turns]) turn['id']: turn,
      }.values.toList();
      cursor = page.next == cursor ? null : page.next;
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(titleOf(widget.thread))),
    body: SafeArea(
      child: Column(
        children: [
          if (busy) const LinearProgressIndicator(),
          if (failed)
            TextButton(
              onPressed: _load,
              child: Text(widget.t('加载失败，重试', 'Load failed. Retry')),
            ),
          if (turns.isEmpty && !busy && !failed)
            Text(widget.t('暂无消息', 'No messages')),
          Expanded(
            child: Transcript(
              api: widget.session.api,
              thread: widget.thread,
              detail: widget.prefs.conversationDetail,
              english: widget.prefs.language == 'en',
              turns: turns,
              earlier: cursor == null || busy || failed ? null : _load,
            ),
          ),
        ],
      ),
    ),
  );
}
