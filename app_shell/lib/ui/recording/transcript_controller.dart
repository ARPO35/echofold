import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../data/transcript_store.dart';
import '../../native/platform_contracts.dart';

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../../native/asr_event.dart';
import '../../native/asr_event_bridge.dart';

/// 将真实原生识别事件映射为当前会话的阅读状态。
final class TranscriptController extends LocalTranscriptActions {
  TranscriptController({required AsrEventBridge bridge, this.store,
    Future<Map<String, Object?>> Function(Map<String, Object?>)? recognize})
      : _recognize = recognize ?? _nativeRecognize, _bridge = bridge {
    _subscription = bridge.events.listen(_receive, onError: _receiveError);
  }

  final AsrEventBridge _bridge;
  final TranscriptStore? store;
  final Future<Map<String, Object?>> Function(Map<String, Object?>) _recognize;
  Future<void> _writes = Future<void>.value();
  Future<void> get settled => _writes;
  final Map<String, AsrSpeaker> _spans = {};
  final Map<String, String> _names = {};
  final Map<String, String?> _assignments = {};
  final Map<String, String> _recognized = {};
  final Set<String> _running = {};
  final Map<String, AppFailure> _recognitionFailures = {};
  int _selection = 0;

  static Future<Map<String, Object?>> _nativeRecognize(Map<String, Object?> request) async {
    final result = await const MethodChannel(platformMethodsChannel).invokeMapMethod<String, Object?>(
      PlatformMethods.modelRerecognize, request);
    if (result == null) throw StateError('重新识别没有返回结果');
    return result;
  }

  void _enqueue(Future<void> Function() action) {
    _writes = _writes.then((_) => action()).catchError((Object error, StackTrace stack) {
      if (!_disposed) {
        _failure = AppFailure(code: 'TRANSCRIPT_STORAGE', message: '转写保存或恢复失败：$error');
        _publish();
      }
    });
  }

  @override
  Map<String, String> get speakers => Map.unmodifiable({
    for (final span in _spans.values)
      if (span.speakerId != null) span.speakerId!: _names[span.speakerId] ?? span.speakerId!,
    ..._names,
  });
  late final StreamSubscription<AsrEvent> _subscription;
  TranscriptUiState _state = const TranscriptUiState.empty();
  String? _sessionId;
  int _generation = -1;
  int _lastSeq = -1;
  int _asrLagMs = 0;
  AppFailure? _failure;
  final Set<String> _committedIds = <String>{};
  ReadingMode _mode = ReadingMode.followBottom;
  final List<SegmentView> _segments = <SegmentView>[];
  String? _partial;
  int? _partialStartMs;
  int? _partialEndMs;
  bool _disposed = false;

  @override
  TranscriptUiState get transcript => _state;

  void setSession(String? sessionId) {
    final String next = sessionId ?? '';
    if (next == _sessionId) return;
    _sessionId = next;
    final selection = ++_selection;
    _spans.clear();
    _names.clear();
    _assignments.clear();
    _recognized.clear();
    _running.clear();
    _recognitionFailures.clear();
    _bridge.setSession(sessionId);
    _generation = -1;
    _lastSeq = -1;
    _asrLagMs = 0;
    _failure = null;
    _committedIds.clear();
    _segments.clear();
    _partial = null;
    _partialStartMs = null;
    _partialEndMs = null;
    _mode = ReadingMode.followBottom;
    _publish();
    if (next.isNotEmpty && store != null) {
      _enqueue(() async {
        await store!.ensureSession(next);
        final events = await store!.events(next);
        final edits = await store!.edits(next);
        final saved = await store!.savedSegments(next);
        if (_disposed || selection != _selection) return;
        // 先恢复人工优先状态，再合并已到达的实时事件；恢复不清空当前文字。
        final restoredNames = <String, String>{};
        final restoredAssignments = <String, String?>{};
        for (final row in edits) {
          final target = row.read<String>('target_id');
          final value = row.read<String>('value');
          if (row.read<String>('kind') == 'NAME') restoredNames[target] = value;
          if (row.read<String>('kind') == 'ASSIGN') restoredAssignments[target] = value.isEmpty ? null : value;
        }
        _names.addAll(restoredNames..addAll(_names));
        restoredAssignments.addAll(_assignments);
        _assignments.addAll(restoredAssignments);
        for (final event in events) { _apply(event, restoring: true); }
        for (final row in saved) {
          final id = row.read<String>('id');
          if (_committedIds.add(id)) {
            final gap = row.read<String>('kind') == 'GAP';
            final l0 = row.readNullable<String>('l0_text') ?? (gap ? '...' : '');
            _segments.add(SegmentView(segment: TranscriptSegment(id: id, sessionId: next,
              kind: gap ? SegmentKind.gap : SegmentKind.text, ordinal: row.read<int>('ordinal'),
              capturedStartMs: row.read<int>('captured_start_ms'), capturedEndMs: row.read<int>('captured_end_ms'),
              chunkIds: List<String>.from(jsonDecode(row.read<String>('chunk_ids')) as List),
              sourceFinalIds: List<String>.from(jsonDecode(row.read<String>('source_final_ids')) as List),
              gapReason: gap ? GapReason.asrOverload : null), l0Text: l0, visibleText: l0,
              visibleLayer: SemanticLayer.l0, isFolded: false, manualExpanded: false));
          }
          final visible = row.readNullable<String>('visible_text');
          if (visible != null) _recognized.putIfAbsent(id, () => visible);
        }
        _publish();
      });
    }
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
    if (store != null && (event is AsrFinal || event is AsrGap || event is AsrSpeaker)) {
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
    if (!restoring && event.seq <= _lastSeq && event is! AsrFinal && event is! AsrGap && event is! AsrSpeaker) return;
    if (event.seq > _lastSeq) _lastSeq = event.seq;
    switch (event) {
      case AsrSpeaker():
        final key = '${event.capturedStartMs}:${event.capturedEndMs}';
        final previous = _spans[key];
        if (previous == null || event.revision > previous.revision) _spans[key] = event;
        break;
      case AsrPartial():
        _partial = event.text.isEmpty ? null : event.text;
        _partialStartMs = event.startMs;
        _partialEndMs = event.endMs;
        break;
      case AsrFinal():
        if (!_committedIds.add(event.finalId)) break;
        final TranscriptSegment segment = TranscriptSegment(
          id: event.finalId,
          sessionId: event.sessionId,
          kind: SegmentKind.text,
          ordinal: _segments.length,
          capturedStartMs: event.capturedStartMs,
          capturedEndMs: event.capturedEndMs,
          chunkIds: event.chunkIds,
          sourceFinalIds: <String>[event.finalId],
        );
        _segments.add(SegmentView(
          segment: segment,
          l0Text: event.text,
          visibleText: event.text,
          visibleLayer: SemanticLayer.l0,
          isFolded: false,
          manualExpanded: false,
        ));
        _partial = null;
        _partialStartMs = null;
        _partialEndMs = null;
        break;
      case AsrGap():
        if (!_committedIds.add(event.segmentId)) break;
        _segments.add(SegmentView(
          segment: TranscriptSegment(
            id: event.segmentId,
            sessionId: event.sessionId,
            kind: SegmentKind.gap,
            ordinal: _segments.length,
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
            : AppFailure(code: event.errorCode ?? 'ASR_ERROR',
                message: event.errorMessage ?? '转写暂不可用，录音状态请查看录音提示。');
        break;
    }
    _publish();
  }

  void _receiveError(Object error, StackTrace stackTrace) {
    if (_disposed) return;
    _failure = const AppFailure(code: 'ASR_CHANNEL_ERROR', message: '转写连接中断，录音状态请查看录音提示。');
    _publish();
  }

  void _publish() {
    _segments.sort((a, b) => a.segment.capturedStartMs.compareTo(b.segment.capturedStartMs));
    _state = TranscriptUiState(
      sessionId: _sessionId ?? '',
      segments: List<SegmentView>.unmodifiable(_segments.map(_decorate)),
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
      if (id == '__OVERLAP__') { labels.add('重叠'); }
      else if (id != null) { ids.add(id); } else { labels.add('待确认'); }
    } else {
      final spans = _spans.values.where((s) => s.capturedStartMs < segment.capturedEndMs && s.capturedEndMs > segment.capturedStartMs).toList();
      // 将所有边界切成小区间，逐区间取最高修订；不把音频归属伪装成逐词归属。
      final boundaries = <int>{segment.capturedStartMs, segment.capturedEndMs};
      for (final span in spans) {
        boundaries.add(span.capturedStartMs.clamp(segment.capturedStartMs, segment.capturedEndMs));
        boundaries.add(span.capturedEndMs.clamp(segment.capturedStartMs, segment.capturedEndMs));
      }
      final points = boundaries.toList()..sort();
      for (var i = 0; i + 1 < points.length; i++) {
        AsrSpeaker? latest;
        for (final span in spans) {
          if (span.capturedStartMs <= points[i] && span.capturedEndMs >= points[i + 1] &&
              (latest == null || span.revision > latest.revision)) { latest = span; }
        }
        if (latest?.speakerId case final String id) { ids.add(id); }
        else { labels.add(latest?.status == 'OVERLAP' ? '重叠' : '待确认'); }
      }
    }
    labels.addAll(ids.map((id) => _names[id] ?? id));
    if (labels.isEmpty) labels.add('待确认');
    return SegmentView(segment: segment, l0Text: view.l0Text,
      visibleText: _recognized[segment.id] ?? view.visibleText, visibleLayer: view.visibleLayer,
      isFolded: view.isFolded, manualExpanded: view.manualExpanded,
      speakerLabels: labels.toList(), speakerIds: ids.toList(), speakerManual: manual,
      rerecognizing: _running.contains(segment.id), rerecognitionFailure: _recognitionFailures[segment.id]);
  }

  @override
  Future<void> renameSpeaker(String speakerId, String name) async {
    final value = name.trim();
    if (value.isEmpty || !speakers.containsKey(speakerId)) throw ArgumentError('姓名不能为空且身份必须属于本会话');
    final session = _sessionId!;
    _names[speakerId] = value;
    _publish();
    final spans = _spans.values.where((span) => span.speakerId == speakerId).toList();
    final start = spans.isEmpty ? null : spans.map((span) => span.capturedStartMs).reduce((a, b) => a < b ? a : b);
    final end = spans.isEmpty ? null : spans.map((span) => span.capturedEndMs).reduce((a, b) => a > b ? a : b);
    if (store != null) _enqueue(() => store!.editSpeaker(session, speakerId, 'NAME', value, start: start, end: end));
    await settled;
  }

  @override
  Future<void> assignSpeaker(String segmentId, String? speakerId) async {
    if (speakerId != null && speakerId != '__OVERLAP__' && !speakers.containsKey(speakerId)) throw ArgumentError('身份不属于本会话');
    final segment = _segments.firstWhere((s) => s.segment.id == segmentId).segment;
    _assignments[segmentId] = speakerId;
    _publish();
    if (store != null) {
      _enqueue(() => store!.editSpeaker(segment.sessionId, segmentId, 'ASSIGN', speakerId ?? '',
        start: segment.capturedStartMs, end: segment.capturedEndMs));
    }
    await settled;
  }

  @override
  Future<void> rerecognizeSegment(String segmentId) async {
    if (!_running.add(segmentId)) return;
    final selection = _selection;
    final segment = _segments.firstWhere((s) => s.segment.id == segmentId).segment;
    _recognitionFailures.remove(segmentId);
    _publish();
    try {
      await settled;
      final result = await _recognize({'sessionId': segment.sessionId, 'segmentId': segment.id,
        'capturedStartMs': segment.capturedStartMs, 'capturedEndMs': segment.capturedEndMs,
        'chunkIds': segment.chunkIds, 'sourceFinalIds': segment.sourceFinalIds});
      final text = result['text'] as String;
      if (text.trim().isEmpty || result['capturedStartMs'] != segment.capturedStartMs ||
          result['capturedEndMs'] != segment.capturedEndMs) {
        throw StateError('重新识别返回无效区间或空文字');
      }
      final model = result['modelId'] as String;
      final version = result['modelVersion'] as String;
      if (model.isEmpty || version.isEmpty) throw StateError('重新识别缺失模型来源');
      if (store == null) throw StateError('持久化未连接，不能提交重识别版本');
      await store!.saveRecognition(segmentId: segmentId, text: text, modelId: model,
        modelVersion: version, start: segment.capturedStartMs, end: segment.capturedEndMs,
        createdAt: result['createdAtUtcMs'] as int);
      if (!_disposed && selection == _selection) _recognized[segmentId] = text;
    } catch (error) {
      if (!_disposed && selection == _selection) {
        _recognitionFailures[segmentId] = AppFailure(code: 'RERECOGNITION_FAILED', message: '重新识别失败：$error');
      }
    } finally {
      if (!_disposed && selection == _selection) { _running.remove(segmentId); _publish(); }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription.cancel());
    unawaited(_bridge.dispose());
    super.dispose();
  }
}
