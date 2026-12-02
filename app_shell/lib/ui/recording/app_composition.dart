/// 生产装配：在应用生命周期内只构造一组数据库、处理器、播放/导出、设置与控制器。
///
/// 页面重建、切换底部页签、回到前台都不会重新创建这些实例；测试可以绕过本工厂，
/// 直接注入内存数据库和假平台。
library;

import '../../data/echo_database.dart';
import '../../data/semantic_store.dart';
import '../../data/transcript_store.dart';
import '../../diagnostics/diagnostics_service.dart';
import '../../diagnostics/platform_invoker.dart';
import '../../export/session_operations.dart';
import '../../intelligence/llm_settings.dart';
import '../../intelligence/secret_store.dart';
import '../../intelligence/semantic_processor.dart';
import '../../native/asr_event_bridge.dart';
import '../../playback/playback_controller.dart';
import '../settings/app_settings.dart';
import 'app_ports.dart';
import 'recording_app_controller.dart';
import 'recording_controller.dart';
import 'transcript_controller.dart';

/// 构造真实应用控制器；调用方负责在退出时 [RecordingAppController.disposeController]。
RecordingAppController buildProductionAppController({
  EchoDatabase? database,
  SecretStore? secretStore,
  RecordingController? recordingController,
  AsrEventBridge? asrBridge,
  SemanticProcessor? processor,
  SessionOperations? sessionOperations,
  DiagnosticsService? diagnosticsService,
}) {
  final EchoDatabase db = database ?? EchoDatabase.open();
  final RecordingController recording = recordingController ?? RecordingController();
  final AsrEventBridge bridge = asrBridge ?? AsrEventBridge();
  final SemanticStore semanticStore = SemanticStore(db);
  final LlmSettings settings =
      LlmSettings(db, secretStore ?? SecureStorageSecretStore());
  final SemanticProcessor semanticProcessor = processor ??
      SemanticProcessor(store: semanticStore, settings: settings);
  final SemanticProcessorPort processing = SemanticProcessorPort(semanticProcessor);
  final SessionOperations operations = sessionOperations ??
      SessionOperations(
        database: db,
        invoker: MethodChannelPlatformInvoker(),
      );
  final DiagnosticsService diagnostics = diagnosticsService ??
      DiagnosticsService(
        database: db,
        invoker: MethodChannelPlatformInvoker(),
      );
  final TranscriptController transcript = TranscriptController(
    bridge: bridge,
    store: TranscriptStore(db),
    onOverload: processing.setAsrOverloaded,
  );
  // UI 偏好与回听控制器共享同一实例；搓碟缓动开关按运行时值透传给播放模块。
  final AppSettings appSettings = AppSettings(db);
  final PlaybackController playback = PlaybackController(
    scratchEnabled: appSettings.scrubEasingListenable,
  );
  return RecordingAppController(
    database: db,
    recording: recording,
    transcript: transcript,
    semanticStore: semanticStore,
    llmSettings: settings,
    processing: processing,
    operations: SessionOperationsPort(operations),
    diagnosticsPort: DiagnosticsServicePort(diagnostics),
    appSettings: appSettings,
    playback: playback,
    bridge: bridge,
    ownsDatabase: database == null,
    ownsRecording: recordingController == null,
    ownsTranscript: true,
    ownsSettings: true,
    ownsProcessing: processor == null,
    ownsOperations: sessionOperations == null,
  );
}