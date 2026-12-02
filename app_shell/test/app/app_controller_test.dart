import 'dart:async';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/export/session_operations.dart' as export_ops;
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/intelligence/semantic_processor.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/native/platform_contracts.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../recording/app_test_harness.dart';
import '../recording/fake_recording_platform.dart';
import 'semantic_fixture.dart';

Future<void> _settle() async {
  for (int i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

final class _FakeClock implements ProcessingClock {
  @override
  int nowUtcMs() => 1000;

  @override
  void schedule(Duration delay, void Function() callback) {}

  @override
  void cancelSchedule() {}
}

final class _CountingTransport implements HttpTransport {
  final List<LlmHttpRequest> requests = <LlmHttpRequest>[];

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) async {
    requests.add(request);
    return const LlmHttpResponse(statusCode: 200, headers: <String, String>{}, body: '{}');
  }
}

void main() {
  late EchoDatabase database;
  late FakeRecordingPlatform platform;
  late RecordingController recording;
  late FakeSemanticProcessing processing;
  late FakeCatalogPort catalog;
  late FakeDiagnosticsPort diagnostics;
  late LlmSettings settings;
  late RecordingAppController app;

  setUp(() async {
    database = EchoDatabase.inMemory();
    platform = FakeRecordingPlatform();
    recording = RecordingController(platform: platform);
    processing = FakeSemanticProcessing();
    catalog = FakeCatalogPort();
    diagnostics = FakeDiagnosticsPort();
    settings = LlmSettings(database, InMemorySecretStore());
    app = buildTestAppController(
      database: database,
      recording: recording,
      processing: processing,
      catalog: catalog,
      diagnostics: diagnostics,
      settings: settings,
      ownsSettings: false,
      transcript: TranscriptController(
        bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
        store: TranscriptStore(database),
        onOverload: processing.setAsrOverloaded,
      ),
    );
    await app.initialize();
  });

  tearDown(() async {
    await app.disposeController();
    settings.dispose();
    recording.dispose();
    await platform.dispose();
    await database.close();
  });

  test('暂停与停止各冲刷一次本次确认水位，无效命令与重复快照不再冲刷', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 5000);
    await _settle();
    await app.toggleRecording();
    expect(processing.flushes, hasLength(1));
    expect(processing.flushes.single.sessionId, 'session-1');
    expect(processing.flushes.single.throughCapturedMs, 5000);

    // 重复权威快照不触发第二次冲刷。
    platform.publish('PAUSED', capturedMs: 5000);
    await _settle();
    expect(processing.flushes, hasLength(1));

    await app.toggleRecording();
    platform.publish('RECORDING', capturedMs: 7000);
    await _settle();
    await app.stopRecording();
    expect(processing.flushes, hasLength(2));
    expect(processing.flushes.last.sessionId, 'session-1');
    expect(processing.flushes.last.throughCapturedMs, 7000);

    // 空闲态无效命令不冲刷。
    await app.stopRecording();
    await app.toggleRecording();
    await _settle();
    expect(processing.flushes, hasLength(2));
  });

  test('阅读锁逐级展开、双击回最深有效层、换会话清空', () async {
    await seedSemanticChain(database);
    await app.selectSession('s');
    await _settle();
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l3);
    expect(app.transcript.segments.single.visibleText, '三层文字');

    await app.expandSegment('f1');
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l2);
    expect(app.transcript.segments.single.visibleText, '二层文字');
    await app.expandSegment('f1');
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l1);
    expect(app.transcript.segments.single.isLocked, isTrue);
    await app.expandSegment('f1');
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l1);

    // 新的 L3 到达也不收起手动锁定的 L1。
    await insertArtifact(database, 's', 'art4', 3, '更新的三层', <SourceVersionRef>[
      SourceVersionRef(sourceId: 'f1', versionId: 'art2', sourceKind: SourceKind.ai),
    ]);
    database.notifySemanticChange();
    await _settle();
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l1);

    await app.collapseSegment('f1');
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l3);
    expect(app.transcript.segments.single.isLocked, isFalse);

    // 锁跨页面属于同一进程状态；换会话清空，回到旧会话恢复持久最深档。
    await app.expandSegment('f1');
    expect(app.transcript.segments.single.isLocked, isTrue);
    await TranscriptStore(database).ensureSession('other');
    await app.selectSession('other');
    await _settle();
    await app.selectSession('s');
    await _settle();
    expect(app.transcript.segments.single.visibleLayer, SemanticLayer.l3);
    expect(app.transcript.segments.single.isLocked, isFalse);
  });

  test('非法阈值与端点不改已保存值，空角色不产生请求', () async {
    final BatchThresholds before = app.settings.thresholds;
    await expectLater(
      app.setBatchThresholds(const BatchThresholds(
          l1Chars: 0, l1Seconds: 10, l2Chars: 300, l2Seconds: 60, l3Chars: 300, l3Seconds: 360)),
      throwsA(isA<LlmSettingsException>()),
    );
    expect(app.settings.thresholds.l1Chars, before.l1Chars);
    expect(settings.state.value.enabled, isFalse);

    await expectLater(
      app.saveByok(
        baseUrl: 'http://insecure.example',
        correctionModel: null,
        foldingModel: null,
        apiKey: 'k',
        enabled: true,
        hostConsent: true,
      ),
      throwsA(isA<LlmSettingsException>()),
    );
    expect(settings.state.value.enabled, isFalse);

    final _CountingTransport transport = _CountingTransport();
    final LlmSettings empty = LlmSettings(
      database,
      InMemorySecretStore(),
      client: LlmClient(transport: transport),
    );
    final TranscriptStore store = TranscriptStore(database);
    await store.append(finalEvent());
    final SemanticProcessor processor = SemanticProcessor(
      store: SemanticStore(database),
      settings: empty,
      clock: _FakeClock(),
    );
    await processor.start();
    await processor.settle();
    expect(transport.requests, isEmpty);
    await processor.dispose();
    empty.dispose();
  });

  test('导出取消不报失败，重编码需显式确认后重试', () async {
    await app.selectSession('s');
    catalog.exportResult = export_ops.ExportResult(
      format: export_ops.ExportFormat.markdown,
      destination: null,
      bytes: 0,
    );
    await app.exportSession(sessionId: 's', format: ExportFormat.markdown);
    expect(catalog.exports.single.allowReencode, isFalse);
    expect(app.notice, contains('已取消'));

    catalog.exportResult = null;
    catalog.exportError = const export_ops.ExportException(
        PlatformErrorCodes.reencodeRequired, '格式不兼容');
    await app.exportSession(sessionId: 's', format: ExportFormat.audio);
    expect(app.exportFailure?.code, PlatformErrorCodes.reencodeRequired);
    expect(app.exportReencodePending, isTrue);
    expect(catalog.exports.last.allowReencode, isFalse);

    catalog.exportError = null;
    await app.retryExportWithReencode();
    expect(catalog.exports.last.allowReencode, isTrue);
    expect(app.exportFailure, isNull);
    expect(app.exportReencodePending, isFalse);
  });

  test('目录读取失败与空列表严格区分', () async {
    catalog.loadError = StateError('原生目录不可读');
    await app.refreshSessions();
    expect(app.sessionsFailure, isNotNull);
    expect(app.sessions, isEmpty);

    catalog.loadError = null;
    catalog.catalog = <RecordingCatalogEntry>[];
    await app.refreshSessions();
    expect(app.sessionsFailure, isNull);
    expect(app.sessions, isEmpty);
  });

  test('删除活动会话拒绝，空闲删除落到原生并清除阅读上下文', () async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 'session-1')];
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 1000);
    await _settle();
    await app.deleteSession('session-1');
    expect(catalog.deleted, isEmpty);
    expect(app.notice, contains('不能删除'));

    await app.stopRecording();
    catalog.deleteError = const export_ops.SessionOperationsException(
        PlatformErrorCodes.sessionActive, '活动会话');
    await app.deleteSession('session-1');
    expect(app.notice, contains('暂时无法删除'));
    expect(app.notice, contains('活动会话'));

    catalog.deleteError = null;
    await app.deleteSession('session-1');
    expect(catalog.deleted, <String>['session-1']);
  });

  test('录音期间删除其他历史会话不被当前会话保护误拦', () async {
    catalog.catalog = <RecordingCatalogEntry>[
      catalogEntry(sessionId: 'session-1'),
      catalogEntry(sessionId: 'hist-2', createdAtUtcMs: 1600000000000),
    ];
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 1000);
    await _settle();

    await app.deleteSession('hist-2');
    expect(catalog.deleted, <String>['hist-2']);
    expect(app.notice, isNull);
    expect(app.recording.sessionId, 'session-1');
  });

  test('手动标题失败原因可见且成功提示只在真实提交后出现', () async {
    catalog.catalog = <RecordingCatalogEntry>[catalogEntry(sessionId: 'hist-1')];
    await app.refreshSessions();

    processing.titleError = '未配置折叠模型，无法生成标题。';
    await app.generateTitle('hist-1');
    expect(processing.titles, <String>['hist-1']);
    expect(app.notice, '未配置折叠模型，无法生成标题。');

    processing.titleError = null;
    await app.generateTitle('hist-1');
    expect(app.notice, '标题已生成');
  });
}