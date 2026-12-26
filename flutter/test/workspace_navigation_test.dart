import 'dart:async';
import 'dart:convert';

import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/session.dart';
import 'package:codex_webui/workspace.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'scenario.dart';

class _NavigationBridge extends Scenario implements Bridge {
  @override
  final base = Uri.parse('https://navigation.example');
  Completer<Obj>? read;
  final uploads = <String>[];

  @override
  Future<Obj> call(String method, [Obj params = const {}]) {
    if (method == 'thread/read' && params['threadId'] == 'a' && read != null) {
      log.add((method, params));
      return read!.future;
    }
    return super.call(method, params);
  }

  @override
  Future<String> upload(String name, List<int> bytes) async {
    uploads.add(name);
    return '/uploads/$name';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final draft = find.byKey(const Key('draft'));
  late _NavigationBridge api;
  late Session session;
  late Map<String, String> drafts;
  late AttachmentDrafts attachments;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    api = _NavigationBridge();
    session = Session(api, {});
    drafts = {'@new': 'new only', 'a': 'thread only'};
    attachments = AttachmentDrafts();
  });

  Future<void> start(WidgetTester t, {bool settle = true}) async {
    t.view.physicalSize = const Size(1200, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await session.load();
    await t.pumpWidget(
      MaterialApp(
        home: Workspace(
          session: session,
          accountDrafts: drafts,
          attachmentDrafts: attachments,
        ),
      ),
    );
    await t.pump();
    if (settle) await t.pumpAndSettle();
  }

  Future<void> finish(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    session.dispose();
    await api.bus.close();
  }

  TextEditingController editor(WidgetTester t) =>
      t.widget<TextField>(draft).controller!;

  Future<void> photo(WidgetTester t, String name) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgaPj/HwAEggJ/59habAAAAABJRU5ErkJggg==',
    );
    t.widget<DropTarget>(find.byType(DropTarget).first).onDragDone!(
      DropDoneDetails(
        files: [DropItemFile.fromData(png, path: name)],
        localPosition: Offset.zero,
        globalPosition: Offset.zero,
      ),
    );
    await t.pumpAndSettle();
    expect(find.byTooltip('移除附件：$name'), findsOneWidget);
  }

  testWidgets('a stale failure cannot roll back newer new-chat edits', (
    t,
  ) async {
    await start(t);
    api.read = Completer();
    await t.tap(find.text('核对发布清单').first);
    await t.pump();
    await t.enterText(draft, 'keep with A');
    await t.tap(find.text('新对话').first);
    await t.pumpAndSettle();
    await t.enterText(draft, 'newer new draft');
    api.read!.completeError(const FormatException('stale'));
    await t.pumpAndSettle();
    expect(session.error, isNull);
    expect(session.id, isNull);
    expect(editor(t).text, 'newer new draft');
    expect(drafts['a'], 'keep with A');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('thread:${api.base.origin}'), isNull);
    await finish(t);
  });

  testWidgets('successful open leaves edits made during the read in place', (
    t,
  ) async {
    await start(t);
    api.read = Completer();
    await t.tap(find.text('核对发布清单').first);
    await t.pump();
    await t.enterText(draft, 'edited before success');
    final value = editor(t).value;
    api.read!.complete({'thread': Scenario.main});
    await t.pumpAndSettle();
    expect(session.id, 'a');
    expect(session.error, isNull);
    expect(editor(t).value, value);
    expect(drafts['@new'], 'new only');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('thread:${api.base.origin}'), 'a');
    await finish(t);
  });

  testWidgets('a missing saved thread falls back to the new draft', (t) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('thread:${api.base.origin}', 'unlisted');
    await start(t);
    expect(session.id, isNull);
    expect(editor(t).text, 'new only');
    await t.tap(find.text('核对发布清单').first);
    await t.pumpAndSettle();
    expect(drafts['@new'], 'new only');
    await finish(t);
  });

  testWidgets('failed saved thread restore keeps both account drafts', (
    t,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final key = 'thread:${api.base.origin}';
    await prefs.setString(key, 'a');
    api.read = Completer();
    await start(t, settle: false);
    expect(session.id, 'a');
    expect(editor(t).text, 'thread only');
    await t.enterText(draft, '/ini');
    await t.pump();
    expect(find.byKey(const Key('mention:init')), findsOneWidget);
    api.read!.completeError(const FormatException('cannot restore'));
    await t.pumpAndSettle();
    expect(session.error, 'cannot restore');
    expect(session.id, isNull);
    expect(editor(t).text, 'new only');
    expect(drafts['a'], '/ini');
    expect(find.byKey(const Key('mention:init')), findsNothing);
    expect(prefs.getString(key), 'a');
    expect(api.log.where((e) => e.$1 == 'turn/start'), isEmpty);
    await finish(t);
  });

  testWidgets('failed open cannot pair thread edits with the new chat image', (
    t,
  ) async {
    await start(t);
    await photo(t, 'new.png');
    await t.tap(find.text('核对发布清单').first);
    await t.pumpAndSettle();
    await photo(t, 'thread.png');
    await t.tap(find.text('新对话').first);
    await t.pumpAndSettle();
    const original = TextSelection(baseOffset: 1, extentOffset: 4);
    editor(t).selection = original;

    api.read = Completer();
    await t.tap(find.text('核对发布清单').first);
    await t.pump();
    expect(session.loading, isTrue);
    expect(editor(t).text, 'thread only');
    await t.enterText(draft, 'edited while opening');
    const edited = TextSelection(baseOffset: 6, extentOffset: 2);
    editor(t).selection = edited;
    api.read!.completeError(const FormatException('cannot open'));
    await t.pumpAndSettle();
    expect(session.id, isNull);
    expect(session.error, 'cannot open');
    expect(find.byTooltip('移除附件：new.png'), findsOneWidget);
    expect(find.byTooltip('移除附件：thread.png'), findsNothing);
    expect(editor(t).text, 'new only');
    expect(editor(t).selection, original);
    expect(drafts['a'], 'edited while opening');
    expect(api.uploads, isEmpty);

    await t.tap(find.byTooltip('发送'));
    await t.pump();
    expect(api.uploads, ['new.png']);
    expect(api.log.singleWhere((e) => e.$1 == 'turn/start').$2['input'], [
      {'type': 'text', 'text': 'new only'},
      {'type': 'localImage', 'path': '/uploads/new.png'},
    ]);
    api.read = null;
    await t.tap(find.text('核对发布清单').first);
    await t.pumpAndSettle();
    expect(session.id, 'a');
    expect(editor(t).text, 'edited while opening');
    expect(editor(t).selection, edited);
    expect(find.byTooltip('移除附件：thread.png'), findsOneWidget);
    await finish(t);
  });
}
