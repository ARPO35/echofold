/// 实时阅读流：连续排版、段内背景与段级交互。
///
/// - 同一流内相邻正文段以单个空格分隔拼接；可见层级、折叠状态、未恢复 GAP
///   与原文显式断行处开新流。GAP 单独居中一行。
/// - 段背景按文字盒子绘制：同段跨行可分成相邻圆角块，不同段之间始终留有间隔；
///   失败段改用主题相关的黄/红背景与语义提示，不再插入感叹号符号。
/// - 手指按下/滑动与鼠标悬停即时显示背景；单击选中并弹出底部悬浮胶囊
///   （复制/编辑/播放/更多/取消选择），更多才打开原下方抽屉且不重复常用动作。
/// - 长按进入多选并支持拖选；拖动始终把区间设为 anchor 初始状态的相反值，
///   缩回时按手势开始快照还原离开区间的项。
/// - 播放光标随 [TranscriptReader.playbackPositionMs] 移动，可拖动近似 seek。
/// - 空内容始终跟随底部，不出现“回到最新”。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import 'segment_actions.dart';
import 'segment_labels.dart';
import 'spring_fold.dart';
import 'transcript_flow.dart';

/// 阅读区。
class TranscriptReader extends StatefulWidget {
  const TranscriptReader({
    super.key,
    required this.controller,
    this.active = true,
    this.playbackPositionMs,
    this.onSeekPlayback,
    this.onPlaySegment,
  });

  final contract.TranscriptReaderController controller;

  /// 是否为当前可见页面；false 时新内容立即完整，切回可见时不补播。
  final bool active;

  /// 当前播放位置（原录音绝对毫秒）；非 null 时显示可见播放光标。
  final int? playbackPositionMs;

  /// 拖动播放光标时回调原媒体毫秒；为空时光标只读。
  final ValueChanged<int>? onSeekPlayback;

  /// 胶囊“播放”动作；为空时回退到 [contract.EchoAppController.playSegment]。
  final ValueChanged<contract.SegmentView>? onPlaySegment;

  @override
  State<TranscriptReader> createState() => _TranscriptReaderState();
}

class _TranscriptReaderState extends State<TranscriptReader> {
  final ScrollController _scroll = ScrollController();
  final GlobalKey _viewportKey = GlobalKey();
  final Map<String, GlobalKey> _flowKeys = <String, GlobalKey>{};
  final Map<String, GlobalKey> _gapKeys = <String, GlobalKey>{};

  /// 播放光标在阅读区的矩形（视口坐标）；为空表示不可见。
  final ValueNotifier<Rect?> _cursorRect = ValueNotifier<Rect?>(null);

  List<TranscriptFlow> _flows = const <TranscriptFlow>[];
  Map<String, TranscriptFlow> _flowOfSegment = const <String, TranscriptFlow>{};
  contract.TranscriptUiState _last = const contract.TranscriptUiState.empty();
  EchoMotion _motion = EchoMotion.standard;
  bool _userScrolling = false;
  bool _disposed = false;

  /// 折叠/文字变化后的补偿锚点；在布局高度逐帧变化时持续使用。
  _ReaderAnchor? _pendingAnchor;
  bool _anchorRestoreScheduled = false;

  // ---- 段选中/多选 ----
  Set<String> _selectedIds = <String>{};
  String? _primaryId;
  bool _multiSelect = false;
  bool _capsuleSuspended = false;
  String? _dragAnchorId;
  Set<String> _dragSnapshot = <String>{};
  bool _dragTargetSelected = true;

  // ---- 即时背景 ----
  /// 唯一处于接触中的指针；多指同时按下时只跟踪最先接触的那一个。
  int? _activePointerId;
  String? _pressedId;
  String? _hoverId;

  // ---- 播放光标 ----
  int? _dragMs;
  bool _seeking = false;
  bool _cursorRefreshScheduled = false;
  bool _followFixScheduled = false;

  contract.TranscriptReaderController get _controller => widget.controller;

  contract.EchoAppController? get _appController {
    final contract.TranscriptReaderController controller = _controller;
    return controller is contract.EchoAppController ? controller : null;
  }

  bool get _followBottom => _last.mode == contract.ReadingMode.followBottom;

  /// 是否有可阅读内容；空内容不进入自由阅读，也不显示“回到最新”。
  bool get _hasContent =>
      _last.segments.isNotEmpty || (_last.livePartialText?.isNotEmpty ?? false);

  int? get _cursorMs => _dragMs ?? widget.playbackPositionMs;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_handleControllerChanged);
    _last = _controller.transcript;
    _setFlows(_last.segments);
    _scroll.addListener(_scheduleCursorRefresh);
    _scheduleCursorRefresh();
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
    if (oldWidget.playbackPositionMs != widget.playbackPositionMs &&
        !_seeking) {
      _dragMs = null;
      if (widget.playbackPositionMs == null) {
        _capsuleSuspended = false;
      }
    }
    if (oldWidget.playbackPositionMs != widget.playbackPositionMs ||
        oldWidget.active != widget.active) {
      _scheduleCursorRefresh();
    }
    if (oldWidget.active && !widget.active) {
      // 离开活动页后不再保留任何即时反馈；接触中的指针也不再跟踪，
      // 避免隐藏页继续响应残留的移动或抬起。
      _activePointerId = null;
      _pressedId = null;
      _hoverId = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _scroll.removeListener(_scheduleCursorRefresh);
    _controller.removeListener(_handleControllerChanged);
    _scroll.dispose();
    _cursorRect.dispose();
    super.dispose();
  }

  void _resetSession() {
    _flowKeys.clear();
    _gapKeys.clear();
    _flows = const <TranscriptFlow>[];
    _flowOfSegment = const <String, TranscriptFlow>{};
  }

  void _handleControllerChanged() {
    if (_disposed) {
      return;
    }
    final contract.TranscriptUiState next = _controller.transcript;
    final bool sessionChanged = next.sessionId != _last.sessionId;
    final bool segmentsChanged = !_sameSegments(_last.segments, next.segments);
    final bool contentChanged =
        sessionChanged ||
        segmentsChanged ||
        next.livePartialText != _last.livePartialText;
    final _ReaderAnchor? anchor = segmentsChanged && !sessionChanged
        ? _captureAnchor()
        : null;
    if (sessionChanged) {
      _resetSession();
      _resetSelection();
      _pendingAnchor = null;
      _dragMs = null;
      _seeking = false;
    } else if (segmentsChanged) {
      _pendingAnchor = anchor;
      _pruneSelection(next.segments);
    }
    _last = next;
    if (contentChanged) {
      // 文字或会话变化后旧盒体位置不再可信；空白/内容改变都必须清掉悬停残影。
      _hoverId = null;
      if (_pressedId != null && _viewById(_pressedId!) == null) {
        _pressedId = null;
      }
    }
    if (sessionChanged || segmentsChanged) {
      _setFlows(next.segments);
    }
    final bool empty =
        next.segments.isEmpty && !(next.livePartialText?.isNotEmpty ?? false);
    if (empty) {
      if (_selectedIds.isNotEmpty || _multiSelect) {
        _resetSelection();
      }
      _dragMs = null;
      _seeking = false;
      _ensureFollowWhenEmpty();
    }
    _scheduleCursorRefresh();
    if (!mounted) {
      return;
    }
    setState(() {});
    if (!contentChanged) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) {
        return;
      }
      if (_followBottom) {
        _scrollToBottom();
        return;
      }
      if (anchor != null) {
        _restoreAnchor(anchor);
      }
    });
  }

  /// 内容由有变空时强制回到底部跟随；延后一帧避免重入通知。
  void _ensureFollowWhenEmpty() {
    if (!_last.isFreeReading || _followFixScheduled) {
      return;
    }
    _followFixScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _followFixScheduled = false;
      if (!mounted || !_last.isFreeReading) {
        return;
      }
      final bool empty =
          _last.segments.isEmpty &&
          !(_last.livePartialText?.isNotEmpty ?? false);
      if (empty) {
        unawaited(_controller.setFreeReading(false));
      }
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
    if (setEquals(next, _selectedIds) && primary == _primaryId) {
      return;
    }
    _selectedIds = next;
    _primaryId = primary;
    if (_selectedIds.isEmpty) {
      _multiSelect = false;
    }
  }

  void _resetSelection() {
    _selectedIds = <String>{};
    _primaryId = null;
    _multiSelect = false;
    _capsuleSuspended = false;
    _dragAnchorId = null;
    _dragSnapshot = <String>{};
    _pressedId = null;
    _hoverId = null;
  }

  bool _sameSegments(
    List<contract.SegmentView> previous,
    List<contract.SegmentView> next,
  ) {
    if (identical(previous, next)) {
      return true;
    }
    if (previous.length != next.length) {
      return false;
    }
    for (int index = 0; index < previous.length; index++) {
      final contract.SegmentView before = previous[index];
      final contract.SegmentView after = next[index];
      if (before.segment.id != after.segment.id ||
          before.visibleText != after.visibleText ||
          before.visibleLayer != after.visibleLayer ||
          before.isFolded != after.isFolded ||
          before.manualExpanded != after.manualExpanded ||
          before.processingFailed != after.processingFailed ||
          before.rerecognizing != after.rerecognizing ||
          before.rerecognitionFailure?.code !=
              after.rerecognitionFailure?.code ||
          before.rerecognitionFailure?.message !=
              after.rerecognitionFailure?.message) {
        return false;
      }
    }
    return true;
  }

  void _setFlows(List<contract.SegmentView> segments) {
    final List<TranscriptFlow> flows = groupTranscriptFlows(segments);
    final Map<String, TranscriptFlow> bySegment = <String, TranscriptFlow>{};
    for (final TranscriptFlow flow in flows) {
      for (final contract.SegmentView segment in flow.segments) {
        bySegment[segment.segment.id] = flow;
      }
    }
    _flows = flows;
    _flowOfSegment = bySegment;
    final Set<String> alive = <String>{
      for (final TranscriptFlow flow in flows) flow.id,
    };
    _flowKeys.removeWhere((String key, _) => !alive.contains(key));
    _gapKeys.removeWhere((String key, _) => !alive.contains(key));
  }

  RenderBox? _viewportBox() {
    final RenderObject? object = _viewportKey.currentContext
        ?.findRenderObject();
    return object is RenderBox && object.attached ? object : null;
  }

  RenderParagraph? _paragraphOf(String flowId) {
    final RenderObject? object = _flowKeys[flowId]?.currentContext
        ?.findRenderObject();
    return object is RenderParagraph ? object : null;
  }

  GlobalKey _flowKey(String id) =>
      _flowKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'flow-$id'));

  GlobalKey _gapKey(String id) =>
      _gapKeys.putIfAbsent(id, () => GlobalKey(debugLabel: 'gap-$id'));

  void _scrollToBottom() {
    if (!_scroll.hasClients) {
      return;
    }
    final ScrollPosition position = _scroll.position;
    if (!position.hasContentDimensions) {
      return;
    }
    final double target = position.maxScrollExtent;
    if ((position.pixels - target).abs() < 0.5) {
      return;
    }
    final EchoMotion motion = _motion;
    if (motion.reduceMotion) {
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
    if (viewport == null || _flows.isEmpty) {
      return null;
    }
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderObject? object = _gapKeys[flow.id]?.currentContext
            ?.findRenderObject();
        if (object is! RenderBox || !object.attached) {
          continue;
        }
        final double top = object.localToGlobal(Offset.zero).dy;
        if (top + object.size.height > viewportTop + 0.5) {
          return _ReaderAnchor(flow.first.segment.id, viewportTop - top);
        }
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null || !paragraph.attached) {
        continue;
      }
      final double paragraphTop = paragraph.localToGlobal(Offset.zero).dy;
      if (paragraphTop + paragraph.size.height <= viewportTop + 0.5) {
        continue;
      }
      for (final contract.SegmentView segment in flow.segments) {
        final double top =
            paragraphTop +
            paragraph
                .getOffsetForCaret(
                  TextPosition(offset: flow.starts[segment.segment.id]!),
                  Rect.zero,
                )
                .dy;
        if (top > viewportTop + 0.5) {
          return _ReaderAnchor(segment.segment.id, viewportTop - top);
        }
      }
      final contract.SegmentView last = flow.segments.last;
      final double lastTop =
          paragraphTop +
          paragraph
              .getOffsetForCaret(
                TextPosition(offset: flow.starts[last.segment.id]!),
                Rect.zero,
              )
              .dy;
      return _ReaderAnchor(last.segment.id, viewportTop - lastTop);
    }
    return null;
  }

  void _restoreAnchor(_ReaderAnchor anchor) {
    final RenderBox? viewport = _viewportBox();
    if (!_scroll.hasClients || viewport == null) {
      return;
    }
    final TranscriptFlow? flow = _flowOfSegment[anchor.segmentId];
    if (flow == null) {
      return;
    }
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    double? top;
    if (flow.isGapMarker) {
      final RenderObject? object = _gapKeys[flow.id]?.currentContext
          ?.findRenderObject();
      if (object is RenderBox && object.attached) {
        top = object.localToGlobal(Offset.zero).dy;
      }
    } else {
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      final int? start = flow.starts[anchor.segmentId];
      if (paragraph != null && start != null && paragraph.attached) {
        top =
            paragraph.localToGlobal(Offset.zero).dy +
            paragraph
                .getOffsetForCaret(TextPosition(offset: start), Rect.zero)
                .dy;
      }
    }
    if (top == null) {
      return;
    }
    final double delta = (top + anchor.offset) - viewportTop;
    if (delta.abs() < 0.5) {
      return;
    }
    final ScrollPosition position = _scroll.position;
    final double target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() < 0.5) {
      return;
    }
    position.jumpTo(target);
  }

  void _handleFlowHeightChanged() {
    _scheduleCursorRefresh();
    final _ReaderAnchor? anchor = _pendingAnchor;
    if (anchor == null ||
        _anchorRestoreScheduled ||
        _userScrolling ||
        _followBottom) {
      return;
    }
    _anchorRestoreScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _anchorRestoreScheduled = false;
      if (!mounted || _userScrolling || _followBottom) {
        return;
      }
      final _ReaderAnchor? pending = _pendingAnchor;
      if (pending != null) {
        _restoreAnchor(pending);
      }
    });
  }

  void _enterFreeReading() {
    if (!_hasContent || _last.isFreeReading) {
      return;
    }
    unawaited(_controller.setFreeReading(true));
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) {
      return false;
    }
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
    _scheduleCursorRefresh();
    return false;
  }

  void _returnToLatest() {
    if (!_hasContent) {
      return;
    }
    if (_last.isFreeReading) {
      unawaited(_controller.setFreeReading(false));
    }
    if (!_scroll.hasClients) {
      return;
    }
    final ScrollPosition position = _scroll.position;
    if (!position.hasContentDimensions) {
      return;
    }
    final double target = position.maxScrollExtent;
    final EchoMotion motion = _motion;
    if (motion.reduceMotion || (position.pixels - target).abs() < 0.5) {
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

  /// 命中最近的阅读流；[maxVerticalGap] 限制离文字上下边界的距离。
  (TranscriptFlow, contract.SegmentView)? _hitAt(
    Offset global, {
    double maxVerticalGap = 2,
  }) {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) {
      return null;
    }
    final Offset point = viewport.globalToLocal(global);
    TranscriptFlow? best;
    double bestDistance = double.infinity;
    Offset? bestLocal;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderObject? object = _gapKeys[flow.id]?.currentContext
            ?.findRenderObject();
        if (object is! RenderBox || !object.attached) {
          continue;
        }
        final Offset topLeft = object.localToGlobal(
          Offset.zero,
          ancestor: viewport,
        );
        final Rect rect = topLeft & object.size;
        final double distance = point.dy < rect.top
            ? rect.top - point.dy
            : point.dy > rect.bottom
            ? point.dy - rect.bottom
            : 0;
        if (distance < bestDistance) {
          bestDistance = distance;
          best = flow;
          bestLocal = point - topLeft;
        }
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null || !paragraph.attached) {
        continue;
      }
      final Offset topLeft = paragraph.localToGlobal(
        Offset.zero,
        ancestor: viewport,
      );
      final Rect rect = topLeft & paragraph.size;
      final double distance = point.dy < rect.top
          ? rect.top - point.dy
          : point.dy > rect.bottom
          ? point.dy - rect.bottom
          : 0;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = flow;
        bestLocal = point - topLeft;
      }
    }
    if (best == null || bestDistance > maxVerticalGap) {
      return null;
    }
    if (best.isGapMarker) {
      return (best, best.first);
    }
    final RenderParagraph? paragraph = _paragraphOf(best.id);
    if (paragraph == null || bestLocal == null) {
      return null;
    }
    final TextPosition position = paragraph.getPositionForOffset(bestLocal);
    final String id = best.segmentIdAt(position.offset);
    for (final contract.SegmentView segment in best.segments) {
      if (segment.segment.id == id) {
        return (best, segment);
      }
    }
    return (best, best.first);
  }

  /// 精确文字盒命中：即时反馈、单击与长按起点必须落在真实字形区域内。
  ///
  /// 复用 [_hitAt] 的 nearest 逻辑会把行尾空白也判成命中，导致没有悬停仍显示
  /// 背景或误选；这里按 [RenderParagraph.getBoxesForSelection] 的盒体判断。
  /// GAP 则沿真实标记块矩形点击。
  (TranscriptFlow, contract.SegmentView)? _hitAtText(Offset global) {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) {
      return null;
    }
    final Offset point = viewport.globalToLocal(global);
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderObject? object = _gapKeys[flow.id]?.currentContext
            ?.findRenderObject();
        if (object is! RenderBox || !object.attached) {
          continue;
        }
        final Offset topLeft = object.localToGlobal(
          Offset.zero,
          ancestor: viewport,
        );
        if ((topLeft & object.size).contains(point)) {
          return (flow, flow.first);
        }
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null || !paragraph.attached) {
        continue;
      }
      final Offset topLeft = paragraph.localToGlobal(
        Offset.zero,
        ancestor: viewport,
      );
      final Offset local = point - topLeft;
      if (!(Offset.zero & paragraph.size).contains(local)) {
        continue;
      }
      final TextPosition position = paragraph.getPositionForOffset(local);
      final String id = flow.segmentIdAt(position.offset);
      contract.SegmentView? segment;
      for (final contract.SegmentView candidate in flow.segments) {
        if (candidate.segment.id == id) {
          segment = candidate;
          break;
        }
      }
      final int? start = flow.starts[id];
      final int length = segment?.visibleText.length ?? 0;
      if (segment == null || start == null || length <= 0) {
        continue;
      }
      final List<TextBox> boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + length),
        boxHeightStyle: ui.BoxHeightStyle.includeLineSpacingMiddle,
        boxWidthStyle: ui.BoxWidthStyle.tight,
      );
      for (final TextBox box in boxes) {
        if (box.toRect().inflate(0.5).contains(local)) {
          return (flow, segment);
        }
      }
    }
    return null;
  }

  contract.SegmentView? _viewById(String id) {
    for (final contract.SegmentView segment in _last.segments) {
      if (segment.segment.id == id) {
        return segment;
      }
    }
    return null;
  }

  List<String> get _selectableIds => <String>[
    for (final contract.SegmentView segment in _last.segments)
      if (segment.visibleText.isNotEmpty) segment.segment.id,
  ];

  void _selectSegment(String id) {
    if (_viewById(id) == null) {
      return;
    }
    if (_multiSelect) {
      setState(() {
        _capsuleSuspended = false;
        final Set<String> next = Set<String>.of(_selectedIds);
        if (next.remove(id)) {
          if (_primaryId == id) {
            _primaryId = next.isEmpty ? null : next.last;
          }
        } else {
          next.add(id);
          _primaryId = id;
        }
        _selectedIds = next;
        if (_selectedIds.isEmpty) {
          _multiSelect = false;
        }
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
    if (_selectedIds.isEmpty && !_multiSelect) {
      return;
    }
    setState(_resetSelection);
  }

  void _beginMultiSelect(String id) {
    if (_viewById(id) == null) {
      return;
    }
    final bool wasSelected = _selectedIds.contains(id);
    final Set<String> snapshot = Set<String>.of(_selectedIds)..add(id);
    setState(() {
      _multiSelect = true;
      _capsuleSuspended = false;
      _dragAnchorId = id;
      _dragSnapshot = snapshot;
      _dragTargetSelected = !wasSelected;
      _selectedIds = Set<String>.of(snapshot);
      _primaryId = id;
    });
  }

  void _applyRange(String currentId) {
    final List<String> ids = _selectableIds;
    final String? anchor = _dragAnchorId;
    if (anchor == null) {
      return;
    }
    final int anchorIndex = ids.indexOf(anchor);
    final int currentIndex = ids.indexOf(currentId);
    if (anchorIndex < 0 || currentIndex < 0) {
      return;
    }
    final int low = math.min(anchorIndex, currentIndex);
    final int high = math.max(anchorIndex, currentIndex);
    final Set<String> next = Set<String>.of(_dragSnapshot);
    for (int index = low; index <= high; index++) {
      if (_dragTargetSelected) {
        next.add(ids[index]);
      } else {
        next.remove(ids[index]);
      }
    }
    if (setEquals(next, _selectedIds) && currentId == _primaryId) {
      return;
    }
    setState(() {
      _selectedIds = next;
      _primaryId = currentId;
    });
  }

  void _handleTapUp(TapUpDetails details) {
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAtText(
      details.globalPosition,
    );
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
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAtText(
      details.globalPosition,
    );
    if (hit == null) {
      return;
    }
    _beginMultiSelect(hit.$2.segment.id);
  }

  void _handleLongPressMove(LongPressMoveUpdateDetails details) {
    if (_dragAnchorId == null) {
      return;
    }
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAt(
      details.globalPosition,
      maxVerticalGap: double.infinity,
    );
    if (hit == null) {
      return;
    }
    _applyRange(hit.$2.segment.id);
  }

  void _handleLongPressEnd(LongPressEndDetails details) {
    if (_dragAnchorId == null) {
      return;
    }
    setState(() {
      _dragAnchorId = null;
      _dragSnapshot = <String>{};
    });
  }

  void _handleLongPressCancel() {
    if (_dragAnchorId == null) {
      return;
    }
    setState(() {
      _dragAnchorId = null;
      _dragSnapshot = <String>{};
    });
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointerId != null) {
      return;
    }
    _activePointerId = event.pointer;
    _setPressed(event.position);
    // 规范要求按下即停止自动回底：有内容时立即进入自由阅读，避免跟随抢占位置。
    _enterFreeReading();
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointerId || event.buttons == 0) {
      return;
    }
    _setPressed(event.position);
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointerId) {
      return;
    }
    _activePointerId = null;
    _clearPressed();
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _activePointerId) {
      return;
    }
    _activePointerId = null;
    _clearPressed();
  }

  void _setPressed(Offset global) {
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAtText(global);
    final String? id = hit?.$2.segment.id;
    if (id == _pressedId) {
      return;
    }
    setState(() => _pressedId = id);
  }

  void _clearPressed() {
    if (_pressedId == null) {
      return;
    }
    setState(() => _pressedId = null);
  }

  void _handleHover(PointerHoverEvent event) {
    // 只有真正的鼠标/笔悬停才产生持久悬停状态；触屏没有悬停。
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
    final (TranscriptFlow, contract.SegmentView)? hit = _hitAtText(event.position);
    final String? id = hit?.$2.segment.id;
    if (id == _hoverId) {
      return;
    }
    setState(() => _hoverId = id);
  }

  void _handleHoverExit(PointerExitEvent event) => _clearHover();

  void _clearHover() {
    if (_hoverId == null) {
      return;
    }
    setState(() => _hoverId = null);
  }

  KeyEventResult _handleFlowKey(TranscriptFlow flow, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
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

  /// 失败标记的语义描述；不再插入可见符号。
  String _failureSemantic(int? code) => switch (code) {
    0 => '处理失败',
    1 => '重新识别失败',
    2 => '正在重新识别',
    _ => '',
  };

  String _semanticLabel(TranscriptFlow flow) {
    final StringBuffer buffer = StringBuffer(flow.text);
    for (final contract.SegmentView segment in flow.segments) {
      final String description = _failureSemantic(
        flow.failures[segment.segment.id],
      );
      if (description.isEmpty) {
        continue;
      }
      buffer.write('，');
      buffer.write(description);
    }
    return buffer.toString();
  }

  List<InlineSpan> _spans(TranscriptFlow flow) {
    final List<InlineSpan> spans = <InlineSpan>[];
    for (int index = 0; index < flow.segments.length; index++) {
      final contract.SegmentView segment = flow.segments[index];
      if (index > 0) {
        // 与 TranscriptFlow.text 的分隔空格保持一致。
        spans.add(const TextSpan(text: ' '));
      }
      spans.add(TextSpan(text: segment.visibleText));
    }
    return spans;
  }

  Widget _buildFlow(BuildContext context, TranscriptFlow flow) {
    final ThemeData theme = Theme.of(context);
    if (flow.isGapMarker) {
      return _buildGap(context, flow);
    }
    final Widget text = KeyedSubtree(
      key: _flowKey(flow.id),
      child: Text.rich(
        TextSpan(children: _spans(flow)),
        key: ValueKey<String>('reading-flow-text-${flow.id}'),
        style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
      ),
    );
    final Widget painted = CustomPaint(
      key: ValueKey<String>('reading-flow-bg-${flow.id}'),
      painter: SegmentBackgroundPainter(
        paragraphKey: _flowKey(flow.id),
        flow: flow,
        selected: _selectedIds,
        pressedId: _pressedId,
        hoveredId: _hoverId,
        selectionColor: theme.colorScheme.primaryContainer.withValues(
          alpha: 0.62,
        ),
        pressColor: theme.colorScheme.onSurface.withValues(alpha: 0.10),
        hoverColor: theme.colorScheme.onSurface.withValues(alpha: 0.06),
        errorColor: theme.colorScheme.error,
        warningColor: theme.colorScheme.tertiary,
        progressColor: theme.colorScheme.secondaryContainer,
      ),
      child: text,
    );
    final bool selected = _selectedIds.contains(flow.first.segment.id);
    return Padding(
      key: ValueKey<String>('reading-flow-${flow.id}'),
      padding: const EdgeInsets.only(top: 6),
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
            child: SpringFold(
              motion: _motion,
              onHeightChanged: _handleFlowHeightChanged,
              child: painted,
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
        key: _gapKey(flow.id),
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
    final String? startMs = state.livePartialStartMs?.toString();
    final String range = startMs != null && state.livePartialEndMs != null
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

  static const double _controlSize = 48;
  static const double _capsuleHorizontalPadding = 4;
  static const double _capsuleVerticalPadding = 2;
  static const double _capsuleBottom = 12;
  static const double _backButtonMargin = 16;

  /// 胶囊实际占用宽度：每个图标按钮固定 48px，加上左右 4px 内边距。
  /// 回底按钮与胶囊是否冲突用它和 [LayoutBuilder] 的真实宽度判断。
  double _capsuleWidth(contract.SegmentView segment) {
    final contract.EchoAppController? app = _appController;
    int buttons = 3; // 复制、播放、取消选择
    if (app != null) {
      buttons++; // 更多
      if (!segment.isGap) {
        buttons++; // 编辑
      }
    }
    return buttons * _controlSize + _capsuleHorizontalPadding * 2;
  }

  Widget _capsuleButton(
    String key,
    String label,
    IconData icon,
    FutureOr<void> Function() action,
  ) {
    return IconButton(
      key: ValueKey<String>(key),
      tooltip: label,
      icon: Icon(icon),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(
        width: _controlSize,
        height: _controlSize,
      ),
      onPressed: () => unawaited(
        Future<void>.sync(() async {
          await action();
        }),
      ),
    );
  }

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
                () async => editSegmentText(
                  context,
                  segment: segment,
                  controller: app,
                ),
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

  void _playSegment(contract.SegmentView segment) {
    if (!_capsuleSuspended) {
      setState(() => _capsuleSuspended = true);
    }
    final ValueChanged<contract.SegmentView>? callback = widget.onPlaySegment;
    if (callback != null) {
      callback(segment);
      return;
    }
    final contract.EchoAppController? app = _appController;
    if (app != null) {
      unawaited(app.playSegment(segment.segment.id));
    }
  }

  Future<void> _copySelection() async {
    final contract.EchoAppController? app = _appController;
    final List<contract.SegmentView> selected = <contract.SegmentView>[
      for (final contract.SegmentView segment in _last.segments)
        if (_selectedIds.contains(segment.segment.id)) segment,
    ];
    if (selected.isEmpty) {
      return;
    }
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
    if (!mounted) {
      return;
    }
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

  // ---- 播放光标 ----

  void _scheduleCursorRefresh() {
    if (!mounted || _cursorRefreshScheduled) {
      return;
    }
    _cursorRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      _cursorRefreshScheduled = false;
      if (!mounted) {
        return;
      }
      _updateCursorRect();
    });
  }

  void _updateCursorRect() {
    final Rect? next = _computeCursorRect();
    if (next == _cursorRect.value) {
      return;
    }
    _cursorRect.value = next;
  }

  Rect? _computeCursorRect() {
    final int? ms = _cursorMs;
    if (ms == null) {
      return null;
    }
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) {
      return null;
    }
    contract.SegmentView? best;
    TranscriptFlow? bestFlow;
    double bestDistance = double.infinity;
    double bestRatio = 0;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        continue;
      }
      for (final contract.SegmentView segment in flow.segments) {
        final int start = segment.segment.capturedStartMs;
        final int end = segment.segment.capturedEndMs;
        final double distance = ms < start
            ? (start - ms).toDouble()
            : ms > end
            ? (ms - end).toDouble()
            : 0;
        if (distance < bestDistance) {
          bestDistance = distance;
          best = segment;
          bestFlow = flow;
          final int span = math.max(1, end - start);
          bestRatio = ((ms - start) / span).clamp(0.0, 1.0);
        }
      }
    }
    if (best == null || bestFlow == null) {
      return null;
    }
    final RenderParagraph? paragraph = _paragraphOf(bestFlow.id);
    final int? startOffset = bestFlow.starts[best.segment.id];
    if (paragraph == null || !paragraph.attached || startOffset == null) {
      return null;
    }
    final int length = best.visibleText.length;
    final int localOffset = (length * bestRatio)
        .round()
        .clamp(0, length)
        .toInt();
    final Offset caret = paragraph.getOffsetForCaret(
      TextPosition(offset: startOffset + localOffset),
      Rect.zero,
    );
    double height = paragraph.getFullHeightForCaret(
      TextPosition(offset: startOffset + localOffset),
    );
    if (height <= 0) {
      height = 20;
    }
    final Offset topLeft = paragraph.localToGlobal(caret, ancestor: viewport);
    return Rect.fromLTWH(topLeft.dx, topLeft.dy, 2, height);
  }

  Future<void> _seekToGlobal(Offset global) async {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null) {
      return;
    }
    final Offset point = viewport.globalToLocal(global);
    TranscriptFlow? best;
    double bestDistance = double.infinity;
    Offset? bestLocal;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        continue;
      }
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      if (paragraph == null || !paragraph.attached) {
        continue;
      }
      final Offset topLeft = paragraph.localToGlobal(
        Offset.zero,
        ancestor: viewport,
      );
      final Rect rect = topLeft & paragraph.size;
      final double distance = point.dy < rect.top
          ? rect.top - point.dy
          : point.dy > rect.bottom
          ? point.dy - rect.bottom
          : 0;
      if (distance < bestDistance) {
        bestDistance = distance;
        best = flow;
        bestLocal = point - topLeft;
      }
    }
    if (best == null || bestLocal == null) {
      return;
    }
    final RenderParagraph? paragraph = _paragraphOf(best.id);
    if (paragraph == null) {
      return;
    }
    final TextPosition position = paragraph.getPositionForOffset(bestLocal);
    final String id = best.segmentIdAt(position.offset);
    final contract.SegmentView? segment = _viewById(id);
    if (segment == null) {
      return;
    }
    final int startOffset = best.starts[id] ?? 0;
    final int length = math.max(1, segment.visibleText.length);
    final double ratio = ((position.offset - startOffset) / length).clamp(
      0.0,
      1.0,
    );
    final int start = segment.segment.capturedStartMs;
    final int end = segment.segment.capturedEndMs;
    final int ms = start + ((end - start) * ratio).round();
    if (ms == _dragMs) {
      return;
    }
    _dragMs = ms;
    _scheduleCursorRefresh();
    widget.onSeekPlayback?.call(ms);
  }

  void _endCursorSeek() {
    if (!_seeking) {
      return;
    }
    // 保留最后一次 seek 位置，等父级 playbackPositionMs 更新后再接管，
    // 避免松手瞬间回跳；播放已停止（位置为空）时隐藏光标。
    _seeking = false;
    if (widget.playbackPositionMs == null) {
      _dragMs = null;
    }
    _scheduleCursorRefresh();
  }

  @override
  Widget build(BuildContext context) {
    final contract.TranscriptUiState state = _last;
    final ThemeData theme = Theme.of(context);
    final EchoMotion motion = _motion;
    final bool hasPartial =
        state.livePartialText != null && state.livePartialText!.isNotEmpty;
    final bool playbackActive = widget.playbackPositionMs != null;
    final bool showBackToLatest =
        state.isFreeReading && _hasContent && !playbackActive;
    final contract.SegmentView? primary =
        _primaryId == null || (playbackActive && _capsuleSuspended)
        ? null
        : _viewById(_primaryId!);

    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Listener(
            onPointerDown: _handlePointerDown,
            onPointerMove: _handlePointerMove,
            onPointerUp: _handlePointerUp,
            onPointerCancel: _handlePointerCancel,
            child: MouseRegion(
              onHover: _handleHover,
              onExit: _handleHoverExit,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTapUp: _handleTapUp,
                onLongPressStart: _handleLongPressStart,
                onLongPressMoveUpdate: _handleLongPressMove,
                onLongPressEnd: _handleLongPressEnd,
                onLongPressCancel: _handleLongPressCancel,
                child: NotificationListener<ScrollNotification>(
                  onNotification: _handleScrollNotification,
                  child: Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      key: _viewportKey,
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                      itemCount: _flows.length + (hasPartial ? 1 : 0),
                      itemBuilder: (BuildContext context, int index) {
                        if (index < _flows.length) {
                          return _buildFlow(context, _flows[index]);
                        }
                        return _buildPartial(context, state);
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        ValueListenableBuilder<Rect?>(
          valueListenable: _cursorRect,
          builder: (BuildContext context, Rect? rect, Widget? _) {
            if (rect == null) {
              return const Positioned(
                left: 0,
                top: 0,
                width: 0,
                height: 0,
                child: SizedBox.shrink(),
              );
            }
            final Widget handle = SizedBox(
              key: const ValueKey<String>('reading-playback-cursor'),
              width: 20,
              height: rect.height,
              child: CustomPaint(
                painter: _PlaybackCursorPainter(
                  color: theme.colorScheme.primary,
                ),
              ),
            );
            return Positioned(
              left: rect.left - 9,
              top: rect.top,
              width: 20,
              height: rect.height,
              child: widget.onSeekPlayback == null
                  ? IgnorePointer(child: handle)
                  : GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (DragStartDetails details) {
                        _seeking = true;
                        unawaited(_seekToGlobal(details.globalPosition));
                      },
                      onPanUpdate: (DragUpdateDetails details) =>
                          unawaited(_seekToGlobal(details.globalPosition)),
                      onPanEnd: (DragEndDetails _) => _endCursorSeek(),
                      onPanCancel: _endCursorSeek,
                      child: handle,
                    ),
            );
          },
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: SafeArea(
            top: false,
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                final double width = constraints.maxWidth;
                final double capsuleWidth = primary == null
                    ? 0
                    : _capsuleWidth(primary);
                final double capsuleRight = width / 2 + capsuleWidth / 2;
                final double backLeft =
                    width - _backButtonMargin - _controlSize;
                final bool conflict =
                    primary != null &&
                    showBackToLatest &&
                    capsuleRight + 8 > backLeft;
                final double capsuleHeight =
                    _controlSize + _capsuleVerticalPadding * 2;
                final double backBottom = conflict
                    ? _capsuleBottom + capsuleHeight + 8
                    : _capsuleBottom;
                final double overlayHeight =
                    _capsuleBottom +
                    capsuleHeight +
                    (conflict ? 8 + _controlSize : 0);
                return SizedBox(
                  height: overlayHeight,
                  width: width,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      // 选段胶囊固定在底部 12，不因回底按钮出现而移动。
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: _capsuleBottom,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: <Widget>[
                            AnimatedSwitcher(
                              duration: motion.fade,
                              switchInCurve: motion.fadeCurve,
                              switchOutCurve: motion.fadeCurve,
                              transitionBuilder: (
                                Widget child,
                                Animation<double> animation,
                              ) => _CapsuleSwitcherTransition(
                                animation: animation,
                                reduceMotion: motion.reduceMotion,
                                child: child,
                              ),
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
                      // 回底默认右下同层；与胶囊实际冲突时上移到胶囊上边 +8。
                      if (showBackToLatest)
                        AnimatedPositioned(
                          duration: motion.base,
                          curve: motion.geometryCurve,
                          right: _backButtonMargin,
                          bottom: backBottom,
                          child: IconButton.filledTonal(
                            key: const ValueKey<String>(
                              'reading-back-to-latest',
                            ),
                            tooltip: '回到最新',
                            onPressed: _returnToLatest,
                            icon: const Icon(Icons.vertical_align_bottom),
                            padding: EdgeInsets.zero,
                            style: IconButton.styleFrom(
                              shape: const CircleBorder(),
                            ),
                            constraints: const BoxConstraints.tightFor(
                              width: _controlSize,
                              height: _controlSize,
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 胶囊出现/退出的淡入与轻缩放：退出阶段立即停止命中与语义，避免点击到
/// 已在淡出的旧胶囊；减少动态效果时只做即时切换。
final class _CapsuleSwitcherTransition extends StatelessWidget {
  const _CapsuleSwitcherTransition({
    required this.animation,
    required this.reduceMotion,
    required this.child,
  });

  final Animation<double> animation;
  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (BuildContext context, Widget? child) {
        final AnimationStatus status = animation.status;
        final bool outgoing =
            status == AnimationStatus.reverse ||
            status == AnimationStatus.dismissed;
        final double t = animation.value.clamp(0.0, 1.0);
        final Widget content = reduceMotion
            ? child!
            : Opacity(
                opacity: t,
                child: Transform.scale(
                  scale: 0.97 + 0.03 * t,
                  alignment: Alignment.bottomCenter,
                  child: child,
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

/// 段背景绘制器：按每段在段落里的文字盒子画圆角半透明背景。
///
/// 公开字段仅用于测试检查选中/悬停状态，不改变绘制语义。
final class SegmentBackgroundPainter extends CustomPainter {
  SegmentBackgroundPainter({
    required this.paragraphKey,
    required this.flow,
    required this.selected,
    required this.pressedId,
    required this.hoveredId,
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
  final Color selectionColor;
  final Color pressColor;
  final Color hoverColor;
  final Color errorColor;
  final Color warningColor;
  final Color progressColor;

  @override
  void paint(Canvas canvas, Size size) {
    final RenderObject? object = paragraphKey.currentContext
        ?.findRenderObject();
    if (object is! RenderParagraph || !object.attached) {
      return;
    }
    final Paint fillPaint = Paint()..style = PaintingStyle.fill;
    for (final contract.SegmentView segment in flow.segments) {
      final int? start = flow.starts[segment.segment.id];
      final int length = segment.visibleText.length;
      if (start == null || length <= 0) {
        continue;
      }
      final bool isSelected = selected.contains(segment.segment.id);
      final bool isPressed = !isSelected && pressedId == segment.segment.id;
      final bool isHovered =
          !isSelected && !isPressed && hoveredId == segment.segment.id;
      final int? failure = flow.failures[segment.segment.id];
      Color? statusFill;
      if (failure == 0) {
        // 处理失败：主题错误红做底色，不再描边。
        statusFill = errorColor.withValues(alpha: 0.24);
      } else if (failure == 1) {
        // 重新识别失败：可重试警告色。
        statusFill = warningColor.withValues(alpha: 0.22);
      } else if (failure == 2) {
        // 重新识别中：中性进度色，不当作失败。
        statusFill = progressColor.withValues(alpha: 0.30);
      }
      final Color? feedbackFill = isPressed
          ? pressColor
          : isHovered
          ? hoverColor
          : null;
      if (statusFill == null && feedbackFill == null && !isSelected) {
        // 普通 idle 不绘制任何背景。
        continue;
      }
      final List<Rect> lines = _lineRects(object, start, length);
      if (lines.isEmpty) {
        continue;
      }
      final Path shape = _buildShape(lines);
      if (shape.getBounds().isEmpty) {
        continue;
      }
      if (statusFill != null) {
        fillPaint.color = statusFill;
        canvas.drawPath(shape, fillPaint);
      }
      if (feedbackFill != null) {
        fillPaint.color = feedbackFill;
        canvas.drawPath(shape, fillPaint);
      }
      if (isSelected) {
        // 选中色叠在状态底色之上：既有更明显的选择色，失败/处理中仍可辨别。
        fillPaint.color = selectionColor;
        canvas.drawPath(shape, fillPaint);
      }
    }
  }

  /// 同段按文字行取盒体，同一行的多个片段（双向文字等）合并为一个行矩形。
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
    if (raw.isEmpty) {
      return const <Rect>[];
    }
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
    return lines;
  }

  /// 只以文字行绘制圆角形；首尾上下留约 2px，同段相邻行在 x 有交叠时用
  /// 连接矩形补成连续填充，异段之间不接触。
  static Path _buildShape(List<Rect> lines) {
    const double edgeInset = 2;
    final Path path = Path();
    for (int index = 0; index < lines.length; index++) {
      final Rect line = lines[index];
      final double top = line.top + (index == 0 ? edgeInset : 0);
      final double bottom =
          line.bottom - (index == lines.length - 1 ? edgeInset : 0);
      if (line.width <= 0 || bottom <= top) {
        continue;
      }
      final Rect rect = Rect.fromLTRB(line.left, top, line.right, bottom);
      final Radius radius = Radius.circular(
        math.min(8, rect.height / 2),
      );
      path.addRRect(RRect.fromRectAndRadius(rect, radius));
    }
    for (int index = 1; index < lines.length; index++) {
      final Rect above = lines[index - 1];
      final Rect below = lines[index];
      final double left = math.max(above.left, below.left);
      final double right = math.min(above.right, below.right);
      if (right - left <= 0.5) {
        continue;
      }
      final double top = math.min(above.bottom, below.top);
      final double bottom = math.max(above.bottom, below.top);
      if (bottom - top <= 0.5) {
        continue;
      }
      path.addRect(Rect.fromLTRB(left, top, right, bottom));
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant SegmentBackgroundPainter oldDelegate) =>
      oldDelegate.flow != flow ||
      !setEquals(oldDelegate.selected, selected) ||
      oldDelegate.pressedId != pressedId ||
      oldDelegate.hoveredId != hoveredId ||
      oldDelegate.selectionColor != selectionColor ||
      oldDelegate.pressColor != pressColor ||
      oldDelegate.hoverColor != hoverColor ||
      oldDelegate.errorColor != errorColor ||
      oldDelegate.warningColor != warningColor ||
      oldDelegate.progressColor != progressColor;
}

/// 播放光标：竖线加顶部圆点，位置由外层 Positioned 决定。
final class _PlaybackCursorPainter extends CustomPainter {
  const _PlaybackCursorPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final double x = size.width / 2;
    final Paint line = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(x, 6), Offset(x, size.height - 1), line);
    final Paint dot = Paint()..color = color;
    canvas.drawCircle(Offset(x, 5), 4, dot);
  }

  @override
  bool shouldRepaint(covariant _PlaybackCursorPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// 阅读位置锚点：段 ID 与它到视口顶部的距离。
final class _ReaderAnchor {
  const _ReaderAnchor(this.segmentId, this.offset);

  final String segmentId;
  final double offset;
}
