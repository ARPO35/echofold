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
/// 有持久化时，段列表的唯一权威是 `watchSemanticSegments` 投影：FINAL/GAP 先写库，
/// 再由投影带出 L0/L1/L2/L3 与折叠态，不在内存里再追加一份。没有持久化的单元测试
/// 才退回内存证据，Partial 与 Health 始终走实时路径。
final class TranscriptController extends LocalTranscriptActions {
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
  Future<void> get settled => _writes;
  final Map<String, AsrSpeaker> _spans = {};
  final Map<String, String> _names = {};
  final Map<String, String?> _assignments = {};
  final Map<String, String> _recognized = {};
  /// 原始 FINAL 证据文字；重识别只改默认版本，不回写这里。
  final Map<String, String> _evidence = {};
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

  /// 串行写入；完成后按同一会话刷新一次持久投影，保证 `settled` 收起时
  /// 新增证据已经可读，而不是只等事务提交通知。
  void _enqueue(Future<void> Function() action) {
    _writes = _writes
        .then((_) => action())
        .then((_) => _refreshPersisted())
        .catchError((Object error, StackTrace stack) {
      if (!_disposed) {
        _failure = AppFailure(
            code: 'TRANSCRIPT_STORAGE', message: '转写保存或恢复失败：$error');
        _publish();
      }
    });
  }

  @override
  Map<String, String> get speakers => Map.unmodifiable({
        for (final span in _spans.values)
          if (span.speakerId != null)
            span.speakerId!: _names[span.speakerId] ?? span.speakerId!,
        ..._names,
      });

  late final StreamSubscription<AsrEvent> _subscription;
  StreamSubscription<List<SegmentView>>? _persistedSubscription;
  TranscriptUiState _state = const TranscriptUiState.empty();
  String? _sessionId;
  int _generation = -1;
  int _lastSeq = -1;
  int _asrLagMs = 0;
  AppFailure? _failure;
  final Set<String> _committedIds = <String>{};
  ReadingMode _mode = ReadingMode.followBottom;

  /// 无持久化时的内存证据；仅测试使用。
  final List<SegmentView> _localSegments = <SegmentView>[];

  /// 持久投影的当前快照，按 ordinal 排序。
  List<SegmentView> _persistedSegments = const <SegmentView>[];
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
    final selection = ++_selection;
    unawaited(_persistedSubscription?.cancel());
    _persistedSubscription = null;
    _spans.clear();
    _names.clear();
    _assignments.clear();
    _recognized.clear();
    _evidence.clear();
    _running.clear();
    _recognitionFailures.clear();
    _bridge.setSession(sessionId);
    _generation = -1;
    _lastSeq = -1;
    _asrLagMs = 0;
    _failure = null;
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
    // 先订阅触发流再读首帧，订阅期间提交的证据不会丢。
    _persistedSubscription = store!
        .watchSemanticSegments(next)
        .listen((List<SegmentView> views) {
      if (_disposed || selection != _selection || next != _sessionId) return;
      _persistedSegments = views;
      _publish();
    }, onError: (Object error) {
      if (_disposed || selection != _selection) return;
      _failure = AppFailure(
          code: 'TRANSCRIPT_PROJECTION', message: '转写投影读取失败：$error');
      _publish();
    });
    _enqueue(() async {
      await store!.ensureSession(next);
      final events = await store!.events(next);
      final edits = await store!.edits(next);
      if (_disposed || selection != _selection) return;
      // 先恢复人工优先状态，再合并已到达的实时事件；恢复不清空当前文字。
      final restoredNames = <String, String>{};
      final restoredAssignments = <String, String?>{};
      for (final row in edits) {
        final target = row.read<String>('target_id');
        final value = row.read<String>('value');
        if (row.read<String>('kind') == 'NAME') restoredNames[target] = value;
        if (row.read<String>('kind') == 'ASSIGN') {
          restoredAssignments[target] = value.isEmpty ? null : value;
        }
      }
      final saved = await store!.savedSegments(next);
      for (final row in saved) {
        if (row.read<String>('kind') == 'GAP') continue;
        final String? l0 = row.readNullable<String>('l0_text');
        if (l0 != null) _evidence[row.read<String>('id')] = l0;
      }
      _names.addAll(restoredNames..addAll(_names));
      restoredAssignments.addAll(_assignments);
      _assignments.addAll(restoredAssignments);
      for (final event in events) {
        _apply(event, restoring: true);
      }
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
    if (store != null &&
        (event is AsrFinal || event is AsrGap || event is AsrSpeaker)) {
      _enqueue(() => store!.append(event));
    }
    _apply(event);
  }

  void _apply(AsrEvent event, {bool restoring = false}) {
    if (!restoring && event.generation < _generation) return;
    if (event.generation > _generation) {
      _generation = event.generation;
      _lastSeq = -1;
      _partial = null;
      _partialStartMs = null;
      _partialEndMs = null;
    }
    // 原生事件可乱序送达；FINAL/GAP 是不可变证据，不能被后续 Health 的序号门控丢弃。
    if (!restoring &&
        event.seq <= _lastSeq &&
        event is! AsrFinal &&
        event is! AsrGap &&
        event is! AsrSpeaker) {
      return;
    }
    if (event.seq > _lastSeq) _lastSeq = event.seq;
    switch (event) {
      case AsrSpeaker():
        final key = '${event.capturedStartMs}:${event.capturedEndMs}';
        final previous = _spans[key];
        if (previous == null || event.revision > previous.revision) {
          _spans[key] = event;
        }
        break;
      case AsrPartial():
        _partial = event.text.isEmpty ? null : event.text;
        _partialStartMs = event.startMs;
        _partialEndMs = event.endMs;
        break;
      case AsrFinal():
        _evidence[event.finalId] = event.text;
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
        _failure = event.errorCode == null && event.errorMessage == null
            ? null
            : AppFailure(
                code: event.errorCode ?? 'ASR_ERROR',
                message: event.errorMessage ?? '转写暂不可用，录音状态请查看录音提示。');
        _setOverloaded(event.oldestUnprocessedAgeMs >= 15000 ||
            event.errorCode == 'ASR_OVERLOAD');
        break;
    }
    if (!restoring) _publish();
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

  /// 从持久投影刷新一次；外部提交（编辑/重识别/分层产物）也可直接复用。
  Future<void> _refreshPersisted() async {
    if (!_persistent || _disposed) return;
    final String? session = _sessionId;
    if (session == null || session.isEmpty) return;
    final int selection = _selection;
    final List<SegmentView> views =
        await SemanticProjection(store!.database).segmentViewsFor(session);
    if (_disposed || selection != _selection || session != _sessionId) return;
    _persistedSegments = views;
    _publish();
  }

  void _receiveError(Object error, StackTrace stackTrace) {
    if (_disposed) return;
    _failure = const AppFailure(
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
      failure: _failure,
    );
    if (!_disposed) notifyListeners();
  }

  SegmentView _decorate(SegmentView view) {
    final segment = view.segment;
    final ids = <String>{};
    final labels = <String>{};
    final manual = _assignments.containsKey(segment.id);
    if (manual) {
      final id = _assignments[segment.id];
      if (id == '__OVERLAP__') {
        labels.add('重叠');
      } else if (id != null) {
        ids.add(id);
      } else {
        labels.add('待确认');
      }
    } else {
      final spans = _spans.values
          .where((s) =>
              s.capturedStartMs < segment.capturedEndMs &&
              s.capturedEndMs > segment.capturedStartMs)
          .toList();
      // 将所有边界切成小区间，逐区间取最高修订；不把音频归属伪装成逐词归属。
      final boundaries = <int>{segment.capturedStartMs, segment.capturedEndMs};
      for (final span in spans) {
        boundaries.add(
            span.capturedStartMs.clamp(segment.capturedStartMs, segment.capturedEndMs));
        boundaries.add(
            span.capturedEndMs.clamp(segment.capturedStartMs, segment.capturedEndMs));
      }
      final points = boundaries.toList()..sort();
      for (var i = 0; i + 1 < points.length; i++) {
        AsrSpeaker? latest;
        for (final span in spans) {
          if (span.capturedStartMs <= points[i] &&
              span.capturedEndMs >= points[i + 1] &&
              (latest == null || span.revision > latest.revision)) {
            latest = span;
          }
        }
        if (latest?.speakerId case final String id) {
          ids.add(id);
        } else {
          labels.add(latest?.status == 'OVERLAP' ? '重叠' : '待确认');
        }
      }
    }
    labels.addAll(ids.map((id) => _names[id] ?? id));
    if (labels.isEmpty) labels.add('待确认');
    return SegmentView(
      segment: segment,
      l0Text: segment.isGap
          ? view.l0Text
          : (_evidence[segment.id] ?? view.l0Text),
      l1Text: view.l1Text,
      l2Text: view.l2Text,
      l3Text: view.l3Text,
      visibleText: _recognized[segment.id] ?? view.visibleText,
      visibleLayer: view.visibleLayer,
      isFolded: view.isFolded,
      manualExpanded: false,
      pendingProcessing: view.pendingProcessing,
      processingFailed: view.processingFailed,
      speakerLabels: labels.toList(),
      speakerIds: ids.toList(),
      speakerManual: manual,
      rerecognizing: _running.contains(segment.id),
      rerecognitionFailure: _recognitionFailures[segment.id],
    );
  }

  @override
  Future<void> renameSpeaker(String speakerId, String name) async {
    final value = name.trim();
    if (value.isEmpty || !speakers.containsKey(speakerId)) {
      throw ArgumentError('姓名不能为空且身份必须属于本会话');
    }
    final session = _sessionId!;
    _names[speakerId] = value;
    _publish();
    final spans =
        _spans.values.where((span) => span.speakerId == speakerId).toList();
    final start = spans.isEmpty
        ? null
        : spans.map((span) => span.capturedStartMs).reduce((a, b) => a < b ? a : b);
    final end = spans.isEmpty
        ? null
        : spans.map((span) => span.capturedEndMs).reduce((a, b) => a > b ? a : b);
    if (store != null) {
      _enqueue(() => store!.editSpeaker(session, speakerId, 'NAME', value,
          start: start, end: end));
    }
    await settled;
  }

  @override
  Future<void> assignSpeaker(String segmentId, String? speakerId) async {
    if (speakerId != null &&
        speakerId != '__OVERLAP__' &&
        !speakers.containsKey(speakerId)) {
      throw ArgumentError('身份不属于本会话');
    }
    final views = _persistent ? _persistedSegments : _localSegments;
    final segment =
        views.firstWhere((s) => s.segment.id == segmentId).segment;
    _assignments[segmentId] = speakerId;
    _publish();
    if (store != null) {
      _enqueue(() => store!.editSpeaker(
          segment.sessionId, segmentId, 'ASSIGN', speakerId ?? '',
          start: segment.capturedStartMs, end: segment.capturedEndMs));
    }
    await settled;
  }

  @override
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
      await store!.saveRecognition(
        segmentId: segmentId,
        text: text,
        modelId: model,
        modelVersion: version,
        start: segment.capturedStartMs,
        end: segment.capturedEndMs,
        createdAt: result['createdAtUtcMs'] as int,
      );
      if (!_disposed && selection == _selection) {
        _recognized[segmentId] = text;
        await _refreshPersisted();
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
    unawaited(_persistedSubscription?.cancel());
    unawaited(_subscription.cancel());
    unawaited(_bridge.dispose());
    super.dispose();
  }
}