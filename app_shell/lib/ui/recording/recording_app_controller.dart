/// 生产应用控制器：组合真实录音、持久投影、分层调度、会话操作与设置。
///
/// 页面只依赖 [EchoAppController] 与 [RecordingAdmin]；数据库、处理器、播放/导出、
/// 设置与录音控制器由 [EchoFoldApp] 生命周期持有。
library;

import 'dart:async';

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
import '../../native/platform_contracts.dart';
import '../../playback/playback_controller.dart';
import '../../playback/recording_catalog.dart';
import '../settings/app_settings.dart';
import 'app_ports.dart';
import 'reader_context.dart';
import 'recording_admin.dart';
import 'recording_catalog_summary.dart';
import 'recording_controller.dart';
import 'recording_handoff.dart';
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
    this.ownsDatabase = false,
    this.ownsRecording = false,
    this.ownsTranscript = false,
    this.ownsSettings = false,
    this.ownsProcessing = false,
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
        _reader = ReaderContext(),
        _catalogSummary = RecordingCatalogSummary(database),
        _handoff = RecordingHandoff(
          transcript: transcript,
          processing: processing,
        ) {
    _recordingLive = ValueNotifier<RecordingUiState>(this.recording);
    _recording.addListener(_onRecordingChanged);
    _transcript.addListener(_onSourceChanged);
    _llmSettings.state.addListener(_onSourceChanged);
    _llmSettings.revision.addListener(_onSourceChanged);
    _titlesSubscription = _titlesStore.watchTitles().listen(
      _onTitles,
      onError: (Object error) {
        _sessionsFailure = AppFailure(code: 'TITLES_READ', message: '标题读取失败：$error');
        _notify();
      },
    );
  }

  final EchoDatabase database;
  final SemanticStore semanticStore;
  final SemanticProcessingPort processing;
  final RecordingCatalogPort operations;
  final DiagnosticsPort diagnosticsPort;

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

  final TranscriptStore _titlesStore;
  final ReaderContext _reader;
  final RecordingCatalogSummary _catalogSummary;
  final RecordingHandoff _handoff;
  late final ValueNotifier<RecordingUiState> _recordingLive;
  StreamSubscription<List<TitleRow>>? _titlesSubscription;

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

  /// 交付未确认的交接；任何改变会话的操作都必须先重试它，不能绕过尾部。
  _PendingHandoff? _pendingHandoff;
  Future<bool>? _handoffRetry;
  bool _handoffActive = false;

  /// 交接未完成时保持旧阅读证据，直到用户下一次显式改变会话。
  bool _holdReadingContext = false;
  static const String _handoffBusyNotice = '正在确认上一段录音的转写交付，请稍后再试。';

  /// 串行化打开会话，快速连续点击时只让最后一次真正生效，防止会话串台。
  int _openEpoch = 0;
  Future<void> _openTail = Future<void>.value();

  // ---- EchoAppController ----

  @override
  TranscriptUiState get transcript {
    final TranscriptUiState base = _transcript.transcript;
    return TranscriptUiState(
      sessionId: base.sessionId,
      segments: List<SegmentView>.unmodifiable(base.segments.map(_reader.apply)),
      mode: base.mode,
      livePartialText: base.livePartialText,
      livePartialStartMs: base.livePartialStartMs,
      livePartialEndMs: base.livePartialEndMs,
      asrLagMs: base.asrLagMs,
      failure: base.failure,
    );
  }

  @override
  RecordingUiState get recording {
    final RecordingUiState state = _recording.state;
    return RecordingUiState(
      state: state.state,
      amplitudes: state.amplitudes,
      sessionId: state.sessionId,
      elapsedMs: state.elapsedMs,
      storageWarning: state.storageWarning,
      failure: state.failure,
      isDispatching: state.isDispatching,
    );
  }

  @override
  List<SessionCardView> get sessions => _catalogSummary.cards;

  @override
  SettingsUiState get settings => SettingsUiState(
        thresholds: _llmSettings.thresholds,
        byok: _llmSettings.state.value,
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
    if (!await _canChangeSession()) return;
    await _recording.startOnlyRecording();
    _syncSessionFromRecording();
  }

  Future<void> _notifyAfter(Future<void> Function() action) async {
    await action();
    _notify();
  }

  @override
  Future<void> refreshModel() => _notifyAfter(_recording.refreshModel);
  @override
  Future<void> retryModel() => _notifyAfter(_recording.retryModel);
  @override
  Future<void> rollbackModel() => _notifyAfter(_recording.rollbackModel);
  @override
  Future<void> deleteModel() => _notifyAfter(_recording.deleteModel);

  @override
  Future<void> openPermissionSettings() => _recording.openSettings();

  @override
  Future<void> refreshSessions() async {
    if (_sessionsLoading) return;
    _sessionsLoading = true;
    _notify();
    try {
      final List<RecordingCatalogEntry> catalog;
      try {
        catalog = await operations.loadSessions();
      } catch (error) {
        // 原生目录本身不可读：保留已缓存卡片，只报目录错误。
        _sessionsFailure = AppFailure(code: 'SESSIONS_READ', message: '录音列表读取失败：$error');
        return;
      }
      _sessionsFailure = await _catalogSummary.refresh(catalog: catalog);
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
      _showNotice(reason);
      return;
    }
    await refreshSessions();
    _showNotice('标题已生成');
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
      _showNotice(json ? '诊断 JSON 已复制' : '诊断摘要已复制');
    } catch (error) {
      _showNotice('诊断导出失败：$error');
    }
  }

  @override
  Future<void> clearNotice() async {
    if (_notice == null) return;
    // 尾部未确认的提示保持到重试成功或会话被删除；普通一次性提示照常清除。
    if (_pendingHandoff != null && _notice == _pendingHandoff!.notice) return;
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
    if (!await _canChangeSession()) return;
    final PlaybackController? playback = _playback;
    if (playback != null &&
        playback.value.active &&
        (_recording.canStart || _recording.canResume)) {
      await playback.exit();
    }
    if (_recording.canStart) {
      await _recording.start();
      _syncSessionFromRecording();
    } else if (_recording.canPause) {
      await _finishRecordingCommand(_recording.pause, sealed: false);
    } else if (_recording.canResume) {
      await _recording.resume();
      _syncSessionFromRecording();
    }
  }

  Future<RecordingHandoffOutcome?> _runRecordingCommand({
    required Future<void> Function() command,
    required bool sealed,
  }) async {
    final String? sessionId = _recording.state.sessionId;
    RecordingHandoffOutcome? outcome;
    _commandDepth++;
    try {
      await command();
      if (_recording.state.failure == null && sessionId != null) {
        outcome = await _completeHandoff(sessionId, sealed: sealed);
      }
    } finally {
      _commandDepth--;
    }
    return outcome;
  }

  Future<void> _finishRecordingCommand(
    Future<void> Function() command, {
    required bool sealed,
  }) async {
    final RecordingHandoffOutcome? outcome =
        await _runRecordingCommand(command: command, sealed: sealed);
    // 交接未完整时保留旧阅读证据；音频已写入，不标成封存失败。
    if (outcome == null || outcome.complete) _syncSessionFromRecording();
    await refreshSessions();
  }

  @override
  Future<void> stopRecording() async {
    if (!_recording.canStop) return;
    await _finishRecordingCommand(_recording.stop, sealed: true);
  }

  @override
  Future<void> endSessionBySwipe() => stopRecording();

  /// 原生命令确认成功后的唯一交接入口：排空、等待写入可读、按本次水位冲刷。
  /// 只有排空未确认保留阻塞重试；持久写/读或分层失败只产生可见提示。
  Future<RecordingHandoffOutcome?> _completeHandoff(
    String sessionId, {
    required bool sealed,
  }) async {
    final ({String sessionId, int capturedMs})? capture = _recording.confirmedCapture;
    if (capture == null || capture.sessionId != sessionId || capture.capturedMs < 0) {
      return null;
    }
    final int capturedMs = capture.capturedMs;
    final RecordingHandoffOutcome outcome = await _runHandoff(sessionId, capturedMs);
    if (_disposed) return outcome;
    _applyHandoffOutcome(outcome, sessionId: sessionId, capturedMs: capturedMs, sealed: sealed);
    return outcome;
  }

  Future<RecordingHandoffOutcome> _runHandoff(String sessionId, int capturedMs) async {
    _handoffActive = true;
    try {
      return await _handoff.complete(
        recording: _recording,
        sessionId: sessionId,
        capturedMs: capturedMs,
      );
    } finally {
      _handoffActive = false;
    }
  }

  /// 把一次交接结果写回阻塞重试与可见提示；重试路径传入 [retrying]。
  void _applyHandoffOutcome(
    RecordingHandoffOutcome outcome, {
    required String sessionId,
    required int capturedMs,
    required bool sealed,
    _PendingHandoff? retrying,
  }) {
    if (outcome.complete) {
      final _PendingHandoff? prior = retrying ?? _pendingHandoff;
      if (retrying != null || prior == null || prior.sessionId == sessionId) {
        if (prior != null && _notice == prior.notice) _notice = null;
        _pendingHandoff = null;
      }
      if (_notice == _handoffBusyNotice) _notice = null;
      _holdReadingContext = false;
      return;
    }
    // 未完成：音频已确定（STOP 封存 / PAUSE 已写入），绝不改写成封存失败。
    final String notice = outcome.describe(saved: sealed ? '录音已保存' : '录音已暂停');
    _notice = notice;
    _holdReadingContext = true;
    if (!outcome.tailUnconfirmed) {
      // 持久写/读或语义任务失败：可见错误、结果未完成，但不阻断媒体录制。
      _pendingHandoff = null;
      return;
    }
    // 只有尾部未交付会阻塞下一次会话切换并保留重复点选重试。
    _pendingHandoff = retrying != null
        ? retrying.withNotice(notice)
        : _PendingHandoff(sessionId, capturedMs, sealed, notice);
  }

  @override
  Future<void> createIdleSession() async {
    if (!await _canChangeSession()) return;
    _syncSession(null);
  }

  @override
  Future<void> selectSession(String sessionId) async {
    if (sessionId.isEmpty) return;
    if (!await _canChangeSession()) return;
    if (_recordingActiveForOther(sessionId)) {
      _showNotice('请先结束并保存当前录音，再切换历史会话。');
      return;
    }
    _syncSession(sessionId);
  }

  @override
  Future<void> openRecording(String recordingId) async {
    if (_disposed || recordingId.isEmpty) return;
    // 交付未确认时，重复点选会话原位重试；未确认前不打开/不切换到别的会话。
    if (!await _canChangeSession()) return;
    if (_disposed) return;
    final int epoch = ++_openEpoch;
    final Future<void> previous = _openTail;
    final Completer<void> gate = Completer<void>();
    _openTail = gate.future;
    await previous;
    bool stale() => _disposed || epoch != _openEpoch;
    try {
      if (stale()) return;
      final RecordingUiState current = _recording.state;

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
        if (stale()) return;
      }
      // 保存失败的活动会话必须先重试保存，不能用“打开别的”绕过旧证据。
      if (current.sessionId != null && current.state == SessionState.failed) {
        _showNotice('当前录音保存失败，请先重试保存后再打开录音。');
        return;
      }
      // 点自己且仍在录制等状态：先保存封存，再以同一 ID 重开为暂停。
      if (current.isActive) {
        if (!await _saveActiveForOpen()) return;
        if (stale()) return;
      }

      final int asrStartSeq;
      try {
        // 无已有段时正常返回 0；查询真正失败必须中止，不能重用同会话旧 seq/finalId。
        asrStartSeq = await _titlesStore.nextEventSeq(recordingId);
      } catch (error) {
        _showNotice('无法读取已有转写尾部，未打开录音：$error');
        return;
      }
      if (stale()) return;
      _commandDepth++;
      bool opened;
      try {
        opened = await _recording.openExisting(recordingId, asrStartSeq: asrStartSeq);
      } finally {
        _commandDepth--;
      }
      if (!opened) {
        _showNotice('打开录音失败：${_recording.state.failure?.message ?? '请重试'}');
        return;
      }
      if (stale()) return;
      _lastRecordingSessionId = recordingId;
      _holdReadingContext = false;
      _syncSession(recordingId);
      // 等持久投影把已存原始/衍生转写读回，再放开全局通知。
      await _transcript.settled;
      await refreshSessions();
      _notify();
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  }

  /// 打开别的会话前保存当前活动录音：停止（封存）、统一交接，再释放旧阅读上下文。
  Future<bool> _saveActiveForOpen() async {
    if (!_recording.canStop) {
      _showNotice('当前录音仍在处理中，请稍后再打开其他录音。');
      return false;
    }
    final String? sessionId = _recording.state.sessionId;
    await _runRecordingCommand(command: _recording.stop, sealed: true);
    if (_recording.state.failure != null) {
      _showNotice('保存当前录音失败：${_recording.state.failure!.message}');
      await refreshSessions();
      return false;
    }
    if (sessionId != null && _pendingHandoff?.sessionId == sessionId) {
      // 音频已封存，但 ASR 尾部未确认：保留旧会话，原位重试后才能打开。
      await refreshSessions();
      return false;
    }
    _syncSessionFromRecording();
    await refreshSessions();
    return true;
  }

  /// 任何改变会话的操作先处理未确认交接；失败则保留现场并提示原位重试。
  Future<bool> _canChangeSession() async {
    final Future<bool>? running = _handoffRetry;
    if (running != null) return _allowed(await running);
    if (_handoffActive) {
      _showNotice(_handoffBusyNotice);
      return false;
    }
    return _allowed(await _retryPendingHandoff());
  }

  bool _allowed(bool allowed) {
    if (allowed) _holdReadingContext = false;
    return allowed;
  }

  Future<bool> _retryPendingHandoff() {
    final _PendingHandoff? pending = _pendingHandoff;
    if (pending == null) return Future<bool>.value(true);
    final Future<bool>? running = _handoffRetry;
    if (running != null) return running;
    final Future<bool> future = _runPendingHandoff(pending);
    _handoffRetry = future;
    return future.whenComplete(() {
      if (identical(_handoffRetry, future)) _handoffRetry = null;
    });
  }

  Future<bool> _runPendingHandoff(_PendingHandoff pending) async {
    final RecordingHandoffOutcome outcome =
        await _runHandoff(pending.sessionId, pending.capturedMs);
    if (_disposed) return false;
    if (identical(_pendingHandoff, pending)) {
      _applyHandoffOutcome(
        outcome,
        sessionId: pending.sessionId,
        capturedMs: pending.capturedMs,
        sealed: pending.sealed,
        retrying: pending,
      );
      _notify();
    }
    // 只要尾部已交付，就允许继续开始/切换；持久失败仍以可见提示保留。
    return !outcome.tailUnconfirmed;
  }

  bool _recordingActiveForOther(String sessionId) {
    final RecordingUiState state = _recording.state;
    return state.isActive && state.sessionId != null && state.sessionId != sessionId;
  }

  @override
  Future<void> deleteSession(String sessionId) async {
    final RecordingUiState state = _recording.state;
    // 只保护正在录音/暂停/封存的活动会话本身；录音期间删除其他历史会话是允许的。
    if (state.isActive && state.sessionId == sessionId) {
      _showNotice('录音进行中，不能删除当前会话。');
      return;
    }
    try {
      await operations.deleteSession(sessionId);
      if (_pendingHandoff?.sessionId == sessionId) {
        // 用户显式删除后不再保留该会话的重试；音频与转写均已清除。
        if (_notice == _pendingHandoff?.notice) _notice = null;
        _pendingHandoff = null;
        _holdReadingContext = false;
      }
      if (selectedSessionId == sessionId) _syncSession(null);
      await refreshSessions();
    } on export_ops.SessionOperationsException catch (error) {
      // 原生错误已区分“录音/播放/导出/另一删除占用”，不再一律说成当前会话。
      _showNotice(error.code == PlatformErrorCodes.sessionActive
          ? '暂时无法删除：${error.message}'
          : '删除失败：${error.message}');
    } catch (error) {
      _showNotice('删除失败：$error');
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
    _reader.unlock(segmentId);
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
    for (final SegmentView view in _transcript.transcript.segments) {
      if (view.segment.id == segmentId) return view;
    }
    return null;
  }

  @override
  Future<void> rerecognizeSegment(String segmentId) =>
      _notifyAfter(() => _transcript.rerecognizeSegment(segmentId));

  @override
  Future<void> editL1(String segmentId, String text) async {
    if (text.trim().isEmpty) {
      _showNotice('空白修订不会写入。');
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
    final PlaybackController? playback = _playback;
    if (sessionId == null || playback == null) return;
    final SegmentView? view = _effectiveSegment(segmentId);
    if (view == null) return;
    final SessionState state = _recording.state.state;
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
  }

  @override
  Future<void> requestPlaybackWhileRecording(String segmentId) async {
    _showNotice('请先手动暂停当前录音，再回听音频。');
  }

  @override
  Future<void> copySegment(String segmentId) async {
    final SegmentView? view = _effectiveSegment(segmentId);
    if (view == null) return;
    await Clipboard.setData(ClipboardData(text: view.visibleText));
    _showNotice('已复制当前文字');
  }

  @override
  Future<void> setFreeReading(bool free) => _notifyAfter(() => _transcript.setFreeReading(free));

  // ---- 设置与导出 ----

  @override
  Future<void> setBatchThresholds(BatchThresholds thresholds) {
    // 非法值由 LlmSettings 拒绝且不写；这里不吞异常，页面负责提示。
    return _notifyAfter(() => _llmSettings.setBatchThresholds(thresholds));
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
  Future<void> checkByok() => _notifyAfter(_llmSettings.fetchModels);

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

  Future<void> _runExport(
    String sessionId,
    ExportFormat format, {
    required bool allowReencode,
  }) async {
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
        _exportFailure = AppFailure(code: error.code, message: error.message);
      }
    } catch (error) {
      _exportFailure = AppFailure(code: 'EXPORT_FAILED', message: '导出失败：$error');
    }
    _notify();
  }

  static export_ops.ExportFormat _exportFormat(ExportFormat format) => switch (format) {
        ExportFormat.markdown => export_ops.ExportFormat.markdown,
        ExportFormat.json => export_ops.ExportFormat.json,
        ExportFormat.audio => export_ops.ExportFormat.audio,
      };

  @override
  Future<void> importModel() => _notifyAfter(_recording.importModel);

  @override
  Future<void> retryPlaceholder() => _notifyAfter(_recording.retryModel);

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
    _transcript.removeListener(_onSourceChanged);
    _llmSettings.state.removeListener(_onSourceChanged);
    _llmSettings.revision.removeListener(_onSourceChanged);
    if (ownsProcessing) await processing.dispose();
    if (ownsTranscript) _transcript.dispose();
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

  /// 更新录音页视图快照；内容完全相同时不触发胶囊重建。
  void _publishRecording() {
    if (_disposed) return;
    final RecordingUiState next = recording;
    if (_sameRecordingView(_recordingLive.value, next)) return;
    _recordingLive.value = next;
  }

  /// 高频字段（elapsedMs/amplitudes）允许变化；其余字段任何变化都必须全局通知。
  static bool _sameRecordingView(RecordingUiState a, RecordingUiState b) =>
      a.state == b.state &&
      a.sessionId == b.sessionId &&
      a.elapsedMs == b.elapsedMs &&
      a.storageWarning == b.storageWarning &&
      a.isDispatching == b.isDispatching &&
      a.failure?.code == b.failure?.code &&
      a.failure?.message == b.failure?.message &&
      identical(a.amplitudes, b.amplitudes);

  void _onSourceChanged() {
    if (_disposed) return;
    _notify();
  }

  void _onTitles(List<TitleRow> rows) {
    if (_disposed) return;
    _catalogSummary.applyTitles(rows);
    // 标题流恢复后清掉仅属标题读取的错误，目录/摘要错误保留。
    if (_sessionsFailure?.code == 'TITLES_READ') _sessionsFailure = null;
    _publishRecording();
    _notify();
  }

  void _syncSessionFromRecording() {
    // 交付未确认、正在交接或需保留旧阅读证据时，绝不因快照监听清空上下文。
    if (_pendingHandoff != null || _handoffActive || _holdReadingContext) return;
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

  void _showNotice(String message) {
    _notice = message;
    _notify();
  }

  DiagnosticsUiState _mapDiagnostics(DiagnosticSnapshot snapshot) {
    final List<String> entries = <String>[
      '版本：${snapshot.appVersion}',
      '设备：${snapshot.deviceLabel}',
      '生成：${formatSessionDate(snapshot.generatedAtUtcMs)}',
      if (snapshot.modelStatus != null) '模型：${snapshot.modelStatus}',
      if (snapshot.encoding != null) '编码：${snapshot.encoding}',
      if (snapshot.storageFreeBytes != null) '可用存储：${snapshot.storageFreeBytes} 字节',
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

/// 已确认命令但交付未完成的会话；保留水位与进入方式，便于原位重试。
final class _PendingHandoff {
  const _PendingHandoff(this.sessionId, this.capturedMs, this.sealed, this.notice);

  final String sessionId;
  final int capturedMs;

  /// STOP 已封存音频；PAUSE 只保证已写入块。
  final bool sealed;
  final String notice;

  _PendingHandoff withNotice(String next) => _PendingHandoff(sessionId, capturedMs, sealed, next);
}
