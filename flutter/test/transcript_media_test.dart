import 'package:codex_webui/transcript.dart';
import 'package:codex_webui/video_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

void main() {
  testWidgets(
    'video Markdown and direct HTTPS are inert until tapped; code and plain links unchanged',
    (t) async {
      final api = Scenario();
      addTearDown(api.bus.close);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Transcript(
              api: api,
              thread: {...Scenario.main, 'cwd': '/project'},
              turns: [
                {
                  'id': 't',
                  'items': [
                    {
                      'id': 'msg',
                      'type': 'agentMessage',
                      'text':
                          '[clip](out/demo%20video.mp4)\n\n![demo](/project/sample.mov)\n\nhttps://example.org/movie.m4v?download=true\n\n[site](https://example.org/)\n\n`sample.mp4`\n\n[bad](http://invalid.test/clip.mp4)\n\n[bad](../not.mp4)',
                    },
                  ],
                },
              ],
            ),
          ),
        ),
      );
      expect(
        t.widgetList<VideoLink>(find.byType(VideoLink)).map((w) => w.source),
        [
          'out/demo video.mp4',
          '/project/sample.mov',
          'https://example.org/movie.m4v?download=true',
        ],
      );
      expect(find.text('site'), findsOneWidget);
      expect(api.log, isEmpty);
      expect(t.takeException(), isNull);
    },
  );
}
