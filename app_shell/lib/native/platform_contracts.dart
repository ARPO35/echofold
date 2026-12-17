/// Flutter 与 Android 原生层的通道契约。
library;

const String platformMethodsChannel = 'com.echofold.app/platform';
const String sessionEventsChannel = 'com.echofold.app/session_events';
const String amplitudeEventsChannel = 'com.echofold.app/amplitude_events';

abstract final class PlatformMethods {
  static const String startRecording = 'recording.start';
  static const String recordingCommand = 'recording.command';
  static const String recordingSnapshot = 'recording.snapshot';
  static const String recordingReopen = 'recording.reopen';
  static const String flushAsr = 'recording.flushAsr';
  static const String modelStatus = 'model.status';
  static const String modelImport = 'model.import';
  static const String modelDelete = 'model.delete';
  static const String modelRollback = 'model.rollback';
  static const String modelRetry = 'model.retry';
  static const String modelRerecognize = 'model.rerecognize';
  static const String recordingsList = 'recordings.list';
  static const String recordingsDelete = 'recordings.delete';
  static const String recordingsAckDeletion = 'recordings.ackDeletion';
  static const String recordingsExportAudio = 'recordings.exportAudio';
  static const String recordingsCancelExport = 'recordings.cancelExport';
  static const String diagnostics = 'diagnostics.summary';
  static const String openAppSettings = 'app.settings';
  static const String requestMicrophone = 'permission.microphone';
}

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
  static const String sessionActive = 'SESSION_ACTIVE';
  static const String sessionNotFound = 'SESSION_NOT_FOUND';
  static const String exportBusy = 'EXPORT_BUSY';
  static const String exportNoSpace = 'EXPORT_NO_SPACE';
  static const String exportCancelled = 'EXPORT_CANCELLED';
  static const String reencodeRequired = 'REENCODE_REQUIRED';
  static const String recordingsUnavailable = 'RECORDINGS_UNAVAILABLE';
  static const String modelInUse = 'MODEL_IN_USE';
  static const String modelDeleteFailed = 'MODEL_DELETE_FAILED';
  static const String modelRollbackFailed = 'MODEL_ROLLBACK_FAILED';
  static const String modelRetryFailed = 'MODEL_RETRY_FAILED';
}
