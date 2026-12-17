/// 录音页需要的设备与管理动作；不属于跨页面业务契约。
library;

import 'package:flutter/foundation.dart';

import '../../app/app_contract.dart';
import '../../intelligence/llm_settings.dart';
import '../../playback/playback_controller.dart';
import '../settings/app_settings.dart';

abstract interface class RecordingAdmin {
  LlmSettings get llmSettings;
  AppSettings get appSettings;
  PlaybackController? get playback;
  ValueListenable<RecordingUiState> get recordingLive;

  bool get modelReady;
  String get modelMessage;
  bool get canImportModel;
  bool get modelBusy;
  bool get connected;
  bool get permanentlyDenied;
  bool get recoveryRequired;
  bool get onlyRecording;

  bool get canStartRecording;
  bool get canPauseRecording;
  bool get canResumeRecording;
  bool get canStopRecording;

  bool get sessionsLoading;
  AppFailure? get sessionsFailure;
  AppFailure? get exportFailure;
  bool get exportReencodePending;
  String? get notice;

  Future<void> initialize();
  Future<void> startOnlyRecording();
  Future<void> refreshModel();
  Future<void> retryModel();
  Future<void> rollbackModel();
  Future<void> deleteModel();
  Future<void> openPermissionSettings();
  Future<void> refreshSessions();
  Future<void> generateTitle(String sessionId);
  Future<void> retryExportWithReencode();
  Future<void> copyDiagnostics({required bool json});
  Future<void> clearNotice();
  void clearExportFailure();
}
