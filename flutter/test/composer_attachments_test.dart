import 'dart:async';
import 'dart:convert';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/connections.dart';
import 'package:codex_webui/main.dart';
import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/workspace.dart';
import 'package:desktop_drop/desktop_drop.dart';
// Replace only the two existing plugins' native boundaries with in-memory fixtures.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scenario.dart';

class _Bridge extends Scenario implements Bridge {
  @override
  final Uri base;
  _Bridge([Uri? origin])
    : base = origin ?? Uri.parse('https://composer.example');
  @override
  Future<void> connect(String password, {bool setup = false}) async {}
  @override
  Future<Obj> config() async => {};
  @override
  void close() {}
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    if (method == 'thread/resume' && params['threadId'] == 'new') {
      log.add((method, params));
      return {
        'thread': {'id': 'new', 'name': '新对话'},
      };
    }
    return super.call(method, params);
  }

  final uploaded = <String>[];
  String? failUpload;
  Completer<void>? uploadWait;

  @override
  Future<String> upload(String name, List<int> bytes) async {
    uploaded.add(name);
    await uploadWait?.future;
    if (name == failUpload) {
      throw const FormatException('fixture upload failure');
    }
    return '/uploads/$name';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Photos extends ImagePickerPlatform {
  _Photos(this.selected);
  final List<XFile> selected;
  int? limit;
  ImageSource? camera;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    limit = options.limit;
    return selected;
  }

  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async {
    camera = source;
    return null;
  }
}

class _Files extends FileSelectorPlatform {
  _Files(this.selected);
  final List<XFile> selected;
  List<XTypeGroup>? filter;
  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async {
    filter = acceptedTypeGroups;
    return selected;
  }
}

void main() {
  final draft = find.byKey(const Key('draft'));
  late _Bridge api;
  late Session s;

  Future<void> start(WidgetTester t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(1200, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    api = _Bridge();
    s = Session(api, {});
    await s.load();
    await s.open(Scenario.main);
    await t.pumpWidget(MaterialApp(home: Workspace(session: s)));
    await t.pumpAndSettle();
  }

  Future<void> finish(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    s.dispose();
    await api.bus.close();
  }

  DropItem file(String name, [int size = 2048]) =>
      DropItemFile.fromData(Uint8List(size), path: name);

  Future<void> drop(WidgetTester t, List<DropItem> files) async {
    t.widget<DropTarget>(find.byType(DropTarget).first).onDragDone!(
      DropDoneDetails(
        files: files,
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await t.pump();
    await t.pump();
  }

  testWidgets(
    'file-only drop stays above the editor and uploads only on send',
    (t) async {
      await start(t);
      await drop(t, [file('notes.pdf')]);
      expect(t.widget<TextField>(draft).controller!.text, isEmpty);
      expect(api.uploaded, isEmpty);
      expect(find.text('PDF · 2 KB'), findsOneWidget);
      expect(
        t.getBottomLeft(find.text('notes.pdf')).dy,
        lessThan(t.getTopLeft(draft).dy),
      );
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      expect(api.uploaded, ['notes.pdf']);
      expect(api.log.singleWhere((e) => e.$1 == 'turn/start').$2['input'], [
        {'type': 'text', 'text': 'Attached file: "/uploads/notes.pdf"'},
      ]);
      expect(find.text('notes.pdf'), findsNothing);
      await finish(t);
    },
  );

  DropItem photo(String name) => DropItemFile.fromData(
    base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgaPj/HwAEggJ/59habAAAAABJRU5ErkJggg==',
    ),
    path: name,
  );

  testWidgets(
    'thumbnail opens zoom; remove only one; image-only start and steer',
    (t) async {
      await start(t);
      await drop(t, [photo('sky.png'), file('discard.pdf')]);
      await t.tap(find.byTooltip('移除附件：discard.pdf'));
      await t.pumpAndSettle();
      expect(find.text('discard.pdf'), findsNothing);
      await t.tap(find.bySemanticsLabel('预览：sky.png'));
      await t.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await t.tap(find.byTooltip('关闭预览'));
      await t.pumpAndSettle();
      for (final (tip, method) in [
        ('发送', 'turn/start'),
        ('追加指令', 'turn/steer'),
      ]) {
        if (method == 'turn/steer') {
          expect(find.byTooltip('停止'), findsOneWidget);
          await drop(t, [photo('sky.png')]);
        }
        await t.tap(find.byTooltip(tip));
        await t.pump();
        expect(api.log.singleWhere((e) => e.$1 == method).$2['input'], [
          {'type': 'localImage', 'path': '/uploads/sky.png'},
        ]);
        expect(find.byTooltip('移除附件：sky.png'), findsNothing);
      }
      await finish(t);
    },
  );

  testWidgets(
    'plus menu opens upward; camera is mobile only',
    (t) async {
      await start(t);
      final add = find.byTooltip('添加附件');
      await t.tap(add);
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(find.text('照片'), findsOneWidget);
      expect(
        find.text('拍照'),
        defaultTargetPlatform == TargetPlatform.iOS
            ? findsOneWidget
            : findsNothing,
      );
      final files = find.text('文件');
      expect(t.getBottomLeft(files).dy, lessThan(t.getTopLeft(add).dy));
      expect(
        (t.getCenter(add).dx -
                t.getCenter(find.byIcon(Icons.photo_outlined)).dx)
            .abs(),
        lessThan(28),
      );
      await t.tapAt(const Offset(10, 10));
      await t.pumpAndSettle();
      expect(find.text('照片'), findsNothing);
      await finish(t);
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.macOS}),
  );

  testWidgets(
    'combined size and count reject the entire extra batch, not prior attachments',
    (t) async {
      await start(t);
      await drop(t, [file('keep.pdf')]);
      await drop(t, [file('extra.pdf'), file('limit.pdf', 25 * 1024 * 1024)]);
      expect(find.text('附件总大小不能超过 25 MiB。'), findsOneWidget);
      expect(find.text('extra.pdf'), findsNothing);
      await drop(t, [
        photo('sky.png'),
        ...List.generate(7, (i) => file('extra$i.pdf')),
      ]);
      expect(find.text('最多添加 8 个附件。'), findsOneWidget);
      expect(find.text('keep.pdf'), findsOneWidget);
      expect(api.uploaded, isEmpty);
      await finish(t);
    },
  );

  testWidgets(
    'thread and account switches keep independent, in-memory attachment drafts',
    (t) async {
      const a = 'https://a.example', b = 'https://b.example';
      SharedPreferences.setMockInitialValues({
        'lastOrigin': a,
        'connections.v1': [a, b],
        'thread:$a': 'a',
        'thread:$b': 'a',
      });
      final book = await Connections.load();
      final prefs = await Preferences.load();
      await prefs.setLanguage('en');
      final clients = <_Bridge>[];
      await t.pumpWidget(
        MaterialApp(
          home: Login(
            prefs: prefs,
            book: book,
            createBridge: (url) {
              final client = _Bridge(url);
              clients.add(client);
              return client;
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      await drop(t, [file('a.pdf')]);
      await t.tap(find.text('检查项目布局').first);
      await t.pumpAndSettle();
      expect(find.text('a.pdf'), findsNothing);
      await drop(t, [file('other.pdf')]);
      await t.tap(find.text('核对发布清单').first);
      await t.pumpAndSettle();
      expect(find.text('a.pdf'), findsOneWidget);
      expect(find.text('other.pdf'), findsNothing);
      for (final (origin, expected) in [
        ('b.example', null),
        ('a.example', 'a.pdf'),
        ('b.example', 'b.pdf'),
      ]) {
        await t.tap(find.byTooltip('Switch account').first);
        await t.pumpAndSettle();
        await t.tap(find.text(origin));
        await t.pumpAndSettle();
        if (expected == null) {
          expect(find.text('a.pdf'), findsNothing);
          await drop(t, [file('b.pdf')]);
        } else {
          expect(
            find.byTooltip('Remove attachment: $expected'),
            findsOneWidget,
          );
        }
      }
      expect(clients.expand((c) => c.uploaded), isEmpty);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      for (final client in clients) {
        await client.bus.close();
      }
      prefs.dispose();
    },
  );

  testWidgets(
    'failed mixed upload and failed first turn keep the new chat draft for retry',
    (t) async {
      await start(t);
      await t.tap(find.text('新对话').first);
      await t.pumpAndSettle();
      await t.enterText(draft, 'review');
      await drop(t, [photo('converted.heic'), file('spec.pdf')]);
      api.failUpload = 'spec.pdf';
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(api.log.where((e) => e.$1 == 'turn/start'), isEmpty);
      expect(find.text('spec.pdf'), findsOneWidget);
      api.failUpload = null;
      api.failSend = true;
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(s.id, 'new');
      expect(find.text('spec.pdf'), findsOneWidget);
      expect(t.widget<TextField>(draft).controller!.text, 'review');
      expect(find.byTooltip('移除附件：converted.heic'), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'thread:${api.base.origin}',
        ),
        'new',
      );
      api.failSend = false;
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      expect(api.log.last.$1, 'turn/start');
      expect(api.log.last.$2['input'], [
        {'type': 'text', 'text': 'review\nAttached file: "/uploads/spec.pdf"'},
        {'type': 'localImage', 'path': '/uploads/converted.heic'},
      ]);
      expect(find.text('spec.pdf'), findsNothing);
      expect(t.widget<TextField>(draft).controller!.text, isEmpty);
      await finish(t);
    },
  );

  testWidgets(
    'landscape keyboard keeps toolbar, editor and thumbnail visible',
    (t) async {
      await start(t);
      await drop(t, [photo('a.png'), file('b.pdf')]);
      t.view.physicalSize = const Size(844, 390);
      t.view.viewInsets = const FakeViewPadding(bottom: 200);
      await t.enterText(draft, 'one\ntwo\nthree');
      await t.pumpAndSettle();
      expect(t.getBottomRight(find.byTooltip('发送')).dy, lessThanOrEqualTo(190));
      expect(find.byTooltip('移除附件：a.png').hitTestable(), findsOneWidget);
      expect(draft.hitTestable(), findsOneWidget);
      await t.tap(find.byTooltip('添加附件'));
      await t.pumpAndSettle();
      expect(find.text('照片').hitTestable(), findsOneWidget);
      expect(t.getBottomLeft(find.text('文件')).dy, lessThan(190));
      await finish(t);
    },
  );

  testWidgets('a steer must not silently become a new turn during upload', (
    t,
  ) async {
    await start(t);
    await s.send('start');
    await t.pump();
    await drop(t, [photo('steer.png')]);
    api.uploadWait = Completer();
    await t.tap(find.byTooltip('追加指令'));
    await t.pump();
    expect(api.uploaded, ['steer.png']);
    api.notify('turn/completed', {
      'threadId': 'a',
      'turn': {'id': 'live', 'status': 'completed'},
    });
    await t.pump();
    expect(s.turn, isNull);
    api.uploadWait!.complete();
    await t.pump();
    expect(api.log.where((e) => e.$1 == 'turn/start'), hasLength(1));
    expect(find.byTooltip('移除附件：steer.png'), findsOneWidget);
    await finish(t);
  });

  testWidgets(
    'native pickers honor source, available slots, cancellation and photo formats',
    (t) async {
      await start(t);
      final originalPhotos = ImagePickerPlatform.instance;
      final originalFiles = FileSelectorPlatform.instance;
      addTearDown(() {
        ImagePickerPlatform.instance = originalPhotos;
        FileSelectorPlatform.instance = originalFiles;
      });
      final photos = _Photos([photo('sky.png'), photo('native.heic')]);
      final files = _Files([file('notes.txt')]);
      ImagePickerPlatform.instance = photos;
      FileSelectorPlatform.instance = files;
      Future<void> pick(String name) async {
        await t.tap(find.byTooltip('添加附件'));
        await t.pumpAndSettle();
        await t.tap(find.text(name));
        await t.pumpAndSettle();
      }

      await pick('文件');
      expect(files.filter, isEmpty);
      expect(find.text('notes.txt'), findsOneWidget);
      if (defaultTargetPlatform == TargetPlatform.android) {
        await pick('拍照');
        expect(photos.camera, ImageSource.camera);
        expect(s.error, isNull);
        await pick('照片');
        expect(photos.limit, 7);
        expect(find.byTooltip('移除附件：native.png'), findsOneWidget);
      } else {
        files.selected.clear();
        files.selected.addAll(photos.selected);
        await pick('照片');
        expect(
          files.filter!.single.extensions,
          containsAll(['jpg', 'jpeg', 'png', 'gif', 'webp']),
        );
        expect(photos.limit, isNull);
      }
      expect(find.byTooltip('移除附件：sky.png'), findsOneWidget);
      expect(t.widget<TextField>(draft).controller!.text, isEmpty);
      expect(api.uploaded, isEmpty);
      await finish(t);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    'compact with attachments does not upload, start compaction or clear the editor',
    (t) async {
      await start(t);
      await drop(t, [file('keep.pdf')]);
      await t.enterText(draft, '/compact');
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      expect(api.log.where((e) => e.$1 == 'thread/compact/start'), isEmpty);
      expect(api.uploaded, isEmpty);
      expect(t.widget<TextField>(draft).controller!.text, '/compact');
      expect(find.text('keep.pdf'), findsOneWidget);
      await finish(t);
    },
  );

  testWidgets(
    'retry restores an upload progress indicator and preserves later edits',
    (t) async {
      await start(t);
      await drop(t, [file('retry.txt')]);
      api.failUpload = 'retry.txt';
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(find.text('fixture upload failure'), findsOneWidget);
      api.failUpload = null;
      api.uploadWait = Completer();
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      expect(find.text('正在上传'), findsOneWidget);
      await t.enterText(draft, 'next message');
      api.uploadWait!.complete();
      await t.pump();
      expect(t.widget<TextField>(draft).controller!.text, 'next message');
      expect(find.text('retry.txt'), findsNothing);
      await finish(t);
    },
  );

  testWidgets('drag horizontal strip with mouse to preview a text file', (
    t,
  ) async {
    await start(t);
    t.view.physicalSize = const Size(320, 600);
    t.view.viewInsets = const FakeViewPadding(bottom: 240);
    await t.pumpAndSettle();
    await drop(t, [
      file('start.pdf'),
      DropItemFile.fromData(utf8.encode('sample'), path: 'end.txt'),
    ]);
    await t.drag(
      find.text('start.pdf'),
      const Offset(-162, 0),
      kind: PointerDeviceKind.mouse,
    );
    await t.pumpAndSettle();
    expect(find.byTooltip('移除附件：end.txt').hitTestable(), findsOneWidget);
    await t.tap(find.text('end.txt'));
    await t.pumpAndSettle();
    expect(
      t.widget<SelectableText>(find.byType(SelectableText).last).data,
      contains('sample'),
    );
    await finish(t);
  });
}
