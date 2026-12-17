/// 实时阅读流：连续排版、段内背景与段级交互。
///
/// - 同流相邻正文段以单个空格拼接；层级、折叠、GAP 与显式断行处开新流。
/// - 段背景按真实行盒连成连续轮廓；播放位置按段区间整段高亮。
/// - 单击选中并弹出底部胶囊；长按进入多选拖选；GAP 单独居中一行。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show setEquals, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';
import '../floating_capsule_metrics.dart';
import '../motion/echo_motion.dart';
import 'reading_flow_motion.dart';
import 'segment_actions.dart';
import 'segment_labels.dart';
import 'transcript_flow.dart';

class TranscriptReader extends StatefulWidget {
  const TranscriptReader({
    super.key,
    required this.controller,
    this.active = true,
    this.playbackPositionMs,
    this.onPlaySegment,
    this.onCapsuleVisibilityChanged,
  });

  final contract.TranscriptReaderController controller;

  /// 是否为当前可见页面；false 时新内容立即完整，切回可见时不补播。
  final bool active;

  /// 当前播放位置（原录音绝对毫秒）；非 null 时整段高亮命中的可见段。
  final int? playbackPositionMs;
  final ValueChanged<contract.SegmentView>? onPlaySegment;

  /// 选段胶囊真实可见性变化；仅在可见性实际改变后于帧末回调。
  final ValueChanged<bool>? onCapsuleVisibilityChanged;

  @override
  State<TranscriptReader> createState() => _TranscriptReaderState();
}

class _TranscriptReaderState extends State<TranscriptReader> {
  final ScrollController _scroll = ScrollController();
  final GlobalKey _viewportKey = GlobalKey();
  final Map<String, GlobalKey> _flowKeys = <String, GlobalKey>{};
  final Map<String, GlobalKey> _flowBodyKeys = <String, GlobalKey>{};
  final Map<String, GlobalKey> _gapKeys = <String, GlobalKey>{};

  static const double _flowTopSpacing = 6;
  List<TranscriptFlow> _flows = const <TranscriptFlow>[];
  Map<String, TranscriptFlow> _flowOfSegment = const <String, TranscriptFlow>{};

  /// 按 capturedStartMs 升序的播放命中区间；仅在 flows 变化时重建。
  /// 每项：(startMs, endMs, segmentId)，用二分定位播放位置。
  List<({int startMs, int endMs, String id})> _playbackIntervals =
      const <({int startMs, int endMs, String id})>[];
  Map<String, String> _outgoingText = const <String, String>{};
  Map<String, double> _previousHeights = const <String, double>{};
  contract.TranscriptUiState _last = const contract.TranscriptUiState.empty();
  EchoMotion _motion = EchoMotion.standard;
  bool _userScrolling = false;
  bool _disposed = false;
  bool _anchorRestoreScheduled = false;
  _ReaderAnchor? _pendingAnchor;
  Set<String> _selectedIds = <String>{};
  String? _primaryId;
  bool _multiSelect = false;
  bool _capsuleSuspended = false;
  ({String anchor, Set<String> snapshot, bool target})? _drag;
  bool _capsuleVisible = false;
  bool _capsuleReportScheduled = false;
  int? _activePointerId;
  String? _pressedId;
  String? _hoverId;
  String? _playbackId;
  bool _followFixScheduled = false;

  contract.TranscriptReaderController get _controller => widget.controller;

  contract.EchoAppController? get _appController {
    final contract.TranscriptReaderController controller = _controller;
    return controller is contract.EchoAppController ? controller : null;
  }

  bool get _followBottom => _last.mode == contract.ReadingMode.followBottom;

  bool get _hasContent =>
      _last.segments.isNotEmpty || (_last.livePartialText?.isNotEmpty ?? false);

  @override
  void initState() {
    super.initState();
    _controller.addListener(_handleControllerChanged);
    _last = _controller.transcript;
    _setFlows(_last.segments);
    _playbackId = _computePlaybackId();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motion = EchoMotion.of(context);
  }

  @override
  void didUpdateWidget(TranscriptReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
      _resetSession();
      _resetSelection();
      _handleControllerChanged();
    }
    if (oldWidget.playbackPositionMs != widget.playbackPositionMs) {
      if (widget.playbackPositionMs == null) _capsuleSuspended = false;
      final String? next = _computePlaybackId();
      if (next != _playbackId) {
        // 仅命中段真正变化时才重建；同一段内位置推进不触碰整棵列表。
        _playbackId = next;
        if (mounted) setState(() {});
      }
    }
    if (oldWidget.active && !widget.active) {
      _activePointerId = null;
      _pressedId = null;
      _hoverId = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _controller.removeListener(_handleControllerChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _resetSession() {
    _flowKeys.clear();
    _flowBodyKeys.clear();
    _gapKeys.clear();
    _flows = const <TranscriptFlow>[];
    _flowOfSegment = const <String, TranscriptFlow>{};
    _playbackIntervals = const <({int startMs, int endMs, String id})>[];
    _outgoingText = const <String, String>{};
    _previousHeights = const <String, double>{};
  }

  void _handleControllerChanged() {
    if (_disposed) return;
    final contract.TranscriptUiState next = _controller.transcript;
    final bool sessionChanged = next.sessionId != _last.sessionId;
    final bool segmentsChanged = !_sameSegments(_last.segments, next.segments);
    final List<TranscriptFlow> previousFlows = _flows;
    final bool contentChanged = sessionChanged ||
        segmentsChanged ||
        next.livePartialText != _last.livePartialText;
    final _ReaderAnchor? anchor =
        segmentsChanged && !sessionChanged ? _captureAnchor() : null;
    if (sessionChanged) {
      _resetSession();
      _resetSelection();
      _pendingAnchor = null;
    } else if (segmentsChanged) {
      _pendingAnchor = anchor;
      _pruneSelection(next.segments);
    }
    _last = next;
    if (contentChanged) {
      _hoverId = null;
      if (_pressedId != null && _viewById(_pressedId!) == null) {
        _pressedId = null;
      }
    }
    if (sessionChanged || segmentsChanged) {
      _setFlows(
        next.segments,
        previousFlows:
            segmentsChanged && !sessionChanged ? previousFlows : null,
      );
    }
    final bool empty =
        next.segments.isEmpty && !(next.livePartialText?.isNotEmpty ?? false);
    if (empty) {
      if (_selectedIds.isNotEmpty || _multiSelect) _resetSelection();
      _ensureFollowWhenEmpty();
    }
    _playbackId = _computePlaybackId();
    if (!mounted) return;
    setState(() {});
    if (_previousHeights.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((Duration _) {
        if (mounted) _previousHeights = const <String, double>{};
      });
    }
    if (!contentChanged) return;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) return;
      if (_followBottom) {
        _scrollToBottom();
      } else if (anchor != null) {
        _restoreAnchor(anchor);
      }
    });
  }

  void _ensureFollowWhenEmpty() {
    if (!_last.isFreeReading || _followFixScheduled) return;
    _followFixScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _followFixScheduled = false;
      if (!mounted || !_last.isFreeReading) return;
      final bool empty = _last.segments.isEmpty &&
          !(_last.livePartialText?.isNotEmpty ?? false);
      if (empty) unawaited(_controller.setFreeReading(false));
    });
  }

  void _pruneSelection(List<contract.SegmentView> segments) {
    final Set<String> alive = <String>{
      for (final contract.SegmentView segment in segments) segment.segment.id,
    };
    final Set<String> next = _selectedIds.where(alive.contains).toSet();
    String? primary = _primaryId;
    if (primary != null && !next.contains(primary)) {
      primary = next.isEmpty ? null : next.last;
    }
    if (setEquals(next, _selectedIds) && primary == _primaryId) return;
    _selectedIds = next;
    _primaryId = primary;
    if (_selectedIds.isEmpty) _multiSelect = false;
  }

  void _resetSelection() {
    _selectedIds = <String>{};
    _primaryId = null;
    _multiSelect = false;
    _capsuleSuspended = false;
    _drag = null;
    _pressedId = null;
    _hoverId = null;
  }

  bool _sameSegments(
    List<contract.SegmentView> previous,
    List<contract.SegmentView> next,
  ) {
    if (identical(previous, next)) return true;
    if (previous.length != next.length) return false;
    for (int i = 0; i < previous.length; i++) {
      final contract.SegmentView a = previous[i], b = next[i];
      if (a.segment.id != b.segment.id ||
          a.visibleText != b.visibleText ||
          a.visibleLayer != b.visibleLayer ||
          a.isFolded != b.isFolded ||
          a.manualExpanded != b.manualExpanded ||
          a.processingFailed != b.processingFailed ||
          a.rerecognizing != b.rerecognizing ||
          a.rerecognitionFailure?.code != b.rerecognitionFailure?.code ||
          a.rerecognitionFailure?.message !=
              b.rerecognitionFailure?.message) {
        return false;
      }
    }
    return true;
  }

  void _setFlows(
    List<contract.SegmentView> segments, {
    List<TranscriptFlow>? previousFlows,
  }) {
    final List<TranscriptFlow> flows = groupTranscriptFlows(segments);
    final Map<String, TranscriptFlow> bySegment = <String, TranscriptFlow>{};
    for (final TranscriptFlow flow in flows) {
      for (final contract.SegmentView segment in flow.segments) {
        bySegment[segment.segment.id] = flow;
      }
    }
    _flows = flows;
    _flowOfSegment = bySegment;
    _playbackIntervals = _buildPlaybackIntervals(flows);
    _outgoingText = _computeOutgoingText(flows, previousFlows);
    final Set<String> alive = <String>{
      for (final TranscriptFlow flow in flows) flow.id,
    };
    for (final Map<String, GlobalKey> map in <Map<String, GlobalKey>>[
      _flowKeys,
      _flowBodyKeys,
      _gapKeys,
    ]) {
      map.removeWhere((String key, _) => !alive.contains(key));
    }
  }

  /// 构建按 capturedStartMs 升序的区间索引；GAP 段同样可命中（与旧遍历一致）。
  static List<({int startMs, int endMs, String id})> _buildPlaybackIntervals(
    List<TranscriptFlow> flows,
  ) {
    final List<({int startMs, int endMs, String id})> intervals =
        <({int startMs, int endMs, String id})>[];
    for (final TranscriptFlow flow in flows) {
      for (final contract.SegmentView segment in flow.segments) {
        intervals.add((
          startMs: segment.segment.capturedStartMs,
          endMs: segment.segment.capturedEndMs,
          id: segment.segment.id,
        ));
      }
    }
    intervals.sort((a, b) => a.startMs.compareTo(b.startMs));
    return intervals;
  }

  Map<String, String> _computeOutgoingText(
    List<TranscriptFlow> flows,
    List<TranscriptFlow>? previousFlows,
  ) {
    if (previousFlows == null) return const <String, String>{};
    final Map<String, TranscriptFlow> previousById = <String, TranscriptFlow>{
      for (final TranscriptFlow flow in previousFlows) flow.id: flow,
    };
    final Map<String, String> outgoing = <String, String>{};
    for (final TranscriptFlow flow in flows) {
      final TranscriptFlow? previous = previousById[flow.id];
      if (previous == null) continue;
      final Set<String> retained = <String>{
        for (final contract.SegmentView segment in flow.segments)
          segment.segment.id,
      };
      final String? prefix = previous.textForRetainedPrefix(retained);
      if (prefix != null && prefix != flow.text) outgoing[flow.id] = prefix;
    }
    return outgoing;
  }

  /// 分组集合变化后，旧布局给每个受影响新流留下的高度预算。
  ///
  /// 按旧流实际布局高度与旧段在新流中的字符跨度分配，并补偿流间距，使过渡
  /// 首帧总高接近旧总高。纯矫正的流保持连续弹簧，不接管高度。
  Map<String, double> _computePreviousHeights(
    List<TranscriptFlow> flows,
    List<TranscriptFlow>? previousFlows,
    Map<String, TranscriptFlow> newFlowOfSegment,
  ) {
    if (previousFlows == null || previousFlows.isEmpty) {
      return const <String, double>{};
    }
    final Map<String, TranscriptFlow> previousById = <String, TranscriptFlow>{
      for (final TranscriptFlow flow in previousFlows) flow.id: flow,
    };
    final Map<String, ({double height, int contributors})> allocated =
        <String, ({double height, int contributors})>{};
    const double spacing = _flowTopSpacing;
    for (final TranscriptFlow oldFlow in previousFlows) {
      if (oldFlow.isGapMarker) continue;
      final Map<String, List<int>> spans = <String, List<int>>{};
      for (final contract.SegmentView segment in oldFlow.segments) {
        final String id = segment.segment.id;
        final TranscriptFlow? next = newFlowOfSegment[id];
        if (next == null || next.isGapMarker) continue;
        final int start = oldFlow.starts[id] ?? 0;
        final int end = start + segment.visibleText.length;
        final List<int>? span = spans[next.id];
        if (span == null) {
          spans[next.id] = <int>[start, end];
        } else {
          if (start < span[0]) span[0] = start;
          if (end > span[1]) span[1] = end;
        }
      }
      if (spans.isEmpty) continue;
      int covered = 0;
      for (final List<int> span in spans.values) {
        covered += span[1] - span[0];
      }
      if (covered <= 0) continue;
      final double textHeight = _flowBodyHeight(oldFlow.id) ?? 0;
      final double available =
          math.max(0.0, textHeight - spacing * (spans.length - 1));
      for (final MapEntry<String, List<int>> entry in spans.entries) {
        final int length = entry.value[1] - entry.value[0];
        final ({double height, int contributors})? previous = allocated[entry.key];
        allocated[entry.key] = (
          height: (previous?.height ?? 0) + available * length / covered,
          contributors: (previous?.contributors ?? 0) + 1,
        );
      }
    }
    final Map<String, double> budgets = <String, double>{};
    for (final TranscriptFlow flow in flows) {
      final ({double height, int contributors})? base = allocated[flow.id];
      if (base == null ||
          flow.isGapMarker ||
          !_flowGroupingChanged(flow, previousById[flow.id])) {
        continue;
      }
      budgets[flow.id] = math.max(
        0.0,
        base.height + spacing * (base.contributors - 1),
      );
    }
    return budgets;
  }

  bool _flowGroupingChanged(TranscriptFlow flow, TranscriptFlow? previous) {
    if (previous == null ||
        previous.isGapMarker != flow.isGapMarker ||
        previous.segments.length != flow.segments.length) {
      return true;
    }
    for (int i = 0; i < flow.segments.length; i++) {
      if (previous.segments[i].segment.id != flow.segments[i].segment.id) {
        return true;
      }
    }
    return false;
  }

  RenderBox? _boxOf(GlobalKey? key, {bool sized = false}) {
    final RenderObject? object = key?.currentContext?.findRenderObject();
    if (object is! RenderBox || !object.attached) return null;
    return sized && !object.hasSize ? null : object;
  }

  RenderBox? _viewportBox() => _boxOf(_viewportKey);
  RenderBox? _gapBox(String id) => _boxOf(_gapKeys[id]);

  RenderParagraph? _paragraphOf(String id) {
    final RenderBox? box = _boxOf(_flowKeys[id]);
    return box is RenderParagraph ? box : null;
  }

  GlobalKey _key(Map<String, GlobalKey> map, String label, String id) =>
      map.putIfAbsent(id, () => GlobalKey(debugLabel: '$label-$id'));

  double? _flowBodyHeight(String id) =>
      _boxOf(_flowBodyKeys[id], sized: true)?.size.height;

  void _scrollToBottom({bool jumpWhenNear = false}) {
    if (!_scroll.hasClients) return;
    final ScrollPosition position = _scroll.position;
    if (!position.hasContentDimensions) return;
    final double target = position.maxScrollExtent;
    final bool near = (position.pixels - target).abs() < 0.5;
    if (near && !jumpWhenNear) return;
    final EchoMotion motion = _motion;
    if (near || motion.reduceMotion) {
      position.jumpTo(target);
      return;
    }
    unawaited(
      _scroll.animateTo(
        target,
        duration: motion.base,
        curve: motion.geometryCurve,
      ),
    );
  }

  _ReaderAnchor? _captureAnchor() {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null || _flows.isEmpty) return null;
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderBox? box = _gapBox(flow.id);
        if (box == null) continue;
        final double top = box.localToGlobal(Offset.zero).dy;
        if (top + box.size.height > viewportTop + 0.5) {
          return _ReaderAnchor(flow.first.segment.id, viewportTop - top);
        }
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null) continue;
      final double paragraphTop = paragraph.localToGlobal(Offset.zero).dy;
      if (paragraphTop + paragraph.size.height <= viewportTop + 0.5) continue;
      double topOf(contract.SegmentView segment) =>
          paragraphTop +
          paragraph
              .getOffsetForCaret(
                TextPosition(offset: flow.starts[segment.segment.id]!),
                Rect.zero,
              )
              .dy;
      for (final contract.SegmentView segment in flow.segments) {
        final double top = topOf(segment);
        if (top > viewportTop + 0.5) {
          return _ReaderAnchor(segment.segment.id, viewportTop - top);
        }
      }
      final contract.SegmentView last = flow.segments.last;
      return _ReaderAnchor(last.segment.id, viewportTop - topOf(last));
    }
    return null;
  }

  void _restoreAnchor(_ReaderAnchor anchor) {
    final RenderBox? viewport = _viewportBox();
    if (!_scroll.hasClients || viewport == null) return;
    final TranscriptFlow? flow = _flowOfSegment[anchor.segmentId];
    if (flow == null) return;
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    double? top;
    if (flow.isGapMarker) {
      top = _gapBox(flow.id)?.localToGlobal(Offset.zero).dy;
    } else {
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      final int? start = flow.starts[anchor.segmentId];
      if (paragraph != null && start != null) {
        top = paragraph.localToGlobal(Offset.zero).dy +
            paragraph
                .getOffsetForCaret(TextPosition(offset: start), Rect.zero)
                .dy;
      }
    }
    if (top == null) return;
    final double delta = (top + anchor.offset) - viewportTop;
    if (delta.abs() < 0.5) return;
    final ScrollPosition position = _scroll.position;
    final double target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() < 0.5) return;
    position.jumpTo(target);
  }

  void _handleFlowHeightChanged() {
    if (_pendingAnchor == null ||
        _anchorRestoreScheduled ||
        _userScrolling ||
        _followBottom) {
      return;
    }
    _anchorRestoreScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _anchorRestoreScheduled = false;
      if (!mounted || _userScrolling || _followBottom) return;
      final _ReaderAnchor? pending = _pendingAnchor;
      if (pending != null) _restoreAnchor(pending);
    });
  }

  void _enterFreeReading() {
    if (!_hasContent || _last.isFreeReading) return;
    unawaited(_controller.setFreeReading(true));
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    switch (notification) {
      case ScrollStartNotification(dragDetails: final DragStartDetails? details)
          when details != null:
        _userScrolling = true;
        _pendingAnchor = null;
        _enterFreeReading();
      case ScrollUpdateNotification(
            dragDetails: final DragUpdateDetails? details,
          )
          when details != null:
        _userScrolling = true;
        _pendingAnchor = null;
        _enterFreeReading();
      case ScrollEndNotification():
        final bool wasUserScrolling = _userScrolling;
        _userScrolling = false;
        if (wasUserScrolling &&
            _last.isFreeReading &&
            _hasContent &&
            _scroll.hasClients &&
            _scroll.position.pixels >= _scroll.position.maxScrollExtent - 1) {
          unawaited(_controller.setFreeReading(false));
        }
      default:
        break;
    }
    return false;
  }

  void _returnToLatest() {
    if (!_hasContent) return;
    if (_last.isFreeReading) unawaited(_controller.setFreeReading(false));
    _scrollToBottom(jumpWhenNear: true);
  }

  Iterable<(TranscriptFlow, Offset, Size, RenderParagraph?)> _flowGeometry(
    RenderBox viewport,
  ) sync* {
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderBox? box = _gapBox(flow.id);
        if (box == null) continue;
        yield (
          flow,
          box.localToGlobal(Offset.zero, ancestor: viewport),
          box.size,
          null,
        );
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null) continue;
      yield (
        flow,
        paragraph.localToGlobal(Offset.zero, ancestor: viewport),
        paragraph.size,
        paragraph,
      );
    }
  }

  contract.SegmentView? _segmentInFlow(TranscriptFlow flow, String id) {
    for (final contract.SegmentView segment in flow.segments) {
      if (segment.segment.id == id) return segment;
    }
    return null;
  }

  (TranscriptFlow, contract.SegmentView)? _hitAt(
    Offset global, {
    double maxVerticalGap = 2,
  }) {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) return null;
    final Offset point = viewport.globalToLocal(global);
    TranscriptFlow? best;
    RenderParagraph? bestParagraph;
    double bestDistance = double.infinity;
    Offset? bestLocal;
    for (final (
          TranscriptFlow flow,
          Offset topLeft,
          Size size,
          RenderParagraph? paragraph,
        )
        in _flowGeometry(viewport)) {
      final Rect rect = topLeft & size;
      final double distance = point.dy < rect.top
          ? rect.top - point.dy
          : point.dy > rect.bottom
              ? point.dy - rect.bottom
              : 0;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = flow;
        bestParagraph = paragraph;
        bestLocal = point - topLeft;
      }
    }
    if (best == null || bestDistance > maxVerticalGap) return null;
    if (best.isGapMarker) return (best, best.first);
    if (bestParagraph == null || bestLocal == null) return null;
    final TextPosition position = bestParagraph.getPositionForOffset(bestLocal);
    return (
      best,
      _segmentInFlow(best, best.segmentIdAt(position.offset)) ?? best.first,
    );
  }

  /// 精确文字盒命中：即时反馈、单击与长按起点必须落在真实字形区域内。
  (TranscriptFlow, contract.SegmentView)? _hitAtText(Offset global) {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) return null;
    final Offset point = viewport.globalToLocal(global);
    for (final (
          TranscriptFlow flow,
          Offset topLeft,
          Size size,
          RenderParagraph? paragraph,
        )
        in _flowGeometry(viewport)) {
      if (flow.isGapMarker) {
        if ((topLeft & size).contains(point)) return (flow, flow.first);
        continue;
      }
      final RenderParagraph text = paragraph!;
      final Offset local = point - topLeft;
      if (!(Offset.zero & text.size).contains(local)) continue;
      final TextPosition position = text.getPositionForOffset(local);
      final String id = flow.segmentIdAt(position.offset);
      final contract.SegmentView? segment = _segmentInFlow(flow, id);
      final int? start = flow.starts[id];
      final int length = segment?.visibleText.length ?? 0;
      if (segment == null || start == null || length <= 0) continue;
      final List<TextBox> boxes = text.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + length),
        boxHeightStyle: ui.BoxHeightStyle.includeLineSpacingMiddle,
        boxWidthStyle: ui.BoxWidthStyle.tight,
      );
      for (final TextBox box in boxes) {
        if (box.toRect().inflate(0.5).contains(local)) return (flow, segment);
      }
    }
    return null;
  }

  contract.SegmentView? _viewById(String id) {
    for (final contract.SegmentView segment in _last.segments) {
      if (segment.segment.id == id) return segment;
    }
    return null;
  }

  List<String> get _selectableIds => <String>[
        for (final contract.SegmentView segment in _last.segments)
          if (segment.visibleText.isNotEmpty) segment.segment.id,
      ];

  void _selectSegment(String id) {
    if (_viewById(id) == null) return;
    if (_multiSelect) {
      setState(() {
        _capsuleSuspended = false;
        final Set<String> next = Set<String>.of(_selectedIds);
        if (next.remove(id)) {
          if (_primaryId == id) _primaryId = next.isEmpty ? null : next.last;
        } else {
          next.add(id);
          _primaryId = id;
        }
        _selectedIds = next;
        if (_selectedIds.isEmpty) _multiSelect = false;
      });
      return;
    }
    if (_selectedIds.length == 1 && _selectedIds.contains(id)) {
      if (_capsuleSuspended && widget.playbackPositionMs != null) {
        setState(() => _capsuleSuspended = false);
        return;
      }
      _clearSelection();
      return;
    }
    setState(() {
      _capsuleSuspended = false;
      _selectedIds = <String>{id};
      _primaryId = id;
    });
  }

  void _clearSelection() {
    if (_selectedIds.isEmpty && !_multiSelect) return;
    setState(_resetSelection);
  }

  void _reportCapsuleVisibility(bool visible) {
    if (visible == _capsuleVisible) return;
    _capsuleVisible = visible;
    if (widget.onCapsuleVisibilityChanged == null ||
        _capsuleReportScheduled) {
      return;
    }
    _capsuleReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _capsuleReportScheduled = false;
      if (mounted) widget.onCapsuleVisibilityChanged?.call(_capsuleVisible);
    });
  }

  void _beginMultiSelect(String id) {
    if (_viewById(id) == null) return;
    final bool wasSelected = _selectedIds.contains(id);
    final Set<String> snapshot = Set<String>.of(_selectedIds)..add(id);
    setState(() {
      _multiSelect = true;
      _capsuleSuspended = false;
      _drag = (anchor: id, snapshot: snapshot, target: !wasSelected);
      _selectedIds = Set<String>.of(snapshot);
      _primaryId = id;
    });
  }

  void _applyRange(String currentId) {
    final ({String anchor, Set<String> snapshot, bool target})? drag = _drag;
    if (drag == null) return;
    final List<String> ids = _selectableIds;
    final int anchorIndex = ids.indexOf(drag.anchor);
    final int currentIndex = ids.indexOf(currentId);
    if (anchorIndex < 0 || currentIndex < 0) return;
    final int low = math.min(anchorIndex, currentIndex);
    final int high = math.max(anchorIndex, currentIndex);
    final Set<String> next = Set<String>.of(drag.snapshot);
    for (int i = low; i <= high; i++) {
      if (drag.target) {
        next.add(ids[i]);
      } else {
        next.remove(ids[i]);
      }
    }
    if (setEquals(next, _selectedIds) && currentId == _primaryId) return;
    setState(() {
      _selectedIds = next;
      _primaryId = currentId;
    });
  }

  void _handleTapUp(TapUpDetails details) {
    final (TranscriptFlow, contract.SegmentView)? hit =
        _hitAtText(details.globalPosition);
    if (hit == null) {
      _clearSelection();
      return;
    }
    final contract.SegmentView segment = hit.$2;
    if (segment.isGap) {
      unawaited(showGapDetailsDialog(context, segment: segment));
      return;
    }
    _selectSegment(segment.segment.id);
  }

  void _handleLongPressStart(LongPressStartDetails details) {
    final (TranscriptFlow, contract.SegmentView)? hit =
        _hitAtText(details.globalPosition);
    if (hit != null) _beginMultiSelect(hit.$2.segment.id);
  }

  void _handleLongPressMove(LongPressMoveUpdateDetails details) {
    if (_drag == null) return;
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAt(
      details.globalPosition,
      maxVerticalGap: double.infinity,
    );
    if (hit != null) _applyRange(hit.$2.segment.id);
  }

  void _endDragSelection() {
    if (_drag != null) setState(() => _drag = null);
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointerId != null) return;
    _activePointerId = event.pointer;
    _setPressed(event.position);
    _enterFreeReading();
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointerId || event.buttons == 0) return;
    _setPressed(event.position);
  }

  void _releasePointer(int pointer) {
    if (pointer != _activePointerId) return;
    _activePointerId = null;
    _clearPressed();
  }

  void _setPressed(Offset global) {
    final String? id = _hitAtText(global)?.$2.segment.id;
    if (id != _pressedId) setState(() => _pressedId = id);
  }

  void _clearPressed() {
    if (_pressedId != null) setState(() => _pressedId = null);
  }

  void _handleHover(PointerHoverEvent event) {
    final ui.PointerDeviceKind kind = event.kind;
    if (kind != ui.PointerDeviceKind.mouse &&
        kind != ui.PointerDeviceKind.stylus &&
        kind != ui.PointerDeviceKind.invertedStylus) {
      return;
    }
    if (!widget.active) {
      _clearHover();
      return;
    }
    final String? id = _hitAtText(event.position)?.$2.segment.id;
    if (id != _hoverId) setState(() => _hoverId = id);
  }

  void _handleHoverExit(PointerExitEvent event) => _clearHover();

  void _clearHover() {
    if (_hoverId != null) setState(() => _hoverId = null);
  }

  KeyEventResult _handleFlowKey(TranscriptFlow flow, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final LogicalKeyboardKey key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _clearSelection();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      final contract.SegmentView first = flow.first;
      if (first.isGap) {
        unawaited(showGapDetailsDialog(context, segment: first));
      } else {
        _selectSegment(first.segment.id);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  String _failureSemantic(int? code) => switch (code) {
        0 => '处理失败',
        1 => '重新识别失败',
        2 => '正在重新识别',
        _ => '',
      };

  String _semanticLabel(TranscriptFlow flow) {
    final StringBuffer buffer = StringBuffer(flow.text);
    for (final contract.SegmentView segment in flow.segments) {
      final String description =
          _failureSemantic(flow.failures[segment.segment.id]);
      if (description.isNotEmpty) buffer.write('，$description');
    }
    return buffer.toString();
  }

  Widget _buildFlow(BuildContext context, TranscriptFlow flow) {
    final ThemeData theme = Theme.of(context);
    if (flow.isGapMarker) return _buildGap(context, flow);
    final GlobalKey flowKey = _key(_flowKeys, 'flow', flow.id);
    final TextStyle? style = theme.textTheme.bodyLarge?.copyWith(height: 1.5);
    final Widget text = KeyedSubtree(
      key: flowKey,
      child: Text.rich(
        TextSpan(text: flow.text),
        key: ValueKey<String>('reading-flow-text-${flow.id}'),
        style: style,
      ),
    );
    final Widget painted = RepaintBoundary(
      child: CustomPaint(
        key: ValueKey<String>('reading-flow-bg-${flow.id}'),
        painter: SegmentBackgroundPainter(
          paragraphKey: flowKey,
          flow: flow,
          selected: _selectedIds,
          pressedId: _pressedId,
          hoveredId: _hoverId,
          playbackId: _playbackId,
          playbackColor: theme.colorScheme.primary.withValues(alpha: 0.14),
          selectionColor:
              theme.colorScheme.primaryContainer.withValues(alpha: 0.62),
          pressColor: theme.colorScheme.onSurface.withValues(alpha: 0.10),
          hoverColor: theme.colorScheme.onSurface.withValues(alpha: 0.06),
          errorColor: theme.colorScheme.error,
          warningColor: theme.colorScheme.tertiary,
          progressColor: theme.colorScheme.secondaryContainer,
        ),
        child: text,
      ),
    );
    final bool selected = _selectedIds.contains(flow.first.segment.id);
    return Padding(
      key: ValueKey<String>('reading-flow-${flow.id}'),
      padding: const EdgeInsets.only(top: _flowTopSpacing),
      child: Focus(
        onKeyEvent: (FocusNode _, KeyEvent event) =>
            _handleFlowKey(flow, event),
        child: Semantics(
          container: true,
          label: _semanticLabel(flow),
          selected: selected,
          onTap: () => _selectSegment(flow.first.segment.id),
          onLongPress: () => _beginMultiSelect(flow.first.segment.id),
          child: ExcludeSemantics(
            child: KeyedSubtree(
              key: _key(_flowBodyKeys, 'flow-body', flow.id),
              child: ReadingFlowMotion(
                key: ValueKey<String>('reading-flow-motion-${flow.id}'),
                motion: _motion,
                flowId: flow.id,
                text: flow.text,
                style: style,
                animate: widget.active &&
                    TickerMode.valuesOf(context).enabled &&
                    !_motion.reduceMotion,
                previousText: _outgoingText[flow.id],
                previousHeight: _previousHeights[flow.id],
                onHeightChanged: _handleFlowHeightChanged,
                child: painted,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGap(BuildContext context, TranscriptFlow flow) {
    final ThemeData theme = Theme.of(context);
    final contract.SegmentView segment = flow.first;
    final GapReason? reason = segment.segment.gapReason;
    final bool selected = _selectedIds.contains(segment.segment.id);
    final Widget body = Padding(
      key: ValueKey<String>('reading-gap-block-${flow.id}'),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        key: _key(_gapKeys, 'gap', flow.id),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
              decoration: selected
                  ? BoxDecoration(
                      color: theme.colorScheme.primaryContainer.withValues(
                        alpha: 0.5,
                      ),
                      borderRadius: BorderRadius.circular(8),
                    )
                  : null,
              child: Text(
                TranscriptSegment.gapDisplayText,
                key: ValueKey<String>('reading-gap-${segment.segment.id}'),
                textAlign: TextAlign.center,
                style: theme.textTheme.titleLarge?.copyWith(
                  letterSpacing: 4,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              TextButton.icon(
                key: ValueKey<String>('gap-details-${segment.segment.id}'),
                onPressed: () =>
                    unawaited(showGapDetailsDialog(context, segment: segment)),
                icon: const Icon(Icons.info_outline, size: 16),
                label: Text(
                  '缺口 ${segmentRangeLabel(segment.segment)} · '
                  '${reason == null ? '未知原因' : gapReasonLabel(reason)}',
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ],
      ),
    );
    return Semantics(
      container: true,
      label: '缺口 ${segmentRangeLabel(segment.segment)}',
      selected: selected,
      onTap: () => unawaited(showGapDetailsDialog(context, segment: segment)),
      child: ExcludeSemantics(child: body),
    );
  }

  Widget _buildPartial(BuildContext context, contract.TranscriptUiState state) {
    final ThemeData theme = Theme.of(context);
    final String text = state.livePartialText!;
    final String range =
        state.livePartialStartMs != null && state.livePartialEndMs != null
            ? '${formatDuration(state.livePartialStartMs!)}–'
                '${formatDuration(state.livePartialEndMs!)}'
            : '识别中';
    final TextStyle style =
        theme.textTheme.bodyLarge?.copyWith(
          fontStyle: FontStyle.italic,
          color: theme.colorScheme.onSurfaceVariant,
        ) ??
        const TextStyle();
    return Container(
      key: const ValueKey<String>('partial-row'),
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: theme.colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text('临时', style: theme.textTheme.labelSmall),
              ),
              const SizedBox(width: 8),
              Text(range, style: theme.textTheme.labelSmall),
            ],
          ),
          const SizedBox(height: 6),
          Text.rich(
            key: const ValueKey<String>('reading-partial-text'),
            TextSpan(text: text),
            style: style,
          ),
        ],
      ),
    );
  }

  static const double _controlSize = FloatingCapsuleMetrics.controlSize;
  static const double _capsuleHorizontalPadding = 4;
  static const double _capsuleVerticalPadding =
      FloatingCapsuleMetrics.verticalPadding;
  static const double _capsuleBottom = FloatingCapsuleMetrics.bottomInset;
  static const double _backButtonMargin = 16;

  double _capsuleWidth(contract.SegmentView segment) {
    final contract.EchoAppController? app = _appController;
    int buttons = 3;
    if (app != null) {
      buttons++;
      if (!segment.isGap) buttons++;
    }
    return buttons * _controlSize + _capsuleHorizontalPadding * 2;
  }

  Widget _capsuleButton(
    String key,
    String label,
    IconData icon,
    FutureOr<void> Function() action,
  ) =>
      IconButton(
        key: ValueKey<String>(key),
        tooltip: label,
        icon: Icon(icon),
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(
          width: _controlSize,
          height: _controlSize,
        ),
        onPressed: () => unawaited(Future<void>.sync(action)),
      );

  Widget _buildCapsule(
    BuildContext context,
    ThemeData theme,
    contract.SegmentView segment,
  ) {
    final contract.EchoAppController? app = _appController;
    final bool isGap = segment.isGap;
    return Material(
      key: const ValueKey<String>('reading-selection-capsule'),
      color: theme.colorScheme.surfaceContainerHigh,
      elevation: 3,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: _capsuleHorizontalPadding,
          vertical: _capsuleVerticalPadding,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _capsuleButton(
              'reading-capsule-copy',
              '复制',
              Icons.copy_outlined,
              _copySelection,
            ),
            if (!isGap && app != null)
              _capsuleButton(
                'reading-capsule-edit',
                '编辑',
                Icons.edit_outlined,
                () async =>
                    editSegmentText(context, segment: segment, controller: app),
              ),
            _capsuleButton(
              'reading-capsule-play',
              '播放',
              Icons.play_arrow_outlined,
              () => _playSegment(segment),
            ),
            if (app != null)
              _capsuleButton(
                'reading-capsule-more',
                '更多',
                Icons.more_horiz,
                () => showMoreSegmentActions(
                  context,
                  segment: segment,
                  controller: app,
                ),
              ),
            _capsuleButton(
              'reading-capsule-close',
              '取消选择',
              Icons.close_rounded,
              _clearSelection,
            ),
          ],
        ),
      ),
    );
  }

  Widget _backToLatestButton() => IconButton.filledTonal(
        key: const ValueKey<String>('reading-back-to-latest'),
        tooltip: '回到最新',
        onPressed: _returnToLatest,
        icon: const Icon(Icons.vertical_align_bottom),
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(shape: const CircleBorder()),
        constraints: const BoxConstraints.tightFor(
          width: _controlSize,
          height: _controlSize,
        ),
      );

  void _playSegment(contract.SegmentView segment) {
    if (!_capsuleSuspended) setState(() => _capsuleSuspended = true);
    final ValueChanged<contract.SegmentView>? callback = widget.onPlaySegment;
    if (callback != null) {
      callback(segment);
      return;
    }
    final contract.EchoAppController? app = _appController;
    if (app != null) unawaited(app.playSegment(segment.segment.id));
  }

  Future<void> _copySelection() async {
    final contract.EchoAppController? app = _appController;
    final List<contract.SegmentView> selected = <contract.SegmentView>[
      for (final contract.SegmentView segment in _last.segments)
        if (_selectedIds.contains(segment.segment.id)) segment,
    ];
    if (selected.isEmpty) return;
    final contract.SegmentView primary =
        _viewById(_primaryId ?? selected.first.segment.id) ?? selected.first;
    if (selected.length == 1 && app != null) {
      await copySegmentText(context, segment: primary, controller: app);
      return;
    }
    final String text = selected
        .map(
          (contract.SegmentView segment) => segment.isGap
              ? TranscriptSegment.gapDisplayText
              : segment.visibleText,
        )
        .join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          selected.length == 1
              ? '已复制${segmentCopyLabel(primary)}'
              : '已复制 ${selected.length} 段',
        ),
      ),
    );
  }

  /// 在区间索引上二分定位当前播放段；O(log n)，无对象分配。
  ///
  /// 区间按 startMs 升序，同一时刻只返回第一个覆盖 ms 的段，行为与旧的
  /// 双层遍历一致（flows 顺序 → 段顺序，左闭右开）。
  String? _computePlaybackId() {
    final int? ms = widget.playbackPositionMs;
    if (ms == null || _playbackIntervals.isEmpty) return null;
    int low = 0;
    int high = _playbackIntervals.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (_playbackIntervals[mid].startMs <= ms) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    // low 是首个 startMs > ms 的下标；候选为 low-1 及其之前重叠的区间。
    for (int i = low - 1; i >= 0; i--) {
      final ({int startMs, int endMs, String id}) interval = _playbackIntervals[i];
      if (interval.startMs <= ms && ms < interval.endMs) return interval.id;
      // 区间按 startMs 有序；更早的区间若未覆盖 ms，最多只需再退一个重叠段。
      if (i == 0 || _playbackIntervals[i - 1].endMs <= interval.startMs) break;
    }
    return null;
  }

  Widget _overlaySwitcher({
    required EchoMotion motion,
    required Widget child,
    bool? reduceMotion,
    Alignment alignment = Alignment.bottomCenter,
  }) {
    return AnimatedSwitcher(
      duration: motion.fade,
      switchInCurve: motion.fadeCurve,
      switchOutCurve: motion.fadeCurve,
      transitionBuilder: (Widget child, Animation<double> animation) =>
          _CapsuleSwitcherTransition(
        animation: animation,
        reduceMotion: reduceMotion ?? motion.reduceMotion,
        alignment: alignment,
        child: child,
      ),
      child: child,
    );
  }

  Widget _buildBottomOverlay(
    BuildContext context,
    ThemeData theme,
    EchoMotion motion,
    contract.SegmentView? primary,
    bool showBackToLatest,
  ) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double width = constraints.maxWidth;
            final double capsuleWidth =
                primary == null ? 0 : _capsuleWidth(primary);
            final double capsuleRight = width / 2 + capsuleWidth / 2;
            final double backLeft = width - _backButtonMargin - _controlSize;
            const double gap = FloatingCapsuleMetrics.stackGap;
            final bool conflict = primary != null &&
                showBackToLatest &&
                capsuleRight + gap > backLeft;
            const double capsuleHeight = FloatingCapsuleMetrics.height;
            final double backBottom =
                conflict ? _capsuleBottom + capsuleHeight + gap : _capsuleBottom;
            final double overlayHeight = _capsuleBottom +
                capsuleHeight +
                (conflict ? gap + _controlSize : 0);
            return SizedBox(
              height: overlayHeight,
              width: width,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: _capsuleBottom,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        _overlaySwitcher(
                          motion: motion,
                          child: primary == null
                              ? const SizedBox.shrink(
                                  key: ValueKey<String>(
                                    'reading-capsule-empty',
                                  ),
                                )
                              : _buildCapsule(context, theme, primary),
                        ),
                      ],
                    ),
                  ),
                  AnimatedPositioned(
                    duration:
                        motion.reduceMotion ? Duration.zero : motion.base,
                    curve: motion.geometryCurve,
                    right: _backButtonMargin,
                    bottom: backBottom,
                    child: motion.reduceMotion
                        ? (showBackToLatest
                            ? _backToLatestButton()
                            : const SizedBox.shrink())
                        : _overlaySwitcher(
                            motion: motion,
                            reduceMotion: false,
                            alignment: Alignment.bottomRight,
                            child: showBackToLatest
                                ? _backToLatestButton()
                                : const SizedBox.shrink(
                                    key: ValueKey<String>(
                                      'reading-back-to-latest-empty',
                                    ),
                                  ),
                          ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final contract.TranscriptUiState state = _last;
    final ThemeData theme = Theme.of(context);
    final bool hasPartial =
        state.livePartialText != null && state.livePartialText!.isNotEmpty;
    final bool playbackActive = widget.playbackPositionMs != null;
    final bool showBackToLatest =
        state.isFreeReading && _hasContent && !playbackActive;
    final contract.SegmentView? primary =
        _primaryId == null || (playbackActive && _capsuleSuspended)
            ? null
            : _viewById(_primaryId!);
    _reportCapsuleVisibility(primary != null);
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Listener(
            onPointerDown: _handlePointerDown,
            onPointerMove: _handlePointerMove,
            onPointerUp: (PointerUpEvent event) =>
                _releasePointer(event.pointer),
            onPointerCancel: (PointerCancelEvent event) =>
                _releasePointer(event.pointer),
            child: MouseRegion(
              onHover: _handleHover,
              onExit: _handleHoverExit,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTapUp: _handleTapUp,
                onLongPressStart: _handleLongPressStart,
                onLongPressMoveUpdate: _handleLongPressMove,
                onLongPressEnd: (LongPressEndDetails _) => _endDragSelection(),
                onLongPressCancel: _endDragSelection,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _handleScrollNotification,
                  child: Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      key: _viewportKey,
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                      itemCount: _flows.length + (hasPartial ? 1 : 0),
                      itemBuilder: (BuildContext context, int index) =>
                          index < _flows.length
                              ? _buildFlow(context, _flows[index])
                              : _buildPartial(context, state),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        _buildBottomOverlay(
          context,
          theme,
          _motion,
          primary,
          showBackToLatest,
        ),
      ],
    );
  }
}

final class _CapsuleSwitcherTransition extends StatelessWidget {
  const _CapsuleSwitcherTransition({
    required this.animation,
    required this.reduceMotion,
    required this.child,
    this.alignment = Alignment.bottomCenter,
  });

  final Animation<double> animation;
  final bool reduceMotion;
  final Widget child;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (BuildContext context, Widget? child) {
        final AnimationStatus status = animation.status;
        final bool outgoing = !reduceMotion &&
            (status == AnimationStatus.reverse ||
                status == AnimationStatus.dismissed);
        final double t = animation.value.clamp(0.0, 1.0);
        final Widget content = reduceMotion
            ? child!
            : Opacity(
                opacity: t,
                child: Transform.translate(
                  offset: Offset(0, 6 * (1 - t)),
                  child: Transform.scale(
                    scale: 0.97 + 0.03 * t,
                    alignment: alignment,
                    child: child,
                  ),
                ),
              );
        return IgnorePointer(
          ignoring: outgoing,
          child: ExcludeSemantics(excluding: outgoing, child: content),
        );
      },
    );
  }
}

/// 段背景绘制器：按每段在段落里的文字盒画圆角半透明背景。
final class SegmentBackgroundPainter extends CustomPainter {
  SegmentBackgroundPainter({
    required this.paragraphKey,
    required this.flow,
    required this.selected,
    required this.pressedId,
    required this.hoveredId,
    required this.playbackId,
    required this.playbackColor,
    required this.selectionColor,
    required this.pressColor,
    required this.hoverColor,
    required this.errorColor,
    required this.warningColor,
    required this.progressColor,
  });

  final GlobalKey paragraphKey;
  final TranscriptFlow flow;
  final Set<String> selected;
  final String? pressedId;
  final String? hoveredId;
  final String? playbackId;
  final Color playbackColor;
  final Color selectionColor;
  final Color pressColor;
  final Color hoverColor;
  final Color errorColor;
  final Color warningColor;
  final Color progressColor;

  @override
  void paint(Canvas canvas, Size size) {
    final RenderObject? object =
        paragraphKey.currentContext?.findRenderObject();
    if (object is! RenderParagraph || !object.attached) return;
    final Paint fillPaint = Paint()..style = PaintingStyle.fill;
    for (final contract.SegmentView segment in flow.segments) {
      final int? start = flow.starts[segment.segment.id];
      final int length = segment.visibleText.length;
      if (start == null || length <= 0) continue;
      final bool isSelected = selected.contains(segment.segment.id);
      final bool isPlaying = playbackId == segment.segment.id;
      final bool isPressed = !isSelected && pressedId == segment.segment.id;
      final bool isHovered =
          !isSelected && !isPressed && hoveredId == segment.segment.id;
      final Color? statusFill = switch (flow.failures[segment.segment.id]) {
        0 => errorColor.withValues(alpha: 0.24),
        1 => warningColor.withValues(alpha: 0.22),
        2 => progressColor.withValues(alpha: 0.30),
        _ => null,
      };
      final Color? feedbackFill =
          isPressed ? pressColor : (isHovered ? hoverColor : null);
      if (statusFill == null &&
          feedbackFill == null &&
          !isSelected &&
          !isPlaying) {
        continue;
      }
      final List<Rect> lines = _lineRects(object, start, length);
      if (lines.isEmpty) continue;
      final Path shape = _buildShape(lines);
      if (shape.getBounds().isEmpty) continue;
      if (statusFill != null) {
        fillPaint.color = statusFill;
        canvas.drawPath(shape, fillPaint);
      }
      if (isPlaying) {
        fillPaint.color = playbackColor;
        canvas.drawPath(shape, fillPaint);
      }
      if (feedbackFill != null) {
        fillPaint.color = feedbackFill;
        canvas.drawPath(shape, fillPaint);
      }
      if (isSelected) {
        fillPaint.color = selectionColor;
        canvas.drawPath(shape, fillPaint);
      }
    }
  }

  /// 同段按文字行取盒体，同一行多个片段合并；多行首末行按文字收边。
  static List<Rect> _lineRects(
    RenderParagraph paragraph,
    int start,
    int length,
  ) {
    final List<TextBox> raw = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: start, extentOffset: start + length),
      boxHeightStyle: ui.BoxHeightStyle.includeLineSpacingMiddle,
      boxWidthStyle: ui.BoxWidthStyle.tight,
    );
    if (raw.isEmpty) return const <Rect>[];
    final List<Rect> sorted = <Rect>[
      for (final TextBox box in raw) box.toRect(),
    ]..sort((Rect a, Rect b) {
        final int byTop = a.top.compareTo(b.top);
        return byTop != 0 ? byTop : a.left.compareTo(b.left);
      });
    final List<Rect> lines = <Rect>[];
    for (final Rect rect in sorted) {
      if (lines.isNotEmpty && (rect.top - lines.last.top).abs() < 1) {
        lines[lines.length - 1] = lines.last.expandToInclude(rect);
      } else {
        lines.add(rect);
      }
    }
    if (lines.length > 1) {
      final double width = paragraph.size.width;
      final int last = lines.length - 1;
      lines[0] = Rect.fromLTRB(
        lines[0].left,
        lines[0].top + 1.5,
        width,
        lines[0].bottom - 1.5,
      );
      lines[last] = Rect.fromLTRB(
        0,
        lines[last].top,
        lines[last].right,
        lines[last].bottom,
      );
      for (int i = 1; i < last; i++) {
        lines[i] = Rect.fromLTRB(0, lines[i].top, width, lines[i].bottom);
      }
    }
    return lines;
  }

  @visibleForTesting
  static List<Rect> debugLineRects(
    RenderParagraph paragraph,
    int start,
    int length,
  ) =>
      _lineRects(paragraph, start, length);

  @visibleForTesting
  static Path debugShape(List<Rect> lines) => _buildShape(lines);

  /// 同段所有行盒连成一条连续轮廓，只在最外侧四角收 4px 圆角。
  static Path _buildShape(List<Rect> lines) {
    final int count = lines.length;
    if (count == 0) return Path();
    const double edgeInset = 1.5;
    const double horizontalPad = 3.5;
    const double cornerRadius = 4;
    final List<double> tops = <double>[
      for (final Rect line in lines) line.top,
    ];
    final List<double> bottoms = <double>[
      for (final Rect line in lines) line.bottom,
    ];
    for (int i = 0; i < count - 1; i++) {
      final double cut = (bottoms[i] + tops[i + 1]) / 2;
      bottoms[i] = cut;
      tops[i + 1] = cut;
    }
    tops[0] += edgeInset;
    bottoms[count - 1] -= edgeInset;
    if (bottoms[count - 1] <= tops[0]) return Path();
    final List<double> lefts = <double>[
      for (int i = 0; i < count; i++)
        lines[i].left - (i == 0 ? 0 : horizontalPad),
    ];
    final List<double> rights = <double>[
      for (int i = 0; i < count; i++)
        lines[i].right + (i == count - 1 ? 0 : horizontalPad),
    ];
    final List<Offset> points = <Offset>[
      Offset(lefts[0], tops[0]),
      Offset(rights[0], tops[0]),
    ];
    for (int i = 0; i < count; i++) {
      if (i > 0 && (rights[i] - rights[i - 1]).abs() > 0.01) {
        points.add(Offset(rights[i], tops[i]));
      }
      points.add(Offset(rights[i], bottoms[i]));
    }
    final int bottomRight = points.length - 1;
    points.add(Offset(lefts[count - 1], bottoms[count - 1]));
    final int bottomLeft = points.length - 1;
    points.add(Offset(lefts[count - 1], tops[count - 1]));
    for (int i = count - 2; i >= 0; i--) {
      if ((lefts[i] - lefts[i + 1]).abs() > 0.01) {
        points.add(Offset(lefts[i], tops[i + 1]));
      }
      points.add(Offset(lefts[i], tops[i]));
    }
    points.removeLast();
    if (points.length < 3) return Path();
    return _roundedOutline(
      points,
      <int>{0, 1, bottomRight, bottomLeft},
      cornerRadius,
    );
  }

  static Path _roundedOutline(
    List<Offset> points,
    Set<int> rounded,
    double radius,
  ) {
    final int count = points.length;
    final Path path = Path();
    for (int i = 0; i < count; i++) {
      final Offset current = points[i];
      final Offset previous = points[(i - 1 + count) % count];
      final Offset next = points[(i + 1) % count];
      if (rounded.contains(i)) {
        final Offset incoming = previous - current;
        final Offset outgoing = next - current;
        final double incomingLength = incoming.distance;
        final double outgoingLength = outgoing.distance;
        if (incomingLength > 0.01 && outgoingLength > 0.01) {
          final double corner =
              math.min(radius, math.min(incomingLength, outgoingLength) / 2);
          final Offset start = current + incoming / incomingLength * corner;
          final Offset end = current + outgoing / outgoingLength * corner;
          if (i == 0) {
            path.moveTo(start.dx, start.dy);
          } else {
            path.lineTo(start.dx, start.dy);
          }
          path.quadraticBezierTo(current.dx, current.dy, end.dx, end.dy);
          continue;
        }
      }
      if (i == 0) {
        path.moveTo(current.dx, current.dy);
      } else {
        path.lineTo(current.dx, current.dy);
      }
    }
    path.close();
    return path;
  }

  @override
  bool shouldRepaint(covariant SegmentBackgroundPainter old) =>
      old.flow != flow ||
      !setEquals(old.selected, selected) ||
      old.pressedId != pressedId ||
      old.hoveredId != hoveredId ||
      old.playbackId != playbackId ||
      old.playbackColor != playbackColor ||
      old.selectionColor != selectionColor ||
      old.pressColor != pressColor ||
      old.hoverColor != hoverColor ||
      old.errorColor != errorColor ||
      old.warningColor != warningColor ||
      old.progressColor != progressColor;
}

final class _ReaderAnchor {
  const _ReaderAnchor(this.segmentId, this.offset);

  final String segmentId;
  final double offset;
}
