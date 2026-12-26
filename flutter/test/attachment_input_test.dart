import 'dart:convert';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/upload_reference.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scenario.dart';

void main() {
  test('file-only previews use the file name rather than a host path', () {
    expect(
      titleOf({
        'preview': 'Attached file: "/work/tmp/attachment-ab/report.pdf"',
      }),
      'report.pdf',
    );
    expect(
      titleOf({
        'preview':
            'before\nAttached file: "/work/tmp/attachment-ab/report.pdf"',
      }),
      'before',
    );
  });
  test('legacy truncated previews hide only WebUI upload paths', () {
    final name = 'report "draft" ${'x' * 190}.pdf';
    final path = '/fixture/tmp/attachment-abc123/$name';
    final preview = 'Attached file: ${jsonEncode(path)}'.substring(0, 180);
    expect(titleOf({'preview': preview}), startsWith('report "draft" xxx'));
    const prefix = 'Attached file: "/fixture/tmp/attachment-abc123/';
    final base = 'x' * (179 - prefix.length);
    final splitEmoji = '$prefix$base📄.pdf"'.substring(0, 180);
    expect(titleOf({'preview': splitEmoji}), '$base…');
    expect(uploadReference(preview), isNull);
    expect(titleOf({'name': preview}), preview);
    for (final text in [
      'Example: $preview',
      preview.replaceFirst('/tmp/', '/src/'),
      preview.replaceFirst('"/', '/'),
      'Attached file: "/tmp/attachment-ab/file.pdf" plus text',
    ]) {
      expect(titleOf({'preview': text}), text);
    }
  });
  const photo = '/work/tmp/attachment-ab/photo.jpg';
  const file = '/work/tmp/attachment-cd/brief.pdf';
  late Scenario api;
  late Session session;
  setUp(() {
    api = Scenario();
    session = Session(api, {});
  });
  tearDown(() async {
    session.dispose();
    await api.bus.close();
  });
  test('send only an image and steer with a mixed message', () async {
    await session.send('', images: [photo]);
    final start = api.log.singleWhere((x) => x.$1 == 'turn/start').$2;
    expect(start['input'], [
      {'type': 'localImage', 'path': photo},
    ]);
    await session.send('看看这张图', images: [photo], files: [file]);
    final steer = api.log.singleWhere((x) => x.$1 == 'turn/steer').$2;
    expect(steer['expectedTurnId'], 'live');
    expect(steer['input'], [
      {'type': 'text', 'text': '看看这张图\nAttached file: "$file"'},
      {'type': 'localImage', 'path': photo},
    ]);
  });
  test('file only and no automatic replay', () async {
    await session.send('', files: [file]);
    expect(api.log.last.$2['input'], [
      {'type': 'text', 'text': 'Attached file: "$file"'},
    ]);
  });
  test('invalid attachments never start a writer or trigger compact', () async {
    for (final action in [
      () => session.send('/compact', images: [photo]),
      () => session.send('', images: List.filled(9, photo)),
      () => session.send('test', files: ['']),
    ]) {
      await expectLater(action(), throwsA(isA<StateError>()));
    }
    expect(api.log, isEmpty);
  });
}
