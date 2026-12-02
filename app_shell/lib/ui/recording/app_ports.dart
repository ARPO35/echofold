/// 应用装配端口：把生产服务收敛成可注入的窄接口。
///
/// 生产实现直接转调 `SessionOperations`、`SemanticProcessor` 与
/// `DiagnosticsService`；测试注入记录器/假数据，不复制业务逻辑。
library;

import '../../diagnostics/diagnostics_service.dart';
import '../../diagnostics/diagnostics_summary.dart';
import '../../export/session_operations.dart' as export_ops;
import '../../intelligence/semantic_processor.dart';
import '../../playback/recording_catalog.dart';

/// 会话目录、回听、导出与删除。
abstract interface class RecordingCatalogPort {
  Future<List<RecordingCatalogEntry>> loadSessions();

  Future<export_ops.PlaybackRun> playSegment(String sessionId, String segmentId);

  Future<export_ops.ExportResult> exportSession({
    required String sessionId,
    required export_ops.ExportFormat format,
    bool allowReencode,
  });

  Future<void> cancelExport();

  Future<void> deleteSession(String sessionId);

  Future<void> dispose();
}

/// 生产会话操作适配器。
final class SessionOperationsPort implements RecordingCatalogPort {
  SessionOperationsPort(this.operations);

  final export_ops.SessionOperations operations;

  @override
  Future<List<RecordingCatalogEntry>> loadSessions() => operations.loadSessions();

  @override
  Future<export_ops.PlaybackRun> playSegment(String sessionId, String segmentId) =>
      operations.playSegment(sessionId, segmentId);

  @override
  Future<export_ops.ExportResult> exportSession({
    required String sessionId,
    required export_ops.ExportFormat format,
    bool allowReencode = false,
  }) =>
      operations.exportSession(
        sessionId: sessionId,
        format: format,
        allowReencode: allowReencode,
      );

  @override
  Future<void> cancelExport() => operations.cancelExport();

  @override
  Future<void> deleteSession(String sessionId) =>
      operations.deleteSession(sessionId);

  @override
  Future<void> dispose() => operations.dispose();
}

/// 分层任务调度的窄接口。
abstract interface class SemanticProcessingPort {
  Future<void> start();

  Future<void> flush(String sessionId, {required int throughCapturedMs});

  /// 手动生成标题：返回 null 表示已提交成功，否则为可见失败原因。
  Future<String?> generateTitle(String sessionId);

  Future<void> retry(String sessionId, String segmentId);

  void setAsrOverloaded(bool value);

  Future<void> dispose();
}

/// 生产处理器适配器。
final class SemanticProcessorPort implements SemanticProcessingPort {
  SemanticProcessorPort(this.processor);

  final SemanticProcessor processor;

  @override
  Future<void> start() => processor.start();

  @override
  Future<void> flush(String sessionId, {required int throughCapturedMs}) =>
      processor.flush(sessionId, throughCapturedMs: throughCapturedMs);

  @override
  Future<String?> generateTitle(String sessionId) =>
      processor.generateTitle(sessionId);

  @override
  Future<void> retry(String sessionId, String segmentId) =>
      processor.retry(sessionId, segmentId);

  @override
  void setAsrOverloaded(bool value) => processor.setAsrOverloaded(value);

  @override
  Future<void> dispose() => processor.dispose();
}

/// 诊断摘要来源。
abstract interface class DiagnosticsPort {
  Future<DiagnosticSnapshot> collect();

  Future<String> markdown();

  Future<String> json();
}

/// 生产诊断适配器。
final class DiagnosticsServicePort implements DiagnosticsPort {
  DiagnosticsServicePort(this.service);

  final DiagnosticsService service;

  @override
  Future<DiagnosticSnapshot> collect() => service.collect();

  @override
  Future<String> markdown() => service.markdown();

  @override
  Future<String> json() => service.json();
}