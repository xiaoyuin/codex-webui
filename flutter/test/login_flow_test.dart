import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:codex_webui/main.dart';
import 'package:codex_webui/bridge.dart';
import 'package:codex_webui/preferences.dart';
import 'package:codex_webui/connections.dart';

import 'scenario.dart';

class LocalServer extends Scenario implements Bridge {
  LocalServer(this.base, {this.block});
  @override
  final Uri base;
  final Completer<void>? block;
  bool closed = false;
  @override
  Future<void> connect(String password, {bool setup = false}) async {
    await block?.future;
  }

  @override
  Future<Obj> config() async => {'home': '/example'};
  @override
  void close() {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const a = 'https://a.example', b = 'https://b.example';
  late Connections book;
  late Preferences prefs;
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'lastOrigin': a,
      'connections.v1': [a, b],
      'thread:$a': 'a',
      'thread:$b': 'b',
    });
    book = await Connections.load();
    prefs = await Preferences.load();
    await prefs.setLanguage('zh');
  });
  testWidgets(
    'cold start enters last chat; switch preserves both entries and restores independent thread',
    (t) async {
      final clients = <LocalServer>[];
      await t.pumpWidget(
        MaterialApp(
          home: Login(
            prefs: prefs,
            book: book,
            createBridge: (url) {
              final api = LocalServer(url);
              clients.add(api);
              return api;
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(clients.single.base.origin, a);
      expect(find.text('核对发布清单'), findsWidgets);
      await t.tap(find.byTooltip('切换账户').first);
      await t.pumpAndSettle();
      expect(find.text('b.example'), findsOneWidget);
      await t.tap(find.text('b.example'));
      await t.pumpAndSettle();
      expect(clients.first.closed, true);
      expect(clients.last.base.origin, b);
      expect(book.last?.origin, b);
      expect(book.all.length, 2);
      expect(find.text('检查项目布局'), findsWidgets);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      for (final client in clients) {
        await client.bus.close();
      }
    },
  );
  testWidgets(
    'offline startup can be canceled and late completion cannot reopen it',
    (t) async {
      final block = Completer<void>();
      final client = LocalServer(Uri.parse(a), block: block);
      await t.pumpWidget(
        MaterialApp(
          home: Login(prefs: prefs, book: book, createBridge: (_) => client),
        ),
      );
      await t.pump();
      await t.pump();
      await t.tap(find.text('取消'));
      await t.pump();
      block.complete();
      await t.pumpAndSettle();
      expect(client.closed, true);
      expect(find.text('添加账户'), findsOneWidget);
      expect(find.byKey(const Key('draft')), findsNothing);
      expect(book.last, isNull);
      await client.bus.close();
    },
  );
  testWidgets('password storage is opt-in and address changes reset consent', (
    t,
  ) async {
    await book.pause();
    await t.pumpWidget(
      MaterialApp(
        home: Login(prefs: prefs, book: book),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('添加账户'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, 'https://new.example');
    await t.pumpAndSettle();
    expect(
      t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      false,
    );
    await t.tap(find.text('记住密码'));
    await t.pumpAndSettle();
    expect(
      t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      true,
    );
    await t.enterText(find.byType(TextField).first, 'https://other.example');
    await t.pump();
    expect(
      t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      false,
    );
  });
}
