/// 阅读区测试替身与段构造器。
///
/// 只实现界面实际消费的契约成员；未使用成员交给 [noSuchMethod]。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';

/// 区分“未传”与“显式清空”。
const Object _unset = Object();

/// 一个 TEXT 段。
SegmentView textSegment({
  required String id,
  required String text,
  int ordinal = 0,
  int startMs = 0,
  int endMs = 1000,
  SemanticLayer layer = SemanticLayer.l0,
  bool folded = false,
  bool manualExpanded = false,
  List<String> speakerIds = const <String>['speaker-1'],
  List<String> speakerLabels = const <String>['讲者甲'],
  String? l1Text,
  String? l2Text,
  bool rerecognizing = false,
  bool processingFailed = false,
  AppFailure? rerecognitionFailure,
}) {
  return SegmentView(
    segment: TranscriptSegment(
      id: id,
      sessionId: 's',
      kind: SegmentKind.text,
      ordinal: ordinal,
      capturedStartMs: startMs,
      capturedEndMs: endMs,
      chunkIds: const <String>['chunk'],
      sourceFinalIds: <String>[id],
    ),
    l0Text: text,
    l1Text: l1Text,
    l2Text: l2Text,
    visibleText: text,
    visibleLayer: layer,
    isFolded: folded,
    manualExpanded: manualExpanded,
    speakerIds: speakerIds,
    speakerLabels: speakerLabels,
    rerecognizing: rerecognizing,
    processingFailed: processingFailed,
    rerecognitionFailure: rerecognitionFailure,
  );
}

/// 一个 GAP 段；[text] 不是省略号时表示已恢复识别的新文字。
SegmentView gapSegment({
  required String id,
  String text = TranscriptSegment.gapDisplayText,
  int ordinal = 0,
  int startMs = 2000,
  int endMs = 3000,
}) {
  return SegmentView(
    segment: TranscriptSegment(
      id: id,
      sessionId: 's',
      kind: SegmentKind.gap,
      ordinal: ordinal,
      capturedStartMs: startMs,
      capturedEndMs: endMs,
      chunkIds: const <String>['chunk'],
      gapReason: GapReason.asrOverload,
    ),
    l0Text: text,
    visibleText: text,
    visibleLayer: SemanticLayer.l0,
    isFolded: false,
    manualExpanded: false,
    speakerLabels: const <String>[],
  );
}

/// 只提供只读阅读状态的控制器。
class FakeReaderController extends TranscriptReaderController {
  TranscriptUiState _state = const TranscriptUiState.empty();

  int freeReadingChanges = 0;

  @override
  TranscriptUiState get transcript => _state;

  /// 替换状态并通知；未传的字段保持原值。
  void publish({
    Object? sessionId = _unset,
    List<SegmentView>? segments,
    ReadingMode? mode,
    Object? partialText = _unset,
    Object? partialStartMs = _unset,
    Object? partialEndMs = _unset,
  }) {
    final TranscriptUiState previous = _state;
    _state = TranscriptUiState(
      sessionId: identical(sessionId, _unset)
          ? previous.sessionId
          : sessionId! as String,
      segments: segments ?? previous.segments,
      mode: mode ?? previous.mode,
      livePartialText: identical(partialText, _unset)
          ? previous.livePartialText
          : partialText as String?,
      livePartialStartMs: identical(partialStartMs, _unset)
          ? previous.livePartialStartMs
          : partialStartMs as int?,
      livePartialEndMs: identical(partialEndMs, _unset)
          ? previous.livePartialEndMs
          : partialEndMs as int?,
    );
    notifyListeners();
  }

  @override
  Future<void> setFreeReading(bool free) async {
    freeReadingChanges++;
    publish(mode: free ? ReadingMode.freeReading : ReadingMode.followBottom);
  }
}

/// 说话人入口的本地动作替身。
class FakeLocalController extends FakeReaderController
    implements LocalTranscriptActions {
  final Map<String, String> names = <String, String>{'speaker-1': 'speaker-1'};
  final List<(String, String)> renames = <(String, String)>[];
  final List<(String, String?)> assignments = <(String, String?)>[];
  final List<String> rerecognized = <String>[];
  List<SegmentView> segments = <SegmentView>[];

  @override
  Map<String, String> get speakers => Map<String, String>.unmodifiable(names);

  @override
  Future<void> renameSpeaker(String speakerId, String name) async {
    renames.add((speakerId, name));
    names[speakerId] = name;
    segments = <SegmentView>[
      for (final SegmentView segment in segments)
        SegmentView(
          segment: segment.segment,
          l0Text: segment.l0Text,
          l1Text: segment.l1Text,
          l2Text: segment.l2Text,
          visibleText: segment.visibleText,
          visibleLayer: segment.visibleLayer,
          isFolded: segment.isFolded,
          manualExpanded: segment.manualExpanded,
          speakerIds: segment.speakerIds,
          speakerLabels: <String>[
            for (final String id in segment.speakerIds)
              if (segment.speakerIds.length == 1) name else id,
          ],
          speakerManual: segment.speakerManual,
        ),
    ];
    publish(segments: segments);
  }

  @override
  Future<void> assignSpeaker(String segmentId, String? speakerId) async {
    assignments.add((segmentId, speakerId));
  }

  @override
  Future<void> rerecognizeSegment(String segmentId) async {
    rerecognized.add(segmentId);
  }
}

/// 折叠与全局动作的替身；只实现阅读区实际会调用的成员。
class FakeAppController extends FakeReaderController
    implements EchoAppController {
  FakeAppController(this._layers);

  final Map<String, FakeLayer> _layers;
  final List<String> expanded = <String>[];
  final List<String> collapsed = <String>[];
  final List<String> locks = <String>[];
  final List<String> rerecognized = <String>[];
  final List<String> copied = <String>[];
  final List<String> played = <String>[];
  final List<String> retried = <String>[];
  final RecordingUiState _recording = const RecordingUiState.idle();

  /// 首段 ID → 层级状态。
  @override
  RecordingUiState get recording => _recording;

  @override
  Future<void> expandSegment(String segmentId) async {
    expanded.add(segmentId);
    final FakeLayer? layer = _layers[segmentId];
    if (layer == null) {
      return;
    }
    layer.layer = layer.expanded();
    _publishSegments();
  }

  @override
  Future<void> collapseSegment(String segmentId) async {
    collapsed.add(segmentId);
    final FakeLayer? layer = _layers[segmentId];
    if (layer == null) {
      return;
    }
    layer.layer = layer.shortest();
    layer.manualExpanded = false;
    _publishSegments();
  }

  @override
  Future<void> toggleSegmentLock(String segmentId) async {
    locks.add(segmentId);
    final FakeLayer? layer = _layers[segmentId];
    if (layer == null) {
      return;
    }
    layer.manualExpanded = !layer.manualExpanded;
    _publishSegments();
  }

  @override
  Future<void> rerecognizeSegment(String segmentId) async {
    rerecognized.add(segmentId);
  }

  @override
  Future<void> copySegment(String segmentId) async {
    copied.add(segmentId);
  }

  @override
  Future<void> editL1(String segmentId, String text) async {}

  @override
  Future<void> deleteUserL1(String segmentId) async {}

  @override
  Future<void> playSegment(String segmentId) async {
    played.add(segmentId);
  }

  @override
  Future<void> requestPlaybackWhileRecording(String segmentId) async {
    played.add(segmentId);
  }

  @override
  Future<void> retryProcessing(String segmentId) async {
    retried.add(segmentId);
  }

  void _publishSegments() {
    publish(
      segments: <SegmentView>[
        for (final MapEntry<String, FakeLayer> entry in _layers.entries)
          entry.value.view(entry.key),
      ],
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 假段的分层状态。
class FakeLayer {
  FakeLayer({
    required this.l1,
    this.l2,
    this.l3,
    this.layer = SemanticLayer.l1,
    this.manualExpanded = false,
    this.speakerIds = const <String>['speaker-1'],
  });

  final String l1;
  final String? l2;
  final String? l3;
  SemanticLayer layer;
  bool manualExpanded;
  final List<String> speakerIds;

  SemanticLayer deepest() {
    if (l3 != null) {
      return SemanticLayer.l3;
    }
    if (l2 != null) {
      return SemanticLayer.l2;
    }
    return SemanticLayer.l1;
  }

  /// 展开一档：L3→L2→L1，L1 已是最详细。
  SemanticLayer expanded() {
    if (layer.level > SemanticLayer.l1.level) {
      return SemanticLayer.values.firstWhere(
        (SemanticLayer value) => value.level == layer.level - 1,
        orElse: () => SemanticLayer.l1,
      );
    }
    return layer;
  }

  /// 有效最短档。
  SemanticLayer shortest() => deepest();

  String textAt(SemanticLayer target) => switch (target) {
    SemanticLayer.l3 => l3 ?? l2 ?? l1,
    SemanticLayer.l2 => l2 ?? l1,
    _ => l1,
  };

  SegmentView view(String id) => textSegment(
    id: id,
    text: textAt(layer),
    layer: layer,
    folded: layer != deepest(),
    manualExpanded: manualExpanded,
    speakerIds: speakerIds,
    l1Text: l1,
    l2Text: l2,
  );
}
