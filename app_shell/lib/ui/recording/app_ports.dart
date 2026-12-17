/// 应用装配端口：把生产服务收敛成可注入的窄接口。
library;

import '../../diagnostics/diagnostics_service.dart';
import '../../diagnostics/diagnostics_summary.dart';
import '../../export/session_operations.dart' as export_ops;
import '../../intelligence/semantic_processor.dart';
import '../../playback/recording_catalog.dart';

/// 会话目录、导出与删除。
abstract interface class RecordingCatalogPort {
  Future<List<RecordingCatalogEntry>> loadSessions();

  Future<export_ops.ExportResult> exportSession({
    required String sessionId,
    required export_ops.ExportFormat format,
    bool allowReencode,
  });

  Future<void> deleteSession(String sessionId);
}

final class SessionOperationsPort implements RecordingCatalogPort {
  SessionOperationsPort(this.operations);

  final export_ops.SessionOperations operations;

  @override
  Future<List<RecordingCatalogEntry>> loadSessions() => operations.loadSessions();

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
  Future<void> deleteSession(String sessionId) => operations.deleteSession(sessionId);
}

/// 分层任务调度的窄接口。
abstract interface class SemanticProcessingPort {
  Future<void> start();

  Future<void> flush(String sessionId, {required int throughCapturedMs});

  Future<String?> generateTitle(String sessionId);

  Future<void> retry(String sessionId, String segmentId);

  void setAsrOverloaded(bool value);

  Future<void> dispose();
}

final class SemanticProcessorPort implements SemanticProcessingPort {
  SemanticProcessorPort(this.processor);

  final SemanticProcessor processor;

  @override
  Future<void> start() => processor.start();

  @override
  Future<void> flush(String sessionId, {required int throughCapturedMs}) =>
      processor.flush(sessionId, throughCapturedMs: throughCapturedMs);

  @override
  Future<String?> generateTitle(String sessionId) => processor.generateTitle(sessionId);

  @override
  Future<void> retry(String sessionId, String segmentId) => processor.retry(sessionId, segmentId);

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
