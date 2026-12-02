/// 生产应用控制器：组合真实录音、持久投影、分层调度、会话操作与设置。
///
/// 只在本文件把各切片接起来：页面只依赖 [EchoAppController] 与 [RecordingAdmin]。
/// 数据库、处理器、播放/导出、设置、桥与录音控制器由 [EchoFoldApp] 生命周期持有；
/// 页面重建或切页只重建 widget，不关闭会话、不暂停录音、不重排队列。
library;

import 'dart:async';

import 'package:drift/drift.dart' show QueryRow;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../app/app_contract.dart';
import '../../data/echo_database.dart';
import '../../data/semantic_store.dart';
import '../../data/transcript_store.dart';
import '../../diagnostics/diagnostics_summary.dart';
import '../../domain/models.dart';
import '../../export/session_operations.dart' as export_ops;
import '../../intelligence/llm_settings.dart';
import '../../native/asr_event_bridge.dart';
import '../../native/platform_contracts.dart';
import '../../playback/playback_controller.dart';
import '../../playback/recording_catalog.dart';
import '../../playback/session_playback_service.dart' show PlaybackException;
import '../settings/app_settings.dart';
import 'app_ports.dart';
import 'reader_context.dart';
import 'recording_admin.dart';
import 'recording_controller.dart';
import 'transcript_controller.dart';

final class RecordingAppController extends EchoAppController
    implements RecordingAdmin {
  RecordingAppController({
    required this.database,
    required RecordingController recording,
    required TranscriptController transcript,
    required this.semanticStore,
    required LlmSettings llmSettings,
    required this.processing,
    required this.operations,
    required this.diagnosticsPort,
    AppSettings? appSettings,
    PlaybackController? playback,
    this.bridge,
    this.ownsDatabase = false,
    this.ownsRecording = false,
    this.ownsTranscript = false,
    this.ownsSettings = false,
    this.ownsProcessing = false,
    this.ownsOperations = false,
  })  : // 公开命名参数不能以下划线开头，私有字段只能显式赋值。
        // ignore: prefer_initializing_formals
        _recording = recording,
        // ignore: prefer_initializing_formals
        _transcript = transcript,
        // ignore: prefer_initializing_formals
        _llmSettings = llmSettings,
        _appSettings = appSettings ?? AppSettings(database),
        // ignore: prefer_initializing_formals
        _playback = playback,
        _titlesStore = TranscriptStore(database),
        _reader = ReaderContext() {
    _recordingLive = ValueNotifier<RecordingUiState>(this.recording);
    _recording.addListener(_onRecordingChanged);
    _transcript.addListener(_onTranscriptChanged);
    _llmSettings.state.addListener(_onSettingsChanged);
    _llmSettings.revision.addListener(_onSettingsChanged);
    _titlesSubscription = _titlesStore.watchTitles().listen(
      _onTitles,
      onError: (Object error) {
        _sessionsFailure = AppFailure(
            code: 'TITLES_READ', message: '标题读取失败：$error');
        _notify();
      },
    );
  }

  final EchoDatabase database;
  final SemanticStore semanticStore;
  final SemanticProcessingPort processing;
  final RecordingCatalogPort operations;
  final DiagnosticsPort diagnosticsPort;
  final AsrEventBridge? bridge;

  final RecordingController _recording;
  final TranscriptController _transcript;
  final LlmSettings _llmSettings;
  final AppSettings _appSettings;
  final PlaybackController? _playback;

  final bool ownsDatabase;
  final bool ownsRecording;
  final bool ownsTranscript;
  final bool ownsSettings;
  final bool ownsProcessing;
  final bool ownsOperations;

  final TranscriptStore _titlesStore;
  final ReaderContext _reader;
  late final ValueNotifier<RecordingUiState> _recordingLive;
  StreamSubscription<List<TitleRow>>? _titlesSubscription;

  final Map<String, TitlePresentation> _titles = <String, TitlePresentation>{};
  List<RecordingCatalogEntry> _catalog = const <RecordingCatalogEntry>[];
  List<SessionCardView> _sessions = const <SessionCardView>[];
  Map<String, _SessionMeta> _meta = const <String, _SessionMeta>{};
  DiagnosticsUiState _diagnostics = const DiagnosticsUiState.empty();

  bool _sessionsLoading = false;
  AppFailure? _sessionsFailure;
  AppFailure? _exportFailure;
  ({String sessionId, ExportFormat format})? _pendingExport;
  String? _notice;
  bool _onlyRecording = false;
  bool _modelRead = false;
  /// 最近一次原生确认的活动会话；只在它结束时清空阅读上下文。
  String? _lastRecordingSessionId;
  bool _started = false;
  bool _disposed = false;
  int _commandDepth = 0;
  /// 串行化打开会话，快速连续点击时只让最后一次真正生效，防止会话串台。
  int _openEpoch = 0;
  Future<void> _openTail = Future<void>.value();

  // ---- EchoAppController ----

  @override
  TranscriptUiState get transcript {
    final TranscriptUiState base = transcriptState;
    return TranscriptUiState(
      sessionId: base.sessionId,
      segments: List<SegmentView>.unmodifiable(
          base.segments.map(_reader.apply)),
      mode: base.mode,
      livePartialText: base.livePartialText,
      livePartialStartMs: base.livePartialStartMs,
      livePartialEndMs: base.livePartialEndMs,
      asrLagMs: base.asrLagMs,
      failure: base.failure,
    );
  }

  /// 子控制器原始状态；避免 `transcript` getter 与字段同名递归。
  TranscriptUiState get transcriptState => _transcript.transcript;

  @override
  RecordingUiState get recording {
    final RecordingUiState state = recordingState;
    return RecordingUiState(
      state: state.state,
      amplitudes: state.amplitudes,
      sessionId: state.sessionId,
      sessionTitle: _titles[state.sessionId ?? '']?.displayTitle,
      elapsedMs: state.elapsedMs,
      gapCount: _meta[state.sessionId ?? '']?.gapCount ?? 0,
      transcriptAvailable: true,
      storageWarning: state.storageWarning,
      failure: state.failure,
      isDispatching: state.isDispatching,
    );
  }

  RecordingUiState get recordingState => _recording.state;

  @override
  List<SessionCardView> get sessions => _sessions;

  @override
  SettingsUiState get settings => SettingsUiState(
        thresholds: _llmSettings.thresholds,
        byok: _llmSettings.state.value,
        modelStatus: modelMessage,
        storageWarning: recordingState.storageWarning,
      );

  @override
  DiagnosticsUiState get diagnostics => _diagnostics;

  @override
  String? get selectedSessionId {
    final String id = _transcript.transcript.sessionId;
    return id.isEmpty ? null : id;
  }

  // ---- RecordingAdmin ----

  @override
  LlmSettings get llmSettings => _llmSettings;

  @override
  AppSettings get appSettings => _appSettings;

  @override
  PlaybackController? get playback => _playback;

  @override
  ValueListenable<RecordingUiState> get recordingLive => _recordingLive;

  @override
  bool get modelReady => _recording.modelReady;

  @override
  String get modelMessage => _recording.modelMessage;

  @override
  bool get canImportModel => _recording.canImportModel;

  @override
  bool get modelBusy => _recording.busy;

  @override
  bool get connected => _recording.connected;

  @override
  bool get permanentlyDenied => _recording.permanentlyDenied;

  @override
  bool get recoveryRequired => _recording.recoveryRequired;

  @override
  bool get onlyRecording => _onlyRecording || _recording.onlyRecording;

  @override
  bool get canStartRecording => _recording.canStart;

  @override
  bool get canPauseRecording => _recording.canPause;

  @override
  bool get canResumeRecording => _recording.canResume;

  @override
  bool get canStopRecording => _recording.canStop;

  @override
  bool get sessionsLoading => _sessionsLoading;

  @override
  AppFailure? get sessionsFailure => _sessionsFailure;

  @override
  AppFailure? get exportFailure => _exportFailure;

  @override
  bool get exportReencodePending => _pendingExport != null;

  @override
  String? get notice => _notice;

  @override
  Future<void> initialize() async {
    if (!_started) {
      _started = true;
      await _llmSettings.load();
      await processing.start();
    }
    if (!_recording.connected || !_recording.ready) {
      await _recording.connect();
    }
    if (!_modelRead && _recording.connected) {
      _modelRead = true;
      await _recording.refreshModel();
    }
    await refreshSessions();
    _syncSessionFromRecording();
  }

  @override
  Future<void> startOnlyRecording() async {
    await _recording.startOnlyRecording();
    _syncSessionFromRecording();
  }

  @override
  Future<void> refreshModel() async {
    await _recording.refreshModel();
    _notify();
  }

  @override
  Future<void> retryModel() async {
    await _recording.retryModel();
    _notify();
  }

  @override
  Future<void> rollbackModel() async {
    await _recording.rollbackModel();
    _notify();
  }

  @override
  Future<void> deleteModel() async {
    await _recording.deleteModel();
    _notify();
  }

  @override
  Future<void> openPermissionSettings() => _recording.openSettings();

  @override
  Future<void> refreshSessions() async {
    if (_sessionsLoading) return;
    _sessionsLoading = true;
    _notify();
    try {
      final List<RecordingCatalogEntry> catalog = await operations.loadSessions();
      final List<QueryRow> rows = await database.customSelect(
        'SELECT id, gap_count, failure_label, duration_ms FROM sessions',
      ).get();
      final Map<String, _SessionMeta> meta = <String, _SessionMeta>{
        for (final QueryRow row in rows)
          row.read<String>('id'): _SessionMeta(
            gapCount: row.read<int>('gap_count'),
            failureLabel: row.readNullable<String>('failure_label'),
            durationMs: row.read<int>('duration_ms'),
          ),
      };
      final List<QueryRow> titleRows =
          await database.customSelect('SELECT * FROM titles').get();
      for (final QueryRow row in titleRows) {
        _titles[row.read<String>('session_id')] = _titleFromRow(row);
      }
      _catalog = catalog;
      _meta = meta;
      _sessionsFailure = null;
      _recomputeSessions();
    } catch (error) {
      _sessionsFailure = AppFailure(
          code: 'SESSIONS_READ', message: '录音列表读取失败：$error');
    } finally {
      _sessionsLoading = false;
      _publishRecording();
      _notify();
    }
  }

  @override
  Future<void> generateTitle(String sessionId) async {
    if (sessionId.isEmpty) return;
    final String? reason = await processing.generateTitle(sessionId);
    if (_disposed) return;
    if (reason != null) {
      _notice = reason;
      _notify();
      return;
    }
    await refreshSessions();
    _notice = '标题已生成';
    _notify();
  }

  @override
  Future<void> retryExportWithReencode() async {
    final ({String sessionId, ExportFormat format})? pending = _pendingExport;
    if (pending == null) return;
    _pendingExport = null;
    _exportFailure = null;
    await _runExport(pending.sessionId, pending.format, allowReencode: true);
  }

  @override
  Future<void> copyDiagnostics({required bool json}) async {
    try {
      final String text = json ? await diagnosticsPort.json() : await diagnosticsPort.markdown();
      await Clipboard.setData(ClipboardData(text: text));
      _notice = json ? '诊断 JSON 已复制' : '诊断摘要已复制';
    } catch (error) {
      _notice = '诊断导出失败：$error';
    }
    _notify();
  }

  @override
  Future<void> clearNotice() async {
    if (_notice == null) return;
    _notice = null;
    _notify();
  }

  @override
  void clearExportFailure() {
    if (_exportFailure == null && _pendingExport == null) return;
    _exportFailure = null;
    _pendingExport = null;
    _notify();
  }

  // ---- 录音动作 ----

  @override
  Future<void> toggleRecording() async {
    final PlaybackController? playback = _playback;
    if (playback != null &&
        playback.value.active &&
        (_recording.canStart || _recording.canResume)) {
      await playback.exit();
    }
    if (_recording.canStart) {
      await _recording.start();
      _syncSessionFromRecording();
      return;
    }
    if (_recording.canPause) {
      await _pauseAndFlush();
      return;
    }
    if (_recording.canResume) {
      await _recording.resume();
      _syncSessionFromRecording();
    }
  }

  Future<void> _pauseAndFlush() async {
    if (!_recording.canPause) return;
    final String? sessionId = _recording.state.sessionId;
    _commandDepth++;
    try {
      await _recording.pause();
    } finally {
      _commandDepth--;
    }
    if (_recording.state.failure != null) {
      _notify();
      return;
    }
    if (sessionId != null) await _flushConfirmed(sessionId);
    _syncSessionFromRecording();
    await refreshSessions();
  }

  @override
  Future<void> stopRecording() async {
    if (!_recording.canStop) return;
    final String? sessionId = _recording.state.sessionId;
    _commandDepth++;
    try {
      await _recording.stop();
    } finally {
      _commandDepth--;
    }
    if (_recording.state.failure != null) {
      _syncSessionFromRecording();
      await refreshSessions();
      return;
    }
    if (sessionId != null) await _flushConfirmed(sessionId);
    _syncSessionFromRecording();
    await refreshSessions();
  }

  @override
  Future<void> endSessionBySwipe() async {
    await stopRecording();
  }

  /// 只在原生命令成功后，等对应证据提交，再按本次确认的采集水位冲刷一次。
  /// UI 点按、无效命令与切页都不会进入这里。
  Future<void> _flushConfirmed(String sessionId) async {
    final int? watermark =
        _recording.confirmedCapturedSessionId == sessionId
            ? _recording.confirmedCapturedMs
            : null;
    if (watermark == null || watermark < 0) return;
    await _transcript.settled;
    if (_disposed) return;
    await processing.flush(sessionId, throughCapturedMs: watermark);
  }

  @override
  Future<void> createIdleSession() async {
    // 原生 START 会在开始录音时创建会话；空闲态只清空当前阅读上下文。
    _syncSession(null);
  }

  @override
  Future<void> selectSession(String sessionId) async {
    if (sessionId.isEmpty) return;
    if (_recordingActiveForOther(sessionId)) {
      _notice = '请先结束并保存当前录音，再切换历史会话。';
      _notify();
      return;
    }
    _syncSession(sessionId);
  }

  @override
  Future<void> openRecording(String recordingId) async {
    if (_disposed || recordingId.isEmpty) return;
    final int epoch = ++_openEpoch;
    final Future<void> previous = _openTail;
    final Completer<void> gate = Completer<void>();
    _openTail = gate.future;
    await previous;
    try {
      if (_disposed || epoch != _openEpoch) return;
      final RecordingUiState current = recordingState;

      // 点自己且已经处于可续录暂停：保持暂停与阅读上下文，不重复封存/重开。
      if (current.sessionId == recordingId && current.state == SessionState.paused) {
        if (selectedSessionId != recordingId) {
          _syncSession(recordingId);
          await _transcript.settled;
          _notify();
        }
        return;
      }
      // 打开/保存录音与回听互斥：先退出播放，再操作采集与封存。
      final PlaybackController? playback = _playback;
      if (playback != null && playback.value.active) {
        await playback.exit();
        if (_disposed || epoch != _openEpoch) return;
      }
      // 保存失败的活动会话必须先重试保存，不能用“打开别的”绕过旧证据。
      if (current.sessionId != null && current.state == SessionState.failed) {
        _notice = '当前录音保存失败，请先重试保存后再打开录音。';
        _notify();
        return;
      }
      // 点自己且仍在录制等状态：先保存封存，再以同一 ID 重开为暂停，
      // 绝不把正在录的会话原样留在 RECORDING 让列表点击看起来无效。
      if (current.isActive) {
        if (!await _saveActiveForOpen()) return;
        if (_disposed || epoch != _openEpoch) return;
      }

      final int asrStartSeq;
      try {
        // 无已有段时正常返回 0；查询真正失败必须中止，不能重用同会话旧 seq/finalId。
        asrStartSeq = await _titlesStore.nextEventSeq(recordingId);
      } catch (error) {
        _notice = '无法读取已有转写尾部，未打开录音：$error';
        _notify();
        return;
      }
      if (_disposed || epoch != _openEpoch) return;
      _commandDepth++;
      bool opened;
      try {
        opened = await _recording.openExisting(recordingId, asrStartSeq: asrStartSeq);
      } finally {
        _commandDepth--;
      }
      if (!opened) {
        _notice = '打开录音失败：${recordingState.failure?.message ?? '请重试'}';
        _notify();
        return;
      }
      if (_disposed || epoch != _openEpoch) return;
      _lastRecordingSessionId = recordingId;
      _syncSession(recordingId);
      // 等持久投影把已存原始/衍生转写读回，再放开全局通知。
      await _transcript.settled;
      await refreshSessions();
      _notify();
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  /// 打开别的会话前保存当前活动录音：停止（封存）、等待最后 ASR 事件交付并落盘、
  /// 最后一次按确认水位冲刷，然后释放旧阅读上下文。任一步失败都返回 false 并保留现场。
  Future<bool> _saveActiveForOpen() async {
    if (!_recording.canStop) {
      _notice = '当前录音仍在处理中，请稍后再打开其他录音。';
      _notify();
      return false;
    }
    final String? sessionId = recordingState.sessionId;
    _commandDepth++;
    try {
      await _recording.stop();
    } finally {
      _commandDepth--;
    }
    if (recordingState.failure != null) {
      _notice = '保存当前录音失败：${recordingState.failure!.message}';
      _notify();
      await refreshSessions();
      return false;
    }
    if (sessionId != null) {
      // 原生必须先把最后 FINAL 交给 Flutter，再切会话；否则迟到事件会被过滤丢证。
      await _recording.flushAsr(sessionId);
      await _transcript.settled;
      final int? watermark = _recording.confirmedCapturedSessionId == sessionId
          ? _recording.confirmedCapturedMs
          : null;
      if (watermark != null && watermark >= 0) {
        await processing.flush(sessionId, throughCapturedMs: watermark);
      }
    }
    _syncSessionFromRecording();
    await refreshSessions();
    return true;
  }


  bool _recordingActiveForOther(String sessionId) {
    final RecordingUiState state = recordingState;
    return state.isActive &&
        state.sessionId != null &&
        state.sessionId != sessionId;
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    final RecordingUiState state = recordingState;
    // 只保护正在录音/暂停/封存的活动会话本身；录音期间删除其他历史会话是允许的。
    if (state.isActive && state.sessionId == sessionId) {
      _notice = '录音进行中，不能删除当前会话。';
      _notify();
      return;
    }
    try {
      await operations.deleteSession(sessionId);
      if (selectedSessionId == sessionId) _syncSession(null);
      await refreshSessions();
    } on export_ops.SessionOperationsException catch (error) {
      // 原生错误已区分“录音/播放/导出/另一删除占用”，不再一律说成当前会话。
      _notice = error.code == PlatformErrorCodes.sessionActive
          ? '暂时无法删除：${error.message}'
          : '删除失败：${error.message}';
      _notify();
    } catch (error) {
      _notice = '删除失败：$error';
      _notify();
    }
  }

  // ---- 阅读动作 ----

  @override
  Future<void> expandSegment(String segmentId) async {
    final SegmentView? view = _effectiveSegment(segmentId);
    if (view == null || view.isGap) return;
    _reader.expandFrom(segmentId, view.visibleLayer);
    _notify();
  }

  @override
  Future<void> collapseSegment(String segmentId) async {
    _reader.collapse(segmentId);
    _notify();
  }

  @override
  Future<void> toggleSegmentLock(String segmentId) async {
    final SegmentView? view = _effectiveSegment(segmentId);
    if (view == null) return;
    if (_reader.targetFor(segmentId) != null) {
      _reader.unlock(segmentId);
    } else {
      _reader.lock(segmentId, view.visibleLayer);
    }
    _notify();
  }

  SegmentView? _effectiveSegment(String segmentId) {
    for (final SegmentView view in transcriptState.segments) {
      if (view.segment.id == segmentId) return view;
    }
    return null;
  }

  @override
  Future<void> rerecognizeSegment(String segmentId) async {
    await _transcript.rerecognizeSegment(segmentId);
    _notify();
  }

  @override
  Future<void> editL1(String segmentId, String text) async {
    if (text.trim().isEmpty) {
      _notice = '空白修订不会写入。';
      _notify();
      return;
    }
    await semanticStore.editUserText(segmentId, text);
    await _transcript.settled;
  }

  @override
  Future<void> deleteUserL1(String segmentId) async {
    await semanticStore.deleteUserText(segmentId);
    await _transcript.settled;
  }

  @override
  Future<void> retryProcessing(String segmentId) async {
    final String? sessionId = selectedSessionId;
    if (sessionId == null) return;
    await semanticStore.retryFailed(sessionId, segmentId);
    await processing.retry(sessionId, segmentId);
  }

  @override
  Future<void> playSegment(String segmentId) async {
    final String? sessionId = selectedSessionId;
    if (sessionId == null) return;
    final PlaybackController? playback = _playback;
    if (playback != null) {
      final SegmentView? view = _effectiveSegment(segmentId);
      if (view == null) return;
      final SessionState state = recordingState.state;
      if (state == SessionState.recording || state == SessionState.stopping) {
        await requestPlaybackWhileRecording(segmentId);
        return;
      }
      await playback.startSegment(
        sessionId,
        segmentId,
        startMs: view.segment.capturedStartMs,
        endMs: view.segment.capturedEndMs,
        chunkIds: view.segment.chunkIds,
      );
      return;
    }
    if (recordingState.isActive) {
      await requestPlaybackWhileRecording(segmentId);
      return;
    }
    try {
      await operations.playSegment(sessionId, segmentId);
    } on PlaybackException catch (error) {
      _notice = error.message;
      _notify();
    } catch (error) {
      _notice = '回听失败：$error';
      _notify();
    }
  }

  @override
  Future<void> requestPlaybackWhileRecording(String segmentId) async {
    _notice = '请先手动暂停当前录音，再回听音频。';
    _notify();
  }

  @override
  Future<void> copySegment(String segmentId) async {
    final SegmentView? view = _effectiveSegment(segmentId);
    if (view == null) return;
    await Clipboard.setData(ClipboardData(text: view.visibleText));
    _notice = '已复制当前文字';
    _notify();
  }

  @override
  Future<void> setFreeReading(bool free) async {
    await _transcript.setFreeReading(free);
    _reader.setFreeReading(free);
    _notify();
  }

  // ---- 设置与导出 ----

  @override
  Future<void> setBatchThresholds(BatchThresholds thresholds) async {
    // 非法值由 LlmSettings 拒绝且不写；这里不吞异常，页面负责提示。
    await _llmSettings.setBatchThresholds(thresholds);
    _notify();
  }

  @override
  Future<void> saveByok({
    required String baseUrl,
    required String? correctionModel,
    required String? foldingModel,
    required String apiKey,
    required bool enabled,
    required bool hostConsent,
  }) async {
    await _llmSettings.saveByok(
      baseUrl: baseUrl,
      correctionModel: correctionModel,
      foldingModel: foldingModel,
      apiKey: apiKey,
      enabled: enabled,
      hostConsent: hostConsent,
    );
    _notify();
  }

  @override
  Future<void> checkByok() async {
    await _llmSettings.fetchModels();
    _notify();
  }

  @override
  Future<void> exportSession({
    required String sessionId,
    required ExportFormat format,
  }) async {
    if (sessionId.isEmpty) return;
    _exportFailure = null;
    _pendingExport = null;
    await _runExport(sessionId, format, allowReencode: false);
  }

  Future<void> _runExport(String sessionId, ExportFormat format,
      {required bool allowReencode}) async {
    try {
      final export_ops.ExportResult result = await operations.exportSession(
        sessionId: sessionId,
        format: _exportFormat(format),
        allowReencode: allowReencode,
      );
      if (result.cancelled) {
        _notice = '已取消导出，未写入文件。';
      } else {
        _notice = '导出完成：${result.destination?.path ?? '已保存'}';
      }
      _exportFailure = null;
    } on export_ops.ExportException catch (error) {
      if (error.reencodeRequired && !allowReencode) {
        _exportFailure = AppFailure(
          code: error.code,
          message: '音频格式与目标不兼容，需要重新编码。',
        );
        _pendingExport = (sessionId: sessionId, format: format);
      } else {
        _exportFailure =
            AppFailure(code: error.code, message: error.message);
      }
    } catch (error) {
      _exportFailure = AppFailure(
          code: 'EXPORT_FAILED', message: '导出失败：$error');
    }
    _notify();
  }

  static export_ops.ExportFormat _exportFormat(ExportFormat format) =>
      switch (format) {
        ExportFormat.markdown => export_ops.ExportFormat.markdown,
        ExportFormat.json => export_ops.ExportFormat.json,
        ExportFormat.audio => export_ops.ExportFormat.audio,
      };

  @override
  Future<void> importModel() async {
    await _recording.importModel();
    _notify();
  }

  @override
  Future<void> retryPlaceholder() async {
    await _recording.retryModel();
    _notify();
  }

  @override
  Future<void> setOnlyRecording(bool onlyRecording) async {
    _onlyRecording = onlyRecording;
    _notify();
  }

  @override
  Future<void> refreshDiagnostics() async {
    try {
      _diagnostics = _mapDiagnostics(await diagnosticsPort.collect());
    } catch (error) {
      _diagnostics = DiagnosticsUiState(
        entries: <String>['诊断读取失败：$error'],
        queueRows: const <QueueRow>[],
        gapRanges: const <String>[],
      );
    }
    _notify();
  }

  @override
  Future<void> disposeController() async {
    if (_disposed) return;
    _disposed = true;
    await _titlesSubscription?.cancel();
    _titlesSubscription = null;
    _recording.removeListener(_onRecordingChanged);
    _transcript.removeListener(_onTranscriptChanged);
    _llmSettings.state.removeListener(_onSettingsChanged);
    _llmSettings.revision.removeListener(_onSettingsChanged);
    if (ownsProcessing) await processing.dispose();
    if (ownsTranscript) _transcript.dispose();
    if (ownsOperations) await operations.dispose();
    if (ownsSettings) _llmSettings.dispose();
    _playback?.dispose();
    _appSettings.dispose();
    if (ownsRecording) _recording.dispose();
    _recordingLive.dispose();
    if (ownsDatabase) await database.close();
    super.dispose();
  }

  // ---- 内部 ----

  void _onRecordingChanged() {
    if (_disposed) return;
    if (_commandDepth == 0) _syncSessionFromRecording();
    _publishRecording();
    // 只有纯振幅/时钟变化可以跳过全局通知；连接、权限、忙碌、模型、模式与
    // 快照业务字段等 state 通知即使没有改变 RecordingUiState 也必须全局重建。
    if (_recording.lastEmitKind == RecordingEmitKind.state) _notify();
  }

  /// 更新录音页视图快照；内容完全相同（含同值振幅引用）时不触发胶囊重建。
  void _publishRecording() {
    if (_disposed) return;
    final RecordingUiState next = recording;
    if (_sameRecordingView(_recordingLive.value, next)) return;
    _recordingLive.value = next;
  }

  /// 高频字段（elapsedMs/amplitudes）允许变化；其余字段任何变化都必须全局通知。
  /// 振幅列表由控制器复用同一实例，故这里只比较引用，不做深比较或重建。
  static bool _sameRecordingView(RecordingUiState a, RecordingUiState b) =>
      a.state == b.state &&
      a.sessionId == b.sessionId &&
      a.sessionTitle == b.sessionTitle &&
      a.elapsedMs == b.elapsedMs &&
      a.gapCount == b.gapCount &&
      a.transcriptAvailable == b.transcriptAvailable &&
      a.storageWarning == b.storageWarning &&
      a.isDispatching == b.isDispatching &&
      a.failure?.code == b.failure?.code &&
      a.failure?.message == b.failure?.message &&
      identical(a.amplitudes, b.amplitudes);

  void _onTranscriptChanged() {
    if (_disposed) return;
    _notify();
  }

  void _onSettingsChanged() {
    if (_disposed) return;
    _notify();
  }

  void _onTitles(List<TitleRow> rows) {
    if (_disposed) return;
    for (final TitleRow row in rows) {
      // 持久行已带 revealedAtUtc 与 pendingFirstReveal；新版本在未 revealed 时
      // 继承首次展示资格，revealed 后普通更新不会重新获得。
      _titles[row.sessionId] = _presentation(row);
    }
    _recomputeSessions();
    _publishRecording();
    _notify();
  }

  void _syncSessionFromRecording() {
    final String? next = _recording.state.sessionId;
    if (next != null && next.isNotEmpty) {
      _lastRecordingSessionId = next;
      _syncSession(next);
      return;
    }
    // 空闲态不强行清空用户选中的历史会话；只在刚结束的活动会话释放后清空。
    if (_lastRecordingSessionId != null) {
      _lastRecordingSessionId = null;
      _syncSession(null);
    }
  }

  void _syncSession(String? sessionId) {
    if (_reader.sessionId == sessionId &&
        _transcript.transcript.sessionId == (sessionId ?? '')) {
      return;
    }
    _reader.setSession(sessionId);
    _transcript.setSession(sessionId);
    _notify();
  }

  void _recomputeSessions() {
    final List<SessionCardView> cards = <SessionCardView>[];
    for (final RecordingCatalogEntry entry in _catalog) {
      final _SessionMeta? meta = _meta[entry.sessionId];
      final TitlePresentation title = _titles[entry.sessionId] ??
          TitlePresentation(
            sessionId: entry.sessionId,
            placeholder: formatSessionDate(entry.createdAtUtcMs),
          );
      cards.add(SessionCardView(
        session: SessionRecord(
          id: entry.sessionId,
          placeholderTitle: title.placeholder,
          createdAtUtcMs: entry.createdAtUtcMs,
          state: entry.state,
          title: title.latestTitle,
          durationMs: meta?.durationMs ?? entry.capturedMs,
          gapCount: meta?.gapCount ?? 0,
          failureLabel: meta?.failureLabel,
          audioBytes: entry.audioBytes,
        ),
        title: title,
      ));
    }
    cards.sort((SessionCardView a, SessionCardView b) =>
        b.session.createdAtUtcMs.compareTo(a.session.createdAtUtcMs));
    _sessions = List<SessionCardView>.unmodifiable(cards);
  }

  TitlePresentation _titleFromRow(QueryRow row) => TitlePresentation(
        sessionId: row.read<String>('session_id'),
        placeholder: row.read<String>('placeholder'),
        latestTitle: row.readNullable<String>('latest_title'),
        latestVersionId: row.readNullable<String>('latest_version_id'),
        generatedAtUtcMs: row.readNullable<int>('generated_at_utc'),
      );

  TitlePresentation _presentation(TitleRow row) => TitlePresentation(
        sessionId: row.sessionId,
        placeholder: row.placeholder,
        latestTitle: row.latestTitle,
        latestVersionId: row.latestVersionId,
        generatedAtUtcMs: row.generatedAtUtc,
      );

  DiagnosticsUiState _mapDiagnostics(DiagnosticSnapshot snapshot) {
    final List<String> entries = <String>[
      '版本：${snapshot.appVersion}',
      '设备：${snapshot.deviceLabel}',
      '生成：${formatSessionDate(snapshot.generatedAtUtcMs)}',
      if (snapshot.modelStatus != null) '模型：${snapshot.modelStatus}',
      if (snapshot.encoding != null) '编码：${snapshot.encoding}',
      if (snapshot.storageFreeBytes != null)
        '可用存储：${snapshot.storageFreeBytes} 字节',
      if (snapshot.llmStatus != null) 'LLM：${snapshot.llmStatus}',
      '会话：${snapshot.sessions.length} · 音频块：${snapshot.chunks.length}',
      for (final String error in snapshot.errors) '错误：$error',
    ];
    return DiagnosticsUiState(
      entries: List<String>.unmodifiable(entries),
      queueRows: List<QueueRow>.unmodifiable(<QueueRow>[
        for (final DiagnosticQueue queue in snapshot.queues)
          QueueRow(
            name: queue.name,
            capacity: queue.capacity,
            depth: queue.depth,
            highWatermark: queue.highWatermark,
            oldestAgeMs: queue.oldestAgeMs,
          ),
      ]),
      gapRanges: List<String>.unmodifiable(<String>[
        ...snapshot.gapRanges,
        ...snapshot.lossRanges.map((String range) => '损失 $range'),
      ]),
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}

/// 会话表中的真实元数据；缺失时由原生目录提供时长。
final class _SessionMeta {
  const _SessionMeta({
    required this.gapCount,
    required this.failureLabel,
    required this.durationMs,
  });

  final int gapCount;
  final String? failureLabel;
  final int durationMs;
}