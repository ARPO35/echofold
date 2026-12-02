/// Flutter 与 Android 原生层的通道契约。
///
/// 所有 MethodChannel 结果都是 `Map`，失败时通过 `PlatformException(code, message)`
/// 返回可操作错误；原生侧不得用成功结果掩盖权限、占位或封存失败。
library;

/// 录音命令与模型管理方法通道。
const String platformMethodsChannel = 'com.echofold.app/platform';

/// 会话状态事件通道。
const String sessionEventsChannel = 'com.echofold.app/session_events';

/// 振幅事件通道。
const String amplitudeEventsChannel = 'com.echofold.app/amplitude_events';

/// 方法名。
abstract final class PlatformMethods {
  static const String startRecording = 'recording.start';
  static const String recordingCommand = 'recording.command';
  static const String recordingSnapshot = 'recording.snapshot';

  /// 把已保存会话绑定为可续录暂停；`asrStartSeq` 让新事件从已有尾部继续。
  static const String recordingReopen = 'recording.reopen';

  /// 保存前确认该会话最后一批 ASR 事件已交付 Flutter。
  static const String flushAsr = 'recording.flushAsr';
  static const String createSession = 'session.create';
  static const String chunks = 'chunks.list';
  static const String storageStatus = 'storage.status';
  static const String modelStatus = 'model.status';
  static const String modelImport = 'model.import';
  static const String modelDelete = 'model.delete';
  static const String modelRollback = 'model.rollback';
  static const String modelRetry = 'model.retry';
  static const String modelRerecognize = 'model.rerecognize';

  /// 录音目录与音频导出：原生索引是录音权威，Flutter 不传路径、不反写 JSON。
  static const String recordingsList = 'recordings.list';
  static const String recordingsDelete = 'recordings.delete';
  static const String recordingsAckDeletion = 'recordings.ackDeletion';
  static const String recordingsExportAudio = 'recordings.exportAudio';
  static const String recordingsCancelExport = 'recordings.cancelExport';
  static const String exportAudio = 'export.audio';
  static const String exportChunkPaths = 'export.chunkPaths';
  static const String diagnostics = 'diagnostics.summary';
  static const String recoveryScan = 'recovery.scan';
  static const String openAppSettings = 'app.settings';
  static const String requestMicrophone = 'permission.microphone';
}

/// 原生错误码。
abstract final class PlatformErrorCodes {
  static const String microphoneDenied = 'MIC_PERMISSION_DENIED';
  static const String foregroundUnavailable = 'FOREGROUND_UNAVAILABLE';
  static const String pipelineUnavailable = 'PIPELINE_UNAVAILABLE';
  static const String modelUnavailable = 'MODEL_UNAVAILABLE';
  static const String storageLow = 'STORAGE_LOW';
  static const String placeholderFailed = 'PLACEHOLDER_FAILED';
  static const String sealFailed = 'SEAL_FAILED';
  static const String exportFailed = 'EXPORT_FAILED';
  static const String unsupported = 'UNSUPPORTED';

  /// 录音目录/会话冲突（删除、播放/导出与录音共用同一原生闸门）。
  static const String sessionActive = 'SESSION_ACTIVE';
  static const String sessionNotFound = 'SESSION_NOT_FOUND';

  /// 音频导出稳定错误。
  static const String exportBusy = 'EXPORT_BUSY';
  static const String exportNoSpace = 'EXPORT_NO_SPACE';
  static const String exportCancelled = 'EXPORT_CANCELLED';
  static const String reencodeRequired = 'REENCODE_REQUIRED';
  static const String recordingsUnavailable = 'RECORDINGS_UNAVAILABLE';

  /// 模型生命周期稳定错误。
  static const String modelInUse = 'MODEL_IN_USE';
  static const String modelDeleteFailed = 'MODEL_DELETE_FAILED';
  static const String modelRollbackFailed = 'MODEL_ROLLBACK_FAILED';
  static const String modelRetryFailed = 'MODEL_RETRY_FAILED';
}
