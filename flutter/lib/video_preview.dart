import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import 'bridge.dart';
import 'file_actions.dart';
import 'session.dart';

final _videoExtension = RegExp(r'\.(mp4|mov|m4v|webm)$', caseSensitive: false);
final _scheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');

Uri? _remote(String source) {
  if (!_scheme.hasMatch(source) || source.contains(RegExp(r'\s'))) return null;
  final uri = Uri.tryParse(source);
  return uri != null &&
          uri.isScheme('https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty &&
          _videoExtension.hasMatch(uri.path)
      ? uri
      : null;
}

/// Sources are already decoded for local files; don't decode them a second time.
bool isVideoPath(String path) {
  if (path.trim() != path || path.contains(RegExp(r'[\\\x00-\x1f]'))) {
    return false;
  }
  if (_scheme.hasMatch(path)) return _remote(path) != null;
  return !path.startsWith('//') &&
      !path.contains('://') &&
      !path.split('/').contains('..') &&
      _videoExtension.hasMatch(path);
}

String _text(BuildContext context, String zh, String en) =>
    Localizations.localeOf(context).languageCode == 'zh' ? zh : en;

class VideoLink extends StatelessWidget {
  const VideoLink({
    super.key,
    required this.label,
    required this.source,
    required this.api,
    required this.cwd,
  });
  final String label, source;
  final Channel api;
  final String? cwd;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final host = _remote(source)?.host;
    final title = label.isEmpty ? _text(context, '视频', 'Video') : label;
    final play = _text(context, '播放视频', 'Play video');
    return Tooltip(
      message: host == null ? '$play · $title' : '$play · $host',
      child: Material(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showVideoPreview(
            context,
            label: title,
            source: source,
            api: api,
            cwd: cwd,
          ),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 300, minHeight: 44),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [
                Icon(
                  Icons.play_circle_fill,
                  size: 24,
                  color: theme.colorScheme.primary,
                ),
                Padding(
                  padding: const EdgeInsetsDirectional.only(start: 30),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge,
                      ),
                      if (host != null)
                        Text(
                          host,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.ltr,
                          style: theme.textTheme.labelSmall,
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showVideoPreview(
  BuildContext context, {
  required String label,
  required String source,
  required Channel api,
  required String? cwd,
  Future<bool> Function(String, Uint8List) save = saveBytes,
}) async {
  final remote = _remote(source);
  final ref = cwd == null || remote != null ? null : fileReference(cwd, source);
  if (!isVideoPath(source) ||
      remote == null && (ref == null || api is! WebApi)) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _text(
            context,
            '请使用项目内的视频或 HTTPS 视频链接',
            'Use a video in this project or a direct HTTPS link.',
          ),
        ),
      ),
    );
    return;
  }
  await Navigator.of(context, rootNavigator: true).push<void>(
    MaterialPageRoute(
      builder: (_) => _Preview(
        label: label,
        remote: remote,
        path: ref,
        save: save,
        download: remote != null
            ? null
            : () => (api as WebApi).download('/api/files/download', {
                'cwd': cwd!,
                'path': ref!,
              }),
      ),
    ),
  );
}

class _Preview extends StatefulWidget {
  const _Preview({
    required this.label,
    required this.remote,
    required this.path,
    required this.save,
    required this.download,
  });
  final String label;
  final Uri? remote;
  final String? path;
  final Future<bool> Function(String, Uint8List) save;
  final Future<Uint8List> Function()? download;
  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> with WidgetsBindingObserver {
  int _generation = 0;
  Timer? _initializationTimeout;
  bool _suspended = false;
  VideoPlayerController? _player;
  Directory? _directory;
  Uint8List? _bytes;
  Object? _error;
  bool _saving = false;
  double? _scrub;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive &&
        _player?.value.isPlaying == true) {
      unawaited(_control(_player!.pause));
    }
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _suspend();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) _suspend();
  }

  void _suspend() {
    if (_suspended || _error != null) return;
    _release();
    setState(() => _suspended = true);
  }

  Future<void> _control(Future<void> Function() action) async {
    final generation = _generation;
    try {
      await action();
    } catch (error) {
      if (_generation == generation) _fail(error);
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    if (_suspended) setState(() => _suspended = false);
    try {
      final remote = widget.remote;
      final VideoPlayerController player;
      if (remote == null) {
        final bytes = _bytes ?? await widget.download!();
        if (_generation != generation) return;
        _bytes = bytes;
        // Only an allowlisted extension comes from the project. Never pass
        // the project's path or file name to a device filesystem API.
        final ext = _videoExtension.firstMatch(widget.path!)![1]!.toLowerCase();
        final directory = await Directory.systemTemp.createTemp('codex_video_');
        try {
          if (_generation != generation) return;
          final file = File('${directory.path}/preview.$ext');
          await file.writeAsBytes(bytes);
          if (_generation != generation) return;
          player = VideoPlayerController.file(file);
          _directory = directory;
        } finally {
          if (_directory != directory) await _delete(directory);
        }
      } else {
        // Hand only the validated URL to the OS player, never Bridge headers.
        player = VideoPlayerController.networkUrl(remote);
      }
      _player = player;
      _initializationTimeout = Timer(const Duration(seconds: 30), () {
        _fail(TimeoutException('Video initialization timed out'));
      });
      await player.initialize();
      if (_generation != generation) return;
      _initializationTimeout?.cancel();
      player.addListener(_checkError);
      setState(() {});
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
        await player.play();
      }
    } catch (error) {
      if (_generation == generation) _fail(error);
    }
  }

  void _checkError() {
    if (_player?.value.hasError == true) _fail(StateError('Playback failed'));
  }

  void _fail(Object error) {
    if (!mounted) return;
    _release();
    setState(() => _error = error);
  }

  Future<void> _export() async {
    setState(() => _saving = true);
    try {
      await widget.save(exportName(widget.path!), _bytes!);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(displayError(error))));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _failure() {
    final message = _bytes != null
        ? _text(
            context,
            '无法播放视频，设备可能不支持此格式。请下载后查看。',
            'Cannot play this video. The format may be unsupported. Try downloading it.',
          )
        : widget.remote != null
        ? _text(
            context,
            '无法播放视频，请检查链接、网络或视频格式。',
            'Cannot play this video. Check the link, connection or format.',
          )
        : '${_text(context, '视频下载失败', 'Download failed')}: ${displayError(_error!)}';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Text(message, textAlign: TextAlign.center),
      ),
    );
  }

  Future<void> _delete(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // The system may already have reclaimed the temporary directory.
    }
  }

  void _release() {
    _generation++;
    _scrub = null;
    _initializationTimeout?.cancel();
    final directory = _directory;
    _directory = null;
    _player?.removeListener(_checkError);
    unawaited(_player?.dispose());
    _player = null;
    if (directory != null) unawaited(_delete(directory));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final remote = widget.remote;
    return Scaffold(
      appBar: AppBar(
        leading: const BackButton(),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            if (remote != null)
              Text(
                remote.host,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textDirection: TextDirection.ltr,
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
        ),
        actions: [
          if (_bytes != null)
            IconButton(
              tooltip: _text(context, '下载文件', 'Download file'),
              icon: const Icon(Icons.download_outlined),
              onPressed: _saving ? null : _export,
            ),
        ],
      ),
      body: SafeArea(
        child: _error != null
            ? _failure()
            : _suspended
            ? Center(
                child: FilledButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.play_arrow),
                  label: Text(_text(context, '播放视频', 'Play video')),
                ),
              )
            : player == null || !player.value.isInitialized
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Expanded(
                    child: ColoredBox(
                      color: Colors.black,
                      child: InteractiveViewer(
                        minScale: 1,
                        maxScale: 4,
                        child: Center(
                          child: AspectRatio(
                            aspectRatio: player.value.aspectRatio,
                            child: VideoPlayer(player),
                          ),
                        ),
                      ),
                    ),
                  ),
                  ValueListenableBuilder(
                    valueListenable: player,
                    builder: (_, value, _) => _controls(player, value),
                  ),
                ],
              ),
      ),
    );
  }

  String _clock(Duration time) {
    String two(int n) => n.toString().padLeft(2, '0');
    final hour = time.inHours > 0 ? '${time.inHours}:' : '';
    return '$hour${two(time.inMinutes % 60)}:${two(time.inSeconds % 60)}';
  }

  Widget _controls(VideoPlayerController player, VideoPlayerValue value) {
    final pause = value.isPlaying, replay = value.isCompleted;
    final end = value.duration.inMilliseconds.toDouble();
    final ms = (_scrub ?? value.position.inMilliseconds.toDouble()).clamp(
      0.0,
      end,
    );
    final time = _clock(Duration(milliseconds: ms.round()));
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          IconButton(
            tooltip: pause
                ? _text(context, '暂停', 'Pause')
                : replay
                ? _text(context, '重播', 'Replay')
                : _text(context, '播放', 'Play'),
            onPressed: () => _control(pause ? player.pause : player.play),
            icon: Icon(
              pause
                  ? Icons.pause
                  : replay
                  ? Icons.replay
                  : Icons.play_arrow,
            ),
          ),
          Expanded(
            child: Slider(
              max: end,
              value: ms,
              semanticFormatterCallback: (v) =>
                  _clock(Duration(milliseconds: v.round())),
              onChanged: (v) => setState(() => _scrub = v),
              onChangeEnd: (v) {
                setState(() => _scrub = null);
                _control(
                  () => player.seekTo(Duration(milliseconds: v.round())),
                );
              },
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * .4,
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                '$time / ${_clock(value.duration)}',
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
