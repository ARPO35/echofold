import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/session_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_harness.dart';
import 'fake_recording_platform.dart';

/// 让真实 Drift/异步业务在 widget 测试的真实异步区完成。
Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
  await tester.pump();
}

Future<void> _pumpSettle(WidgetTester tester) => tester.pumpAndSettle(
      const Duration(milliseconds: 50),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 3),
    );

/// 打开录音要走保存/重开/读回投影的真实异步，循环推进真实时间与帧。
Future<void> _openSettle(WidgetTester tester) async {
  for (int i = 0; i < 8; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await _pumpSettle(tester);
}

void main() {
  late EchoDatabase database;
  late FakeRecordingPlatform platform;
  late RecordingController recording;
  late FakeSemanticProcessing processing;
  late FakeCatalogPort catalog;
  late RecordingAppController app;

  setUp(() async {
    database = EchoDatabase.inMemory();
    platform = FakeRecordingPlatform();
    recording = RecordingController(platform: platform);
    processing = FakeSemanticProcessing();
    catalog = FakeCatalogPort();
    app = buildTestAppController(
      database: database,
      recording: recording,
      processing: processing,
      catalog: catalog,
    );
  });

  tearDown(() async {
    await app.disposeController();
    recording.dispose();
    await platform.dispose();
    await database.close();
  });

  Future<void> pumpPanel(WidgetTester tester, List<String> opened) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SessionListPanel(
          app: app,
          admin: app,
          active: true,
          onOpenSession: opened.add,
        ),
      ),
    ));
    await _pumpSettle(tester);
  }

  testWidgets('三项菜单存在且打开仅在控制器接受后回调壳层', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 's1')];
    await tester.runAsync(app.initialize);
    final List<String> opened = <String>[];
    await pumpPanel(tester, opened);

    final Finder menu = find.byTooltip('会话操作');
    expect(menu, findsOneWidget);
    await tester.tap(menu);
    await _pumpSettle(tester);
    expect(find.text('打开'), findsOneWidget);
    expect(find.text('生成标题'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);

    await tester.tap(find.text('打开'));
    await _openSettle(tester);
    expect(app.selectedSessionId, 's1');
    expect(opened, <String>['s1']);
  });

  testWidgets('录音中打开历史会话先保存当前再切到该会话', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 's1')];
    await tester.runAsync(app.initialize);
    // 模拟正在录音的活动会话。
    platform.publish('RECORDING', sessionId: 'active', capturedMs: 1000);
    await _settle(tester);

    final List<String> opened = <String>[];
    await pumpPanel(tester, opened);
    await tester.tap(find.byKey(const ValueKey<String>('session-card-s1')));
    await _openSettle(tester);
    expect(opened, <String>['s1']);
    expect(app.selectedSessionId, 's1');
    expect(app.recording.sessionId, 's1');
    expect(app.recording.state, SessionState.paused);
    expect(platform.commands, contains('STOP'));
  });

  testWidgets('删除取消无副作用，确认后卡片消失', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 's1')];
    await tester.runAsync(app.initialize);
    await pumpPanel(tester, <String>[]);
    expect(find.byKey(const ValueKey<String>('session-card-s1')), findsOneWidget);

    await tester.tap(find.byTooltip('会话操作'));
    await _pumpSettle(tester);
    await tester.tap(find.text('删除'));
    await _pumpSettle(tester);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await _pumpSettle(tester);
    expect(catalog.deleted, isEmpty);
    expect(find.byKey(const ValueKey<String>('session-card-s1')), findsOneWidget);

    await tester.tap(find.byTooltip('会话操作'));
    await _pumpSettle(tester);
    await tester.tap(find.text('删除'));
    await _pumpSettle(tester);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await _settle(tester);
    await _pumpSettle(tester);
    expect(catalog.deleted, <String>['s1']);
    expect(find.byKey(const ValueKey<String>('session-card-s1')), findsNothing);
  });

  testWidgets('生成标题严格绑定该会话并显示失败原因', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[
      catalogEntry(sessionId: 's1'),
      catalogEntry(sessionId: 's2', createdAtUtcMs: 1600000000000),
    ];
    await tester.runAsync(app.initialize);
    processing.titleError = '未配置折叠模型，无法生成标题。';
    await pumpPanel(tester, <String>[]);

    final Finder secondMenu = find.descendant(
      of: find.byKey(const ValueKey<String>('session-card-s2')),
      matching: find.byTooltip('会话操作'),
    );
    await tester.tap(secondMenu);
    await _pumpSettle(tester);
    await tester.tap(find.text('生成标题'));
    await _settle(tester);
    expect(processing.titles, <String>['s2']);
    expect(app.notice, '未配置折叠模型，无法生成标题。');
  });

  testWidgets('标题更新落到正确卡片', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[
      catalogEntry(sessionId: 's1'),
      catalogEntry(sessionId: 's2', createdAtUtcMs: 1600000000000),
    ];
    await tester.runAsync(app.initialize);
    await pumpPanel(tester, <String>[]);
    expect(find.text('二号标题'), findsNothing);

    await tester.runAsync(() async {
      await TranscriptStore(database).ensureSession('s2');
      await database.into(database.titles).insert(TitleRow(
            sessionId: 's2',
            placeholder: '占位',
            latestTitle: '二号标题',
            latestVersionId: 'v1',
            generatedAtUtc: 1,
          ));
      database.notifyTitleChange();
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await _settle(tester);
    expect(find.text('二号标题'), findsOneWidget);
  });

  testWidgets('50 条会话只构建可见卡片，滚动后最后一张可操作', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[
      for (int i = 0; i < 50; i++)
        catalogEntry(
          sessionId: 's$i',
          createdAtUtcMs: 1700000000000 - i * 1000,
        ),
    ];
    await tester.runAsync(app.initialize);
    await pumpPanel(tester, <String>[]);

    final int builtTiles = tester.widgetList(find.byType(ListTile)).length;
    expect(builtTiles, lessThan(50));
    expect(find.byKey(const ValueKey<String>('session-card-s49')), findsNothing);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('session-card-s49')),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await _pumpSettle(tester);
    expect(find.byKey(const ValueKey<String>('session-card-s49')), findsOneWidget);
  });
}
