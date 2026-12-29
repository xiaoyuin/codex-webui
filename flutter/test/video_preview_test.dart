import 'dart:async';
import 'dart:io';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/file_actions.dart';
import 'package:codex_webui/files_review/tree.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/transcript.dart';
import 'package:codex_webui/video_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
// Use the plugin's test seam without invoking any device or network APIs.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _Player extends VideoPlayerPlatform {
  final sources = <DataSource>[];
  bool holdInitialization = false;
  late final events = StreamController<VideoEvent>();
  var plays = 0, pauses = 0, disposals = 0;
  var position = Duration.zero;
  @override
  Future<void> init() async {}
  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    sources.add(options.dataSource);
    if (holdInitialization) return 1;
    events.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        size: const Size(640, 360),
        duration: const Duration(seconds: 90),
      ),
    );
    return 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => events.stream;
  @override
  Widget buildView(int playerId) => const SizedBox.expand(key: Key('video'));
  @override
  Future<void> play(int playerId) async => plays++;
  @override
  Future<void> pause(int playerId) async => pauses++;
  @override
  Future<void> dispose(int playerId) async {
    disposals++;
    await events.close();
  }

  @override
  Future<void> seekTo(int playerId, Duration value) async => position = value;
  @override
  Future<Duration> getPosition(int playerId) async => position;
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    int playerId,
    bool prevent,
  ) async {}
}

class _Api implements Channel, WebApi {
  final downloads = <(String, Map<String, String>)>[];
  final pending = Completer<Uint8List>();
  @override
  Stream<Obj> get events => const Stream.empty();
  @override
  Future<Obj> getJson(
    String path, [
    Map<String, String> query = const {},
  ]) async => {
    'folders': [],
    'files': [
      {'name': 'clip.webm', 'path': '/project/clip.webm'},
    ],
  };
  @override
  Future<Uint8List> download(String path, Map<String, String> query) {
    downloads.add((path, query));
    return pending.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _chip(
  WidgetTester t,
  _Api api,
  String source, {
  String? cwd = '/project',
  double width = 90,
}) async {
  await t.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: SizedBox(
          width: width,
          child: Text.rich(
            TextSpan(
              children: [
                WidgetSpan(
                  child: VideoLink(
                    label: 'A long descriptive video label',
                    source: source,
                    api: api,
                    cwd: cwd,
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

// Flush asynchronous directory, file and plugin operations across the
// real I/O event loop and the widget test's fake clock.
Future<void> _flushIO(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 80));
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  await t.pump();
}

void main() {
  late _Player player;
  setUp(() {
    final original = VideoPlayerPlatform.instance;
    addTearDown(() => VideoPlayerPlatform.instance = original);
    VideoPlayerPlatform.instance = player = _Player();
  });

  for (final thread in <Obj>[
    {'id': 'a', 'projectless': true, 'cwd': '/project'},
    {
      'id': 'b',
      'workspaceKind': 'projectless',
      'sidebarProject': {'path': '/project'},
    },
  ]) {
    testWidgets(
      'projectless video blocks ${thread.keys.last} but plays HTTPS',
      (t) async {
        const url = 'https://media.example/v.mp4';
        final api = _Api();
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Transcript(
                api: api,
                thread: thread,
                turns: const [
                  {
                    'id': 't',
                    'items': [
                      {
                        'id': 'msg',
                        'type': 'agentMessage',
                        'text': '[local](clip.mp4)\n\n[remote]($url)',
                      },
                    ],
                  },
                ],
              ),
            ),
          ),
        );
        await t.tap(find.text('local'));
        await t.pump();
        expect(api.downloads, isEmpty);
        expect(
          find.textContaining('Use a video in this project'),
          findsOneWidget,
        );
        await t.tap(find.text('remote'));
        await t.pump();
        expect(player.sources.single.uri, url);
        expect(api.downloads, isEmpty);
      },
    );
  }

  testWidgets(
    'direct HTTPS shows host, plays only on tap without credentials, seeks and replays',
    (t) async {
      final api = _Api();
      const url = 'https://media.example/v.mp4?signature=abc';
      await _chip(t, api, url, cwd: null);
      expect(find.text('media.example'), findsOneWidget);
      expect(player.sources, isEmpty);
      await t.tap(find.byType(VideoLink));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(api.downloads, isEmpty);
      expect(player.sources.single.uri, url);
      expect(player.sources.single.httpHeaders, isEmpty);
      expect(player.plays, 1);
      expect(find.text('00:00 / 01:30'), findsOneWidget);
      expect(
        t.getSize(find.byKey(const Key('video'))).aspectRatio,
        closeTo(16 / 9, .001),
      );
      expect(
        find.ancestor(
          of: find.byKey(const Key('video')),
          matching: find.byType(InteractiveViewer),
        ),
        findsOneWidget,
      );
      final pauses = player.pauses;
      await t.tap(find.byTooltip('Pause'));
      await t.pump();
      expect(player.pauses, greaterThan(pauses));
      final slider = find.byType(Slider);
      final drag = await t.startGesture(t.getCenter(slider));
      await drag.moveBy(const Offset(-60, 0));
      await t.pump();
      expect(
        player.position,
        Duration.zero,
        reason: 'only commit the final seek',
      );
      await drag.moveBy(const Offset(60, 0));
      await drag.up();
      await t.pumpAndSettle();
      expect(player.position.inSeconds, closeTo(45, 1));
      player.events.add(VideoEvent(eventType: VideoEventType.completed));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Replay'));
      await t.pump();
      expect(player.position, Duration.zero);
      expect(player.plays, 2);
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      expect(find.byType(BackButton), findsNothing);
      // StreamSubscription.cancel can complete outside the fake clock.
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await t.pump();
      expect(player.disposals, 1);
    },
  );
  testWidgets('plays downloaded bytes only from a private disposable file', (
    t,
  ) async {
    final api = _Api();
    await _chip(t, api, 'sub/private movie.MOV');
    await t.tap(find.byType(VideoLink));
    await t.pump();
    final bytes = Uint8List.fromList([1, 2, 3]);
    api.pending.complete(bytes);
    await _flushIO(t);
    expect(player.sources.single.sourceType, DataSourceType.file);
    final file = File.fromUri(Uri.parse(player.sources.single.uri!));
    expect(file.path, endsWith('.mov'));
    expect(file.path, isNot(contains('private movie')));
    expect(file.readAsBytesSync(), bytes);
    expect(player.plays, 1);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await _flushIO(t);
    expect(player.disposals, 1);
    expect(file.parent.existsSync(), isFalse);
  });

  testWidgets(
    'Files plays videos, removes failed media and still exports original bytes',
    (t) async {
      final api = _Api();
      final session = Session(api, {})
        ..current = {'id': 'a', 'cwd': '/project'};
      addTearDown(session.dispose);
      String? saved;
      Uint8List? exported;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FilesPane(
              session: session,
              saveFile: (name, bytes) async {
                saved = name;
                exported = bytes;
                return true;
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(api.downloads, isEmpty);
      await t.tap(find.text('clip.webm'));
      await t.pump();
      final data = Uint8List.fromList([1, 2, 3]);
      api.pending.complete(data);
      await _flushIO(t);
      expect(player.plays, 1);
      final file = File.fromUri(Uri.parse(player.sources.single.uri!));
      player.events.addError(
        PlatformException(code: 'decoder', message: 'unsupported format'),
      );
      await _flushIO(t);
      expect(player.disposals, 1);
      expect(file.parent.existsSync(), isFalse);
      expect(find.textContaining('Cannot play'), findsOneWidget);
      await t.tap(find.byTooltip('Download file'));
      await t.pumpAndSettle();
      expect(api.downloads, hasLength(1));
      expect(saved, 'clip.webm');
      expect(exported, data);
    },
  );

  testWidgets(
    'file references use video preview and show download errors in Chinese',
    (t) async {
      final api = _Api();
      final session = Session(api, {})
        ..current = {'id': 'a', 'cwd': '/project'};
      addTearDown(session.dispose);
      await t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          supportedLocales: const [Locale('zh')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => previewReference(
                  context,
                  session,
                  'file:/private/movie.mp4',
                ),
                child: const Text('file'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('file'));
      await t.pump();
      expect(api.downloads, isEmpty);
      final context = t.element(find.text('file'));
      unawaited(previewReference(context, session, 'clip.mp4'));
      await t.pump();
      api.pending.completeError(const FormatException('HTTP 403'));
      await t.pumpAndSettle();
      expect(find.textContaining('视频下载失败'), findsOneWidget);
      expect(find.textContaining('HTTP 403'), findsOneWidget);
      expect(player.sources, isEmpty);
    },
  );

  testWidgets(
    'app background releases playback and does not restart on resume',
    (t) async {
      await _chip(t, _Api(), 'https://media.example/clip.mp4');
      await t.tap(find.byType(VideoLink));
      await t.pumpAndSettle();
      expect(player.plays, 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _flushIO(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(player.disposals, 1);
      expect(player.plays, 1);
      expect(find.text('Play video'), findsOneWidget);
    },
  );

  testWidgets(
    'narrow chip is lazy, checks workspace and ignores late downloads after Back',
    (t) async {
      final api = _Api();
      for (final source in [
        '/outside/demo.mp4',
        'file:/tmp/a.mov',
        'http://host/x.mp4',
      ]) {
        await _chip(t, api, source);
        await t.tap(find.byType(VideoLink));
        await t.pumpAndSettle();
        expect(api.downloads, isEmpty);
        expect(find.byType(BackButton), findsNothing);
      }
      await _chip(t, api, 'sub/猫.mov');
      expect(api.downloads, isEmpty);
      await t.tap(find.byType(VideoLink));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(api.downloads.single.$1, '/api/files/download');
      expect(api.downloads.single.$2, {
        'cwd': '/project',
        'path': '/project/sub/猫.mov',
      });
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      api.pending.complete(Uint8List(8));
      await t.pump();
      expect(find.byType(VideoLink), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'back during native initialization releases the player immediately',
    (t) async {
      player.holdInitialization = true;
      await _chip(t, _Api(), 'https://media.example/clip.mp4');
      await t.tap(find.byType(VideoLink));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(player.sources, hasLength(1));
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      await _flushIO(t);
      expect(player.disposals, 1);
      expect(player.plays, 0);
    },
  );

  testWidgets(
    'chip stays tappable in a very narrow column; signed URLs are not leaked on failure',
    (t) async {
      player.holdInitialization = true;
      await _chip(
        t,
        _Api(),
        'https://video.example/test.mp4?secret=999',
        width: 40,
      );
      expect(t.takeException(), isNull);
      await t.tap(find.byType(VideoLink));
      await t.pump();
      player.events.addError(
        PlatformException(code: 'network', message: 'URL error: secret=999'),
      );
      await _flushIO(t);
      expect(find.textContaining('Cannot play'), findsOneWidget);
      expect(find.textContaining('secret=999'), findsNothing);
      expect(player.disposals, 1);
    },
  );

  test('recognizes local video paths and direct HTTPS videos only', () {
    for (final source in [
      'clips/测试 #1.MOV',
      '/project/demo.m4v',
      './clip.webm',
      'https://media.example/test%20video.Mp4?token=123#t=1',
    ]) {
      expect(isVideoPath(source), isTrue, reason: source);
    }
    for (final source in [
      'clip.mp4.txt',
      '../escape.mp4',
      '//host/movie.mov',
      r'\\host\movie.mov',
      'http://host/movie.mp4',
      'file:///tmp/a.mp4',
      'file:/tmp/a.mp4',
      'data:video/mp4,abc.mp4',
      'https:/clip.mp4',
      'https://bad host/clip.mp4',
      'https://a:b@host/movie.mp4',
      'https://host/movie.txt?name=movie.mp4',
    ]) {
      expect(isVideoPath(source), isFalse, reason: source);
    }
  });
}
