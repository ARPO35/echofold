/// 录音页需要的设备与管理动作；不属于跨页面业务契约。
///
/// [EchoAppController] 只暴露通用录音/阅读/设置动作；模型生命周期、目录加载状态与
/// 一次性提示属于本机录音壳，放在窄接口里，测试适配器也只实现这里列出的能力。
library;

import 'package:flutter/foundation.dart';

import '../../app/app_contract.dart';
import '../../intelligence/llm_settings.dart';
import '../../playback/playback_controller.dart';
import '../settings/app_settings.dart';

abstract interface class RecordingAdmin {
  /// 组件设置区直接复用应用生命周期里的同一个设置实例。
  LlmSettings get llmSettings;

  /// 设置页与性能叠图共享的 UI 偏好；与 BYOK 设置分离。
  AppSettings get appSettings;

  /// 独立回听控制器；为空表示本构建未装配播放（例如纯录音测试）。
  PlaybackController? get playback;

  /// 录音页高频视图：只包含 [RecordingUiState]；纯振幅/计时变化不触发
  /// [EchoAppController] 的全局通知，列表与设置不随录音刷新重建。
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

  /// 目录是否正在读取；与空目录严格区分。
  bool get sessionsLoading;
  AppFailure? get sessionsFailure;

  /// 最近一次导出失败；音频格式不兼容时提供明确的重新编码入口。
  AppFailure? get exportFailure;
  bool get exportReencodePending;

  /// 一次性用户提示（如录音中禁止回听）；由页面显示后清除。
  String? get notice;

  Future<void> initialize();

  Future<void> startOnlyRecording();

  Future<void> refreshModel();

  Future<void> retryModel();

  Future<void> rollbackModel();

  Future<void> deleteModel();

  Future<void> openPermissionSettings();

  Future<void> refreshSessions();

  /// 手动为指定历史会话生成标题；由 BYOK 门禁决定能否请求，
  /// 失败原因写入一次性提示，不伪造成功。
  Future<void> generateTitle(String sessionId);

  Future<void> retryExportWithReencode();

  Future<void> copyDiagnostics({required bool json});

  Future<void> clearNotice();

  void clearExportFailure();
}