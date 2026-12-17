/// 录音会话交接：原生命令确认后，统一完成 ASR 尾部交付、Dart 持久写入与按水位冲刷。
library;

import '../../app/app_contract.dart';
import 'app_ports.dart';
import 'recording_controller.dart';
import 'transcript_controller.dart';

/// 一次交接的完整证据；[complete] 为 false 时调用方必须保留可见错误。
final class RecordingHandoffOutcome {
  const RecordingHandoffOutcome({
    required this.drained,
    required this.transcriptFailure,
    required this.flushFailure,
  });

  final bool drained;
  final AppFailure? transcriptFailure;
  final Object? flushFailure;

  bool get complete => drained && transcriptFailure == null && flushFailure == null;

  /// 尾部是否尚未确认；只有这一种不完整保留阻塞交接与原位重试。
  bool get tailUnconfirmed => !drained;

  /// 已保存音频但交付未确认时的可见说明；调用方决定前缀是“已保存”还是“已暂停”。
  String describe({required String saved}) {
    if (!drained) return '$saved，但最后一段转写尚未确认。点按该会话可重试。';
    if (transcriptFailure != null) {
      return '$saved，但转写未能确认可读：${transcriptFailure!.message}';
    }
    return '$saved，但分层转写尚未完成${flushFailure == null ? '。' : '：$flushFailure。'}';
  }
}

final class RecordingHandoff {
  RecordingHandoff({required this.transcript, required this.processing});

  final TranscriptController transcript;
  final SemanticProcessingPort processing;

  /// 原生已确认命令后的唯一交付顺序：排空 → 本地写入可读 → 按水位冲刷。
  Future<RecordingHandoffOutcome> complete({
    required RecordingController recording,
    required String sessionId,
    required int capturedMs,
  }) async {
    final bool drained = await recording.flushAsr(sessionId);
    await transcript.settled;
    Object? flushFailure;
    try {
      await processing.flush(sessionId, throughCapturedMs: capturedMs);
    } catch (error) {
      flushFailure = error;
    }
    return RecordingHandoffOutcome(
      drained: drained,
      transcriptFailure: transcript.persistenceFailure,
      flushFailure: flushFailure,
    );
  }
}
