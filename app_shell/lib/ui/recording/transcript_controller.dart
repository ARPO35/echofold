import 'dart:async';

import 'package:flutter/services.dart';

import '../../app/app_contract.dart';
import '../../data/semantic_projection.dart';
import '../../data/transcript_store.dart';
import '../../domain/models.dart';
import '../../native/asr_event.dart';
import '../../native/asr_event_bridge.dart';
import '../../native/platform_contracts.dart';

/// 将真实原生识别事件映射为当前会话的阅读状态。
///
/// 有持久化时，段列表的唯一权威是 `SemanticProjection` 投影：FINAL/GAP 先写库，
/// 再由投影带出 L0 原始证据、有效 L0/L1/L2/L3 与折叠态。控制器不再在内存里保留
/// `_evidence`/`_recognized` 影子，也不为阅读重放事件日志。没有持久化的单元测试
/// 才退回最小内存视图，Partial 与 Health 始终走实时路径。
final class TranscriptController extends TranscriptReaderController {
  TranscriptController({
    required AsrEventBridge bridge,
    this.store,
    this.onOverload,
    Future<Map<String, Object?>> Function(Map<String, Object?>)? recognize,
  })  : _recognize = recognize ?? _nativeRecognize,
        _bridge = bridge {
    _subscription = bridge.events.listen(_receive, onError: _receiveError);
  }

  final AsrEventBridge _bridge;
  final TranscriptStore? store;

  /// ASR 健康过载通知；只有跨过阈值时才会改变状态。
  final void Function(bool overloaded)? onOverload;
  final Future<Map<String, Object?>> Function(Map<String, Object?>) _recognize;
  Future<void> _writes = Future<void>.value();

  /// 持久故障（写失败或投影读回失败），不含瞬时 ASR 健康错误。Health 不得覆盖；
  /// 写失败在后续成功写入后清除，投影失败在后续成功读回后清除。
  AppFailure? _storageFailure;
  AppFailure? _projectionFailure;

  /// 交接用持久失败；`settled` 收束后读取，只代表证据可写可读，不阻断录音媒体。
  AppFailure? get persistenceFailure => _storageFailure ?? _projectionFailure;

  /// 写作屏障：等串行写入完成，并接上语义通知已启动的投影刷新尾；
  /// 不新起刷新、不向上抛错。失败通过 [persistenceFailure] 暴露。
  Future<void> get settled async {
    await _writes;
    await _waitForProjectionRefresh();
  }

  Future<void> _waitForProjectionRefresh() async {
    // 让写入提交后排队的语义通知先启动刷新，再等待那个既有刷新尾。
    await Future<void>.value();
    for (int attempt = 0; attempt < 2; attempt++) {
      final Future<void>? tail = _refreshTail;
      if (tail == null) {
        if (attempt == 0) {
          await Future<void>.value();
          continue;
        }
        return;
      }
      try {
        await tail;
      } catch (_) {
        // 投影读取错误已记录为持久失败，settled 保持不抛。
      }
      return;
    }
  }

  final Set<String> _running = {};
  final Map<String, AppFailure> _recognitionFailures = {};
  int _selection = 0;

  static Future<Map<String, Object?>> _nativeRecognize(
      Map<String, Object?> request) async {
    final result = await const MethodChannel(platformMethodsChannel)
        .invokeMapMethod<String, Object?>(
            PlatformMethods.modelRerecognize, request);
    if (result == null) throw StateError('重新识别没有返回结果');
    return result;
  }

  /// 串行写入；正常写入只靠语义通知启动投影刷新。会话初始装载在自己的动作里
  /// 显式请求一次读回；[afterSuccessfulWrite] 成功时清除旧写失败。
  void _enqueue(
    Future<void> Function() action, {
    bool afterSuccessfulWrite = false,
  }) {
    final int selection = _selection;
    final String? session = _sessionId;
    _writes = _writes.then((_) async {
      try {
        await action();
        if (afterSuccessfulWrite && _isCurrentSession(session, selection)) {
          _clearStorageFailure();
        }
      } catch (error) {
        if (_isCurrentSession(session, selection)) {
          _storageFailure = AppFailure(
              code: 'TRANSCRIPT_STORAGE', message: '转写保存或恢复失败：$error');
          _publish();
        }
      }
    });
  }

  bool _isCurrentSession(String? session, int selection) =>
      !_disposed && selection == _selection && session == _sessionId;

  void _clearStorageFailure() {
    if (_storageFailure == null) return;
    _storageFailure = null;
    _publish();
  }

  late final StreamSubscription<AsrEvent> _subscription;
  StreamSubscription<void>? _semanticSubscription;
  TranscriptUiState _state = const TranscriptUiState.empty();
  String? _sessionId;
  int _generation = -1;
  int _lastSeq = -1;
  int _asrLagMs = 0;
  AppFailure? _asrFailure;
  final Set<String> _committedIds = <String>{};
  ReadingMode _mode = ReadingMode.followBottom;

  /// 无持久化时的最小内存视图；仅测试使用，不复制生产投影规则。
  final List<SegmentView> _localSegments = <SegmentView>[];

  /// 持久投影的当前快照，按 ordinal 排序。
  List<SegmentView> _persistedSegments = const <SegmentView>[];

  /// 显式刷新与流通知合并：请求只置脏，读取串行执行；旧会话结果按选择号丢弃。
  bool _refreshPending = false;
  Future<void>? _refreshTail;
  String? _partial;
  int? _partialStartMs;
  int? _partialEndMs;
  bool _disposed = false;
  bool? _overloaded;

  bool get _persistent => store != null;

  @override
  TranscriptUiState get transcript => _state;

  void setSession(String? sessionId) {
    final String next = sessionId ?? '';
    if (next == _sessionId) return;
    _sessionId = next;
    ++_selection;
    unawaited(_semanticSubscription?.cancel());
    _semanticSubscription = null;
    _running.clear();
    _recognitionFailures.clear();
    _bridge.setSession(sessionId);
    _generation = -1;
    _lastSeq = -1;
    _asrLagMs = 0;
    _asrFailure = null;
    _storageFailure = null;
    _projectionFailure = null;
    _committedIds.clear();
    _localSegments.clear();
    _persistedSegments = const <SegmentView>[];
    _partial = null;
    _partialStartMs = null;
    _partialEndMs = null;
    _mode = ReadingMode.followBottom;
    _setOverloaded(false);
    _publish();
    if (next.isEmpty) return;
    if (!_persistent) return;
    // 语义失效通知与显式刷新走同一条合并路径，段列表不在这里自行拼接。
    _semanticSubscription = store!.semanticChanges.listen((_) {
      if (_disposed) return;
      unawaited(_refreshPersisted());
    });
    // 会话初始装载由一次显式请求读回；后续写入只靠语义通知启动刷新。
    final int selection = _selection;
    _enqueue(() async {
      await store!.ensureSession(next);
      if (_disposed || selection != _selection || next != _sessionId) return;
      await _refreshPersisted();
    });
  }

  @override
  Future<void> setFreeReading(bool free) async {
    final ReadingMode next = free ? ReadingMode.freeReading : ReadingMode.followBottom;
    if (_mode == next) return;
    _mode = next;
    _publish();
  }

  void _receive(AsrEvent event) {
    if (_disposed || _sessionId == null || event.sessionId != _sessionId) return;
    if (event.generation < _generation) return;
    if (store != null && (event is AsrFinal || event is AsrGap)) {
      _enqueue(() => store!.append(event), afterSuccessfulWrite: true);
    }
    _apply(event);
  }

  void _apply(AsrEvent event) {
    if (event.generation < _generation) return;
    if (event.generation > _generation) {
      _generation = event.generation;
      _lastSeq = -1;
      _partial = null;
      _partialStartMs = null;
      _partialEndMs = null;
    }
    // 原生事件可乱序送达；FINAL/GAP 是不可变证据，不能被后续 Health 的序号门控丢弃。
    if (event.seq <= _lastSeq &&
        event is! AsrFinal &&
        event is! AsrGap) {
      return;
    }
    if (event.seq > _lastSeq) _lastSeq = event.seq;
    switch (event) {
      case AsrPartial():
        _partial = event.text.isEmpty ? null : event.text;
        _partialStartMs = event.startMs;
        _partialEndMs = event.endMs;
        break;
      case AsrFinal():
        if (!_committedIds.add(event.finalId)) break;
        if (!_persistent) _addLocalFinal(event);
        _partial = null;
        _partialStartMs = null;
        _partialEndMs = null;
        break;
      case AsrGap():
        if (!_committedIds.add(event.segmentId)) break;
        if (!_persistent) _addLocalGap(event);
        _partial = null;
        _partialStartMs = null;
        _partialEndMs = null;
        _asrLagMs = event.lagMs;
        break;
      case AsrFinalCandidate():
        break;
      case AsrHealth():
        _asrLagMs = event.oldestUnprocessedAgeMs;
        _asrFailure = event.errorCode == null && event.errorMessage == null
            ? null
            : AppFailure(
                code: event.errorCode ?? 'ASR_ERROR',
                message: event.errorMessage ?? '转写暂不可用，录音状态请查看录音提示。');
        _setOverloaded(event.oldestUnprocessedAgeMs >= 15000 ||
            event.errorCode == 'ASR_OVERLOAD');
        break;
    }
    _publish();
  }

  void _setOverloaded(bool value) {
    if (_overloaded == value) return;
    _overloaded = value;
    onOverload?.call(value);
  }

  void _addLocalFinal(AsrFinal event) {
    _localSegments.add(SegmentView(
      segment: TranscriptSegment(
        id: event.finalId,
        sessionId: event.sessionId,
        kind: SegmentKind.text,
        ordinal: _localSegments.length,
        capturedStartMs: event.capturedStartMs,
        capturedEndMs: event.capturedEndMs,
        chunkIds: event.chunkIds,
        sourceFinalIds: <String>[event.finalId],
      ),
      l0Text: event.text,
      visibleText: event.text,
      visibleLayer: SemanticLayer.l0,
      isFolded: false,
      manualExpanded: false,
    ));
  }

  void _addLocalGap(AsrGap event) {
    _localSegments.add(SegmentView(
      segment: TranscriptSegment(
        id: event.segmentId,
        sessionId: event.sessionId,
        kind: SegmentKind.gap,
        ordinal: _localSegments.length,
        capturedStartMs: event.capturedStartMs,
        capturedEndMs: event.capturedEndMs,
        chunkIds: event.chunkIds,
        gapReason: GapReason.asrOverload,
      ),
      l0Text: AsrGap.displayText,
      visibleText: AsrGap.displayText,
      visibleLayer: SemanticLayer.l0,
      isFolded: false,
      manualExpanded: false,
    ));
  }

  /// 请求刷新持久投影。并发请求只置脏标记，由同一条串行读取合并处理；
  /// 返回的 future 在本次（含合并进来的）读取完成后结束。
  Future<void> _refreshPersisted() {
    _refreshPending = true;
    return _refreshTail ??= _drainRefreshes();
  }

  Future<void> _drainRefreshes() async {
    try {
      while (_refreshPending && !_disposed) {
        _refreshPending = false;
        await _readProjectionOnce();
      }
    } finally {
      _refreshTail = null;
    }
  }

  Future<void> _readProjectionOnce() async {
    if (!_persistent || _disposed) return;
    final String? session = _sessionId;
    if (session == null || session.isEmpty) return;
    final int selection = _selection;
    try {
      final List<SegmentView> views =
          await SemanticProjection(store!.database).segmentViewsFor(session);
      if (_disposed || selection != _selection || session != _sessionId) return;
      _persistedSegments = views;
      _projectionFailure = null;
      _publish();
    } catch (error) {
      if (_disposed || selection != _selection || session != _sessionId) return;
      _projectionFailure = AppFailure(
          code: 'TRANSCRIPT_PROJECTION', message: '转写投影读取失败：$error');
      _publish();
    }
  }

  void _receiveError(Object error, StackTrace stackTrace) {
    if (_disposed) return;
    _asrFailure = const AppFailure(
        code: 'ASR_CHANNEL_ERROR', message: '转写连接中断，录音状态请查看录音提示。');
    _publish();
  }

  void _publish() {
    final List<SegmentView> base = _persistent
        ? List<SegmentView>.of(_persistedSegments)
        : (List<SegmentView>.of(_localSegments)
          ..sort((a, b) =>
              a.segment.capturedStartMs.compareTo(b.segment.capturedStartMs)));
    _state = TranscriptUiState(
      sessionId: _sessionId ?? '',
      segments: List<SegmentView>.unmodifiable(base.map(_decorate)),
      mode: _mode,
      livePartialText: _partial,
      livePartialStartMs: _partialStartMs,
      livePartialEndMs: _partialEndMs,
      asrLagMs: _asrLagMs,
      failure: _storageFailure ?? _projectionFailure ?? _asrFailure,
    );
    if (!_disposed) notifyListeners();
  }

  SegmentView _decorate(SegmentView view) {
    final String segmentId = view.segment.id;
    return SegmentView(
      segment: view.segment,
      l0Text: view.l0Text,
      l1Text: view.l1Text,
      l2Text: view.l2Text,
      l3Text: view.l3Text,
      effectiveL0Text: view.effectiveL0Text,
      visibleText: view.visibleText,
      visibleLayer: view.visibleLayer,
      isFolded: view.isFolded,
      manualExpanded: false,
      pendingProcessing: view.pendingProcessing,
      processingFailed: view.processingFailed,
      rerecognizing: _running.contains(segmentId),
      rerecognitionFailure: _recognitionFailures[segmentId],
    );
  }

  Future<void> rerecognizeSegment(String segmentId) async {
    if (!_running.add(segmentId)) return;
    final selection = _selection;
    final views = _persistent ? _persistedSegments : _localSegments;
    final segment = views.firstWhere((s) => s.segment.id == segmentId).segment;
    _recognitionFailures.remove(segmentId);
    _publish();
    try {
      await settled;
      final result = await _recognize(<String, Object?>{
        'sessionId': segment.sessionId,
        'segmentId': segment.id,
        'capturedStartMs': segment.capturedStartMs,
        'capturedEndMs': segment.capturedEndMs,
        'chunkIds': segment.chunkIds,
        'sourceFinalIds': segment.sourceFinalIds,
      });
      final text = result['text'] as String;
      if (text.trim().isEmpty ||
          result['capturedStartMs'] != segment.capturedStartMs ||
          result['capturedEndMs'] != segment.capturedEndMs) {
        throw StateError('重新识别返回无效区间或空文字');
      }
      final model = result['modelId'] as String;
      final version = result['modelVersion'] as String;
      if (model.isEmpty || version.isEmpty) {
        throw StateError('重新识别缺失模型来源');
      }
      if (store == null) {
        throw StateError('持久化未连接，不能提交重识别版本');
      }
      try {
        await store!.saveRecognition(
          segmentId: segmentId,
          text: text,
          modelId: model,
          modelVersion: version,
          start: segment.capturedStartMs,
          end: segment.capturedEndMs,
          createdAt: result['createdAtUtcMs'] as int,
        );
      } catch (error) {
        if (_isCurrentSession(segment.sessionId, selection)) {
          _storageFailure = AppFailure(
              code: 'TRANSCRIPT_STORAGE', message: '重新识别保存失败：$error');
          _publish();
        }
        rethrow;
      }
      if (_isCurrentSession(segment.sessionId, selection)) {
        _storageFailure = null;
        // saveRecognition 已发语义失效通知；等它启动的既有投影刷新即可。
        await _waitForProjectionRefresh();
      }
    } catch (error) {
      if (!_disposed && selection == _selection) {
        _recognitionFailures[segmentId] = AppFailure(
            code: 'RERECOGNITION_FAILED', message: '重新识别失败：$error');
      }
    } finally {
      if (!_disposed && selection == _selection) {
        _running.remove(segmentId);
        _publish();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_semanticSubscription?.cancel());
    unawaited(_subscription.cancel());
    unawaited(_bridge.dispose());
    super.dispose();
  }
}