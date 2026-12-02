import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/export/session_operations.dart' as export_ops;
import 'package:echofold_app/main.dart';
import 'package:echofold_app/native/platform_contracts.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/recording_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../recording/app_test_harness.dart';
import '../recording/fake_recording_platform.dart';
import 'semantic_fixture.dart';

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
  await tester.pump();
}

Future<void> _pumpSettle(WidgetTester tester) => tester.pumpAndSettle(
      const Duration(milliseconds: 50),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 3),
    );

/// 普通录音已无「结束并保存」第二入口，结束走左滑达标。
Future<void> _swipeToEnd(WidgetTester tester) async {
  final Offset start = tester.getCenter(find.byKey(const Key('recording-drag-button')));
  final TestGesture gesture = await tester.startGesture(start);
  for (int step = 1; step <= 8; step++) {
    await tester.pump(const Duration(milliseconds: 120));
    await gesture.moveTo(start.translate(-150 * step / 8, 0));
  }
  await gesture.up();
  await tester.pumpAndSettle();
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
      ownsSettings: true,
    );
  });

  tearDown(() async {
    await app.disposeController();
    recording.dispose();
    await platform.dispose();
    await database.close();
  });

  Future<void> mountPage(WidgetTester tester) async {
    await tester.runAsync(app.initialize);
    await tester.pumpWidget(MaterialApp(home: RecordingPage(app: app)));
    await _pumpSettle(tester);
  }

  testWidgets('页面重建与切页不重建控制器、不暂停录音、不触发处理冲刷', (WidgetTester tester) async {
    await tester.runAsync(app.initialize);
    await tester.pumpWidget(EchoFoldApp(controller: app));
    await _pumpSettle(tester);
    expect(identical(tester.widget<RecordingPage>(find.byType(RecordingPage)).app, app), isTrue);

    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await _pumpSettle(tester);
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await _pumpSettle(tester);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await _pumpSettle(tester);
    expect(identical(tester.widget<RecordingPage>(find.byType(RecordingPage)).app, app), isTrue);
    expect(platform.commands, isEmpty);
    expect(processing.flushes, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(EchoFoldApp(controller: app));
    await _pumpSettle(tester);
    expect(identical(tester.widget<RecordingPage>(find.byType(RecordingPage)).app, app), isTrue);
    expect(platform.commands, isEmpty);
    expect(processing.flushes, isEmpty);
  });

  testWidgets('UI 暂停与停止按确认水位各冲刷一次，切页和无效命令不冲刷', (WidgetTester tester) async {
    await mountPage(tester);
    await tester.tap(find.byKey(const Key('recording-main-action')));
    await _pumpSettle(tester);
    await tester.tap(find.widgetWithText(FilledButton, '开始仅录音'));
    await _pumpSettle(tester);
    platform.publish('RECORDING', capturedMs: 5000);
    await tester.pump();

    await tester.tap(find.byKey(const Key('recording-main-action')));
    await _pumpSettle(tester);
    await _settle(tester);
    expect(processing.flushes, hasLength(1));
    expect(processing.flushes.single.throughCapturedMs, 5000);

    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await _pumpSettle(tester);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await _pumpSettle(tester);
    expect(processing.flushes, hasLength(1));

    await tester.tap(find.byKey(const Key('recording-main-action')));
    await _pumpSettle(tester);
    platform.publish('RECORDING', capturedMs: 7000);
    await tester.pump();
    await _swipeToEnd(tester);
    await _settle(tester);
    expect(processing.flushes, hasLength(2));
    expect(processing.flushes.last.throughCapturedMs, 7000);
    expect(platform.commands, <String>['PAUSE', 'RESUME', 'STOP']);

    // 空闲态直接调用无效命令，不产生第三次冲刷。
    await app.stopRecording();
    await app.toggleRecording();
    expect(processing.flushes, hasLength(2));
  });

  testWidgets('音频导出需要重新编码时等待显式确认，取消导出不算失败', (WidgetTester tester) async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 's')];
    await mountPage(tester);
    await tester.runAsync(() => app.selectSession('s'));
    await _settle(tester);
    catalog.exportError = const export_ops.ExportException(
        PlatformErrorCodes.reencodeRequired, '格式不兼容');

    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await _pumpSettle(tester);
    await tester.tap(find.byKey(const Key('settings-category-debug')));
    await _pumpSettle(tester);
    await tester.ensureVisible(find.byKey(const Key('export-audio')));
    await tester.tap(find.byKey(const Key('export-audio')));
    await _pumpSettle(tester);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('需要重新编码'), findsOneWidget);
    expect(catalog.exports, hasLength(1));
    expect(catalog.exports.single.allowReencode, isFalse);

    catalog.exportError = null;
    await tester.tap(find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text('重新编码并导出'),
    ));
    await _pumpSettle(tester);
    expect(catalog.exports, hasLength(2));
    expect(catalog.exports.last.allowReencode, isTrue);

    catalog.exportResult = export_ops.ExportResult(
      format: export_ops.ExportFormat.markdown,
      destination: null,
      bytes: 0,
    );
    await tester.ensureVisible(find.byKey(const Key('export-markdown')));
    await tester.tap(find.byKey(const Key('export-markdown')));
    await _pumpSettle(tester);
    expect(app.exportFailure, isNull);
    expect(catalog.exports, hasLength(3));
    expect(catalog.exports.last.format, export_ops.ExportFormat.markdown);
  });

  testWidgets('目录读取失败与空列表分别呈现，可重新读取', (WidgetTester tester) async {
    catalog.loadError = StateError('原生目录不可读');
    await mountPage(tester);
    await tester.tap(find.byKey(const Key('recording-nav-list')));
    await _pumpSettle(tester);
    expect(find.byKey(const Key('session-list-error')), findsOneWidget);

    catalog.loadError = null;
    catalog.catalog = <RecordingCatalogEntry>[];
    await tester.runAsync(app.refreshSessions);
    await _pumpSettle(tester);
    expect(find.byKey(const Key('session-list-error')), findsNothing);
    expect(find.byKey(const Key('session-list-empty')), findsOneWidget);
  });

  testWidgets('阅读锁跨页保留，换会话后回到持久最深有效层', (WidgetTester tester) async {
    await tester.runAsync(() => seedSemanticChain(database));
    await mountPage(tester);
    await tester.runAsync(() => app.selectSession('s'));
    await _settle(tester);
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l3);

    await app.expandSegment('f1');
    await app.expandSegment('f1');
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l1);
    expect(app.transcript.segments.single.isLocked, isTrue);

    await tester.tap(find.byKey(const Key('recording-nav-settings')));
    await _pumpSettle(tester);
    await tester.tap(find.byKey(const Key('recording-nav-record')));
    await _pumpSettle(tester);
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l1);
    expect(app.transcript.segments.single.isLocked, isTrue);

    await tester.runAsync(() => TranscriptStore(database).ensureSession('other'));
    await tester.runAsync(() => app.selectSession('other'));
    await _settle(tester);
    await tester.runAsync(() => app.selectSession('s'));
    await _settle(tester);
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l3);
    expect(app.transcript.segments.single.isLocked, isFalse);
  });
}