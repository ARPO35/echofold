/// 录音页/应用控制器测试装配：真实控制器 + 假端口。
///
/// 数据库为内存 Drift；录音平台、事件流、分层调度、会话目录与诊断都可注入，
/// 不触碰设备、网络或真实时间。
library;

import 'dart:async';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/diagnostics/diagnostics_summary.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/export/session_operations.dart' as export_ops;
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/playback/playback_controller.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/playback/session_playback_service.dart' show PlaybackException;
import 'package:echofold_app/ui/recording/app_ports.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';

/// 记录冲刷/重试/过载与启动调用。
final class FakeSemanticProcessing implements SemanticProcessingPort {
  final List<({String sessionId, int throughCapturedMs})> flushes =
      <({String sessionId, int throughCapturedMs})>[];
  final List<({String sessionId, String segmentId})> retries =
      <({String sessionId, String segmentId})>[];
  final List<String> titles = <String>[];
  /// null 表示成功；非 null 作为可见失败原因返回。
  String? titleError;
  bool started = false;
  bool disposed = false;
  bool overloaded = false;

  @override
  Future<void> start() async => started = true;

  @override
  Future<void> flush(String sessionId, {required int throughCapturedMs}) async {
    flushes.add((sessionId: sessionId, throughCapturedMs: throughCapturedMs));
  }

  @override
  Future<String?> generateTitle(String sessionId) async {
    titles.add(sessionId);
    return titleError;
  }

  @override
  Future<void> retry(String sessionId, String segmentId) async =>
      retries.add((sessionId: sessionId, segmentId: segmentId));

  @override
  void setAsrOverloaded(bool value) => overloaded = value;

  @override
  Future<void> dispose() async => disposed = true;
}

/// 会话目录/回听/导出假实现。
final class FakeCatalogPort implements RecordingCatalogPort {
  List<RecordingCatalogEntry> catalog = <RecordingCatalogEntry>[];
  Object? loadError;
  int loads = 0;
  final List<String> deleted = <String>[];
  Object? deleteError;
  final List<({String sessionId, export_ops.ExportFormat format, bool allowReencode})>
      exports = <({String sessionId, export_ops.ExportFormat format, bool allowReencode})>[];
  Object? exportError;
  export_ops.ExportResult? exportResult;
  final List<String> played = <String>[];
  bool disposed = false;

  @override
  Future<List<RecordingCatalogEntry>> loadSessions() async {
    loads++;
    if (loadError case final Object error) throw error;
    return List<RecordingCatalogEntry>.unmodifiable(catalog);
  }

  @override
  Future<export_ops.PlaybackRun> playSegment(String sessionId, String segmentId) async {
    played.add('$sessionId:$segmentId');
    throw const PlaybackException('NO_AUDIO', '测试没有音频块');
  }

  @override
  Future<export_ops.ExportResult> exportSession({
    required String sessionId,
    required export_ops.ExportFormat format,
    bool allowReencode = false,
  }) async {
    exports.add((sessionId: sessionId, format: format, allowReencode: allowReencode));
    if (exportError case final Object error) throw error;
    return exportResult ??
        export_ops.ExportResult(
          format: format,
          destination: Uri.file('/tmp/echofold-export'),
          bytes: 1,
        );
  }

  @override
  Future<void> cancelExport() async {}

  @override
  Future<void> deleteSession(String sessionId) async {
    if (deleteError case final Object error) throw error;
    deleted.add(sessionId);
    catalog = catalog.where((RecordingCatalogEntry entry) => entry.sessionId != sessionId).toList();
  }

  @override
  Future<void> dispose() async => disposed = true;
}

/// 固定诊断快照；可断言脱敏摘要实际读取。
final class FakeDiagnosticsPort implements DiagnosticsPort {
  DiagnosticSnapshot snapshot = DiagnosticSnapshot(
    appVersion: 'test',
    deviceLabel: 'headless',
    generatedAtUtcMs: 1,
    sessions: const <SessionRecord>[],
    chunks: const <AudioChunkRecord>[],
    queues: const <DiagnosticQueue>[],
    gapRanges: const <String>[],
    lossRanges: const <String>[],
    errors: const <String>[],
    modelStatus: 'ready',
  );

  @override
  Future<DiagnosticSnapshot> collect() async => snapshot;

  @override
  Future<String> markdown() async => '诊断摘要';

  @override
  Future<String> json() async => '{"schema":"echofold.diagnostics.v1"}';
}

/// 构造生产控制器，依赖由测试持有。
RecordingAppController buildTestAppController({
  required EchoDatabase database,
  required RecordingController recording,
  AsrEventBridge? bridge,
  FakeSemanticProcessing? processing,
  FakeCatalogPort? catalog,
  FakeDiagnosticsPort? diagnostics,
  LlmSettings? settings,
  TranscriptController? transcript,
  PlaybackController? playback,
  bool ownsTranscript = true,
  bool ownsSettings = true,
}) {
  final FakeSemanticProcessing semantic = processing ?? FakeSemanticProcessing();
  final EchoDatabase db = database;
  final AsrEventBridge asr = bridge ??
      AsrEventBridge(eventStream: const Stream<Object?>.empty());
  final LlmSettings llm = settings ?? LlmSettings(db, InMemorySecretStore());
  final TranscriptController controller = transcript ??
      TranscriptController(
        bridge: asr,
        store: TranscriptStore(db),
        onOverload: semantic.setAsrOverloaded,
      );
  return RecordingAppController(
    database: db,
    recording: recording,
    transcript: controller,
    semanticStore: SemanticStore(db),
    llmSettings: llm,
    processing: semantic,
    operations: catalog ?? FakeCatalogPort(),
    diagnosticsPort: diagnostics ?? FakeDiagnosticsPort(),
    playback: playback,
    ownsTranscript: ownsTranscript,
    ownsSettings: ownsSettings,
  );
}

/// 一个已封存会话的原生目录条目。
RecordingCatalogEntry catalogEntry({
  String sessionId = 'session-1',
  String status = 'IDLE',
  int createdAtUtcMs = 1700000000000,
  int capturedMs = 1000,
  int bytes = 2048,
}) =>
    RecordingCatalogEntry(
      sessionId: sessionId,
      status: status,
      createdAtUtcMs: createdAtUtcMs,
      capturedMs: capturedMs,
      chunks: <RecordingChunk>[
        RecordingChunk(
          chunkId: '$sessionId-chunk',
          state: ChunkState.sealed,
          path: '/tmp/$sessionId.m4a',
          capturedStartMs: 0,
          capturedEndMs: capturedMs,
          bytes: bytes,
        ),
      ],
    );