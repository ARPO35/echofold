/// 实时阅读流：连续排版、字素渐显与逐层折叠。
///
/// - 同一流内相邻段直接拼接文字，不补空格也不加换行；说话人身份、可见层级、
///   折叠状态、未恢复 GAP 与原文显式断行处开新流。GAP 单独居中一行。
/// - Partial 是唯一可替换的尾部；FINAL 到达时从已显示的共同前缀接续，迟到身份
///   重排不改文字，因此不重播。
/// - 渐显由单个视口 Ticker 按 24ms/字素推进；未显示字素以透明样式保留最终几何
///   尺寸，跟随、锚点与滚动都不等动画完成。隐藏页、屏外、已恢复内容与减少动态
///   效果立即完整。
/// - 自由阅读下新内容不抢位置，用首个可见段的文字锚点补偿布局变化。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import 'segment_actions.dart';
import 'segment_labels.dart';
import 'spring_fold.dart';
import 'text_reveal.dart';
import 'transcript_flow.dart';

/// 阅读区。
class TranscriptReader extends StatefulWidget {
  const TranscriptReader({
    super.key,
    required this.controller,
    this.active = true,
  });

  final contract.TranscriptReaderController controller;

  /// 是否为当前可见页面；false 时新内容立即完整，切回可见时不补播。
  final bool active;

  @override
  State<TranscriptReader> createState() => _TranscriptReaderState();
}

class _TranscriptReaderState extends State<TranscriptReader>
    with SingleTickerProviderStateMixin {
  /// Partial 在渐显状态里的保留键；段 ID 不会是它。
  static const String _partialKey = 'live-partial';

  /// 透明占位样式：保留排版，但不显示文字。
  static const TextStyle _hidden = TextStyle(color: Color(0x00000000));

  final ScrollController _scroll = ScrollController();
  final GlobalKey _viewportKey = GlobalKey();
  final Map<String, GlobalKey> _flowKeys = <String, GlobalKey>{};
  final Map<String, GlobalKey> _gapKeys = <String, GlobalKey>{};
  final TranscriptReveal _reveal = TranscriptReveal();
  late final Ticker _ticker = createTicker(_tick);

  List<TranscriptFlow> _flows = const <TranscriptFlow>[];
  Map<String, TranscriptFlow> _flowOfSegment = const <String, TranscriptFlow>{};
  contract.TranscriptUiState _last = const contract.TranscriptUiState.empty();
  EchoMotion _motion = EchoMotion.standard;
  bool _tickerEnabled = true;
  bool _userScrolling = false;
  bool _synced = false;
  bool _disposed = false;

  /// 上一帧已显示的 Partial 前缀，用于 FINAL 接续。
  String _partialPrefix = '';
  int _revealedInRun = 0;
  _Hit? _doubleTapHit;
  _Hit? _longPressHit;

  /// 折叠/文字变化后的补偿锚点；在布局高度逐帧变化时持续使用。
  _ReaderAnchor? _pendingAnchor;
  bool _anchorRestoreScheduled = false;

  contract.TranscriptReaderController get _controller => widget.controller;

  bool get _followBottom => _last.mode == contract.ReadingMode.followBottom;

  bool get _tickerPermitted =>
      widget.active && _tickerEnabled && !_motion.reduceMotion;

  bool get _shouldAnimate => _tickerPermitted && _synced && _followBottom;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_handleControllerChanged);
    _last = _controller.transcript;
    _setFlows(_last.segments);
    _syncReveal(sessionChanged: true);
    _synced = true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _motion = EchoMotion.of(context);
    _tickerEnabled = TickerMode.valuesOf(context).enabled;
    if (!_tickerEnabled || _motion.reduceMotion) {
      _stopTicker();
      _reveal.revealAll();
      _syncPartialPrefix();
    }
  }

  @override
  void didUpdateWidget(TranscriptReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_handleControllerChanged);
      widget.controller.addListener(_handleControllerChanged);
      _resetSession();
      _synced = false;
      _handleControllerChanged();
    }
    if (oldWidget.active != widget.active) {
      // 离开页面时补齐未显示内容；回到页面时已存在内容立即完整，不补播。
      _stopTicker();
      _reveal.revealAll();
      _syncPartialPrefix();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _controller.removeListener(_handleControllerChanged);
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _ticker.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _resetSession() {
    _flowKeys.clear();
    _gapKeys.clear();
    _flows = const <TranscriptFlow>[];
    _flowOfSegment = const <String, TranscriptFlow>{};
    _reveal.reset();
    _partialPrefix = '';
  }

  void _handleControllerChanged() {
    if (_disposed) {
      return;
    }
    final contract.TranscriptUiState next = _controller.transcript;
    final bool sessionChanged = next.sessionId != _last.sessionId;
    final bool segmentsChanged = !_sameSegments(_last.segments, next.segments);
    final bool contentChanged = sessionChanged ||
        segmentsChanged ||
        next.livePartialText != _last.livePartialText;
    final _ReaderAnchor? anchor =
        segmentsChanged && !sessionChanged ? _captureAnchor() : null;
    if (sessionChanged) {
      _resetSession();
      _pendingAnchor = null;
    } else if (segmentsChanged) {
      _pendingAnchor = anchor;
    }
    _last = next;
    if (sessionChanged || segmentsChanged) {
      _setFlows(next.segments);
    }
    _syncReveal(sessionChanged: sessionChanged);
    _synced = true;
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
          !listEquals(before.speakerIds, after.speakerIds) ||
          !listEquals(before.speakerLabels, after.speakerLabels)) {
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
    final Set<String> alive = <String>{for (final TranscriptFlow flow in flows) flow.id};
    _flowKeys.removeWhere((String key, _) => !alive.contains(key));
    _gapKeys.removeWhere((String key, _) => !alive.contains(key));
  }

  void _syncReveal({required bool sessionChanged}) {
    final bool animateNew = _shouldAnimate && !sessionChanged;
    final List<RevealInput> inputs = <RevealInput>[];
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        continue;
      }
      for (final contract.SegmentView segment in flow.segments) {
        final String id = segment.segment.id;
        final String text = segment.visibleText;
        final bool known = _reveal.isKnown(id);
        final int inherit = !known &&
                _partialPrefix.isNotEmpty &&
                text.startsWith(_partialPrefix)
            ? _partialPrefix.characters.length
            : 0;
        inputs.add(RevealInput(
          id,
          text,
          inheritPrefix: inherit,
          animate: known ? (animateNew && _segmentOnScreen(id)) : animateNew,
        ));
      }
    }
    final String? partial = _last.livePartialText;
    final bool hasPartial = partial != null && partial.isNotEmpty;
    if (hasPartial) {
      inputs.add(RevealInput(_partialKey, partial, animate: animateNew));
    }
    _reveal.sync(inputs);
    _syncPartialPrefix();
    if (_reveal.hasPending && _tickerPermitted) {
      _startTicker();
    } else {
      _stopTicker();
    }
  }

  void _syncPartialPrefix() {
    final String? partial = _last.livePartialText;
    _partialPrefix = partial == null || partial.isEmpty
        ? ''
        : _reveal.shownText(_partialKey);
  }

  void _startTicker() {
    if (_ticker.isActive) {
      return;
    }
    _revealedInRun = 0;
    _ticker.start();
  }

  void _stopTicker() {
    if (_ticker.isActive) {
      _ticker.stop();
    }
  }

  void _tick(Duration elapsed) {
    if (_disposed || !mounted) {
      return;
    }
    final int stepUs = _reveal.step.inMicroseconds;
    final int target = elapsed.inMicroseconds ~/ stepUs + 1;
    if (target <= _revealedInRun) {
      return;
    }
    final int count = target - _revealedInRun;
    _revealedInRun = target;
    final bool changed = _reveal.advance(count);
    _syncPartialPrefix();
    if (!_reveal.hasPending) {
      _stopTicker();
    }
    if (changed) {
      setState(() {});
    }
  }

  /// 段当前是否在视口内；只用于判断“屏外更新立即完整”。
  bool _segmentOnScreen(String segmentId) {
    final TranscriptFlow? flow = _flowOfSegment[segmentId];
    final RenderBox? viewport = _viewportBox();
    if (flow == null || viewport == null || flow.isGapMarker) {
      return false;
    }
    final RenderParagraph? paragraph = _paragraphOf(flow.id);
    final int? start = flow.starts[segmentId];
    if (paragraph == null || start == null || !paragraph.attached) {
      return false;
    }
    final double top = paragraph.localToGlobal(Offset.zero).dy +
        paragraph.getOffsetForCaret(TextPosition(offset: start), Rect.zero).dy;
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    return top < viewportTop + viewport.size.height && top + 24 > viewportTop;
  }

  RenderBox? _viewportBox() {
    final RenderObject? object = _viewportKey.currentContext?.findRenderObject();
    return object is RenderBox && object.attached ? object : null;
  }

  RenderParagraph? _paragraphOf(String flowId) {
    final RenderObject? object =
        _flowKeys[flowId]?.currentContext?.findRenderObject();
    return object is RenderParagraph ? object : null;
  }

  GlobalKey _flowKey(String id) => _flowKeys.putIfAbsent(
        id,
        () => GlobalKey(debugLabel: 'flow-$id'),
      );

  GlobalKey _gapKey(String id) => _gapKeys.putIfAbsent(
        id,
        () => GlobalKey(debugLabel: 'gap-$id'),
      );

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
    unawaited(_scroll.animateTo(
      target,
      duration: motion.base,
      curve: motion.geometryCurve,
    ));
  }

  _ReaderAnchor? _captureAnchor() {
    final RenderBox? viewport = _viewportBox();
    if (viewport == null || _flows.isEmpty) {
      return null;
    }
    final double viewportTop = viewport.localToGlobal(Offset.zero).dy;
    for (final TranscriptFlow flow in _flows) {
      if (flow.isGapMarker) {
        final RenderObject? object =
            _gapKeys[flow.id]?.currentContext?.findRenderObject();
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
        final double top = paragraphTop +
            paragraph
                .getOffsetForCaret(
                    TextPosition(offset: flow.starts[segment.segment.id]!), Rect.zero)
                .dy;
        if (top > viewportTop + 0.5) {
          return _ReaderAnchor(segment.segment.id, viewportTop - top);
        }
      }
      final contract.SegmentView last = flow.segments.last;
      final double lastTop = paragraphTop +
          paragraph
              .getOffsetForCaret(
                  TextPosition(offset: flow.starts[last.segment.id]!), Rect.zero)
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
      final RenderObject? object =
          _gapKeys[flow.id]?.currentContext?.findRenderObject();
      if (object is RenderBox && object.attached) {
        top = object.localToGlobal(Offset.zero).dy;
      }
    } else {
      final RenderParagraph? paragraph = _paragraphOf(flow.id);
      final int? start = flow.starts[anchor.segmentId];
      if (paragraph != null && start != null && paragraph.attached) {
        top = paragraph.localToGlobal(Offset.zero).dy +
            paragraph.getOffsetForCaret(TextPosition(offset: start), Rect.zero).dy;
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
    final double target = (position.pixels + delta)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() < 0.5) {
      return;
    }
    position.jumpTo(target);
  }

  void _handleFlowHeightChanged() {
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
    if (_last.isFreeReading) {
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
      case ScrollUpdateNotification(dragDetails: final DragUpdateDetails? details)
          when details != null:
        _userScrolling = true;
        _pendingAnchor = null;
        _enterFreeReading();
      case ScrollEndNotification():
        final bool wasUserScrolling = _userScrolling;
        _userScrolling = false;
        if (wasUserScrolling &&
            _last.isFreeReading &&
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
    unawaited(_scroll.animateTo(
      target,
      duration: motion.base,
      curve: motion.geometryCurve,
    ));
  }

  TranscriptFlow? _flowById(String id) {
    for (final TranscriptFlow flow in _flows) {
      if (flow.id == id) {
        return flow;
      }
    }
    return null;
  }

  contract.SegmentView? _segmentAt(TranscriptFlow flow, Offset local) {
    final RenderParagraph? paragraph = _paragraphOf(flow.id);
    if (paragraph == null) {
      return null;
    }
    final TextPosition position = paragraph.getPositionForOffset(local);
    final String id = flow.segmentIdAt(position.offset);
    for (final contract.SegmentView segment in flow.segments) {
      if (segment.segment.id == id) {
        return segment;
      }
    }
    return null;
  }

  void _handleTapAt(TranscriptFlow flow, Offset local) {
    _tapSegment(_segmentAt(flow, local) ?? flow.first);
  }

  void _tapSegment(contract.SegmentView segment) {
    if (segment.isGap) {
      unawaited(showGapDetailsDialog(context, segment: segment));
      return;
    }
    // 层级推进由控制器决定：L3→L2→L1，已最详细时控制器自行忽略。
    final contract.TranscriptReaderController controller = _controller;
    if (controller is contract.EchoAppController) {
      unawaited(controller.expandSegment(segment.segment.id));
    }
  }

  Future<void> _handleDoubleTap() async {
    final _Hit? hit = _doubleTapHit;
    _doubleTapHit = null;
    if (hit == null) {
      return;
    }
    final TranscriptFlow? flow = _flowById(hit.flowId);
    if (flow == null) {
      return;
    }
    final contract.SegmentView segment = _segmentAt(flow, hit.local) ?? flow.first;
    if (segment.isGap) {
      await showGapDetailsDialog(context, segment: segment);
      return;
    }
    final contract.TranscriptReaderController controller = _controller;
    if (controller is! contract.EchoAppController) {
      return;
    }
    if (segment.isLocked) {
      await controller.toggleSegmentLock(segment.segment.id);
    }
    await controller.collapseSegment(segment.segment.id);
  }

  Future<void> _handleLongPress() async {
    final _Hit? hit = _longPressHit;
    _longPressHit = null;
    if (hit == null || !mounted) {
      return;
    }
    final TranscriptFlow? flow = _flowById(hit.flowId);
    if (flow == null) {
      return;
    }
    final contract.SegmentView segment = _segmentAt(flow, hit.local) ?? flow.first;
    final contract.TranscriptReaderController controller = _controller;
    if (controller is contract.EchoAppController) {
      await showAppSegmentActions(context, segment: segment, controller: controller);
      return;
    }
    if (controller is contract.LocalTranscriptActions) {
      await showLocalSegmentActions(context, segment: segment, controller: controller);
    }
  }

  List<InlineSpan> _spans(TranscriptFlow flow) {
    final List<InlineSpan> spans = <InlineSpan>[];
    for (final contract.SegmentView segment in flow.segments) {
      final String text = segment.visibleText;
      final String shown = _reveal.shownText(segment.segment.id);
      if (shown.isEmpty) {
        spans.add(TextSpan(text: text, style: _hidden));
        continue;
      }
      if (shown.length >= text.length) {
        spans.add(TextSpan(text: text));
        continue;
      }
      spans.add(TextSpan(text: shown));
      spans.add(TextSpan(text: text.substring(shown.length), style: _hidden));
    }
    return spans;
  }

  bool _showsSpeakerHeader(TranscriptFlow flow) {
    if (flow.isGapMarker || _controller is! contract.LocalTranscriptActions) {
      return false;
    }
    final contract.SegmentView segment = flow.first;
    return segment.speakerIds.isNotEmpty || segment.speakerLabels.isNotEmpty;
  }

  Widget _speakerHeader(TranscriptFlow flow) {
    final contract.LocalTranscriptActions controller =
        _controller as contract.LocalTranscriptActions;
    final contract.SegmentView segment = flow.first;
    final Map<String, String> speakers = controller.speakers;
    return Padding(
      padding: const EdgeInsets.only(top: 6, bottom: 2),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          for (final String id in segment.speakerIds)
            ActionChip(
              key: ValueKey<String>('reading-speaker-$id-${flow.id}'),
              label: Text(speakers[id] ?? id),
              tooltip: '说话人改名',
              onPressed: () => unawaited(showRenameSpeakerDialog(
                context,
                controller: controller,
                speakerId: id,
              )),
            ),
          for (final String label in segment.speakerLabels.where((String label) =>
              !segment.speakerIds
                  .any((String id) => (speakers[id] ?? id) == label)))
            Chip(label: Text(label)),
          if (segment.speakerLabels.length > 1) const Text('混合音频 · 无逐词归属'),
          if (segment.speakerManual) const Text('人工纠正'),
          IconButton(
            key: ValueKey<String>('reading-assign-${flow.id}'),
            tooltip: '纠正说话人',
            icon: const Icon(Icons.edit_outlined),
            onPressed: () => unawaited(showAssignSpeakerDialog(
              context,
              controller: controller,
              segment: segment,
            )),
          ),
        ],
      ),
    );
  }

  List<Widget> _statusRows(TranscriptFlow flow, ThemeData theme) {
    final List<Widget> rows = <Widget>[];
    final contract.TranscriptReaderController controller = _controller;
    for (final contract.SegmentView segment in flow.segments) {
      final String id = segment.segment.id;
      if (segment.rerecognizing) {
        rows.add(Padding(
          key: ValueKey<String>('reading-progress-$id'),
          padding: const EdgeInsets.only(top: 6),
          child: const LinearProgressIndicator(),
        ));
      }
      final contract.AppFailure? failure = segment.rerecognitionFailure;
      if (failure != null) {
        rows.add(Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            '重新识别失败：${failure.message}（${failure.code}）',
            key: ValueKey<String>('reading-rerecognition-failure-$id'),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.error),
          ),
        ));
      }
      if (segment.processingFailed && controller is contract.EchoAppController) {
        final contract.EchoAppController app = controller;
        rows.add(Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: <Widget>[
              Icon(Icons.error_outline,
                  size: 16, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text('处理失败，仍保留原始文字',
                    style: theme.textTheme.bodySmall),
              ),
              TextButton(
                key: ValueKey<String>('segment-retry-processing-$id'),
                onPressed: () => unawaited(app.retryProcessing(id)),
                child: const Text('重试'),
              ),
            ],
          ),
        ));
      }
    }
    return rows;
  }

  Widget _buildFlow(BuildContext context, TranscriptFlow flow) {
    final ThemeData theme = Theme.of(context);
    if (flow.isGapMarker) {
      return _buildGap(context, flow);
    }
    final contract.TranscriptReaderController controller = _controller;
    final bool foldable = controller is contract.EchoAppController;
    final Widget text = KeyedSubtree(
      key: _flowKey(flow.id),
      child: Text.rich(
        TextSpan(children: _spans(flow)),
        key: ValueKey<String>('reading-flow-text-${flow.id}'),
        style: theme.textTheme.bodyLarge?.copyWith(height: 1.5),
      ),
    );
    Widget hit = GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTapUp: (TapUpDetails details) => _handleTapAt(flow, details.localPosition),
      onDoubleTapDown: foldable
          ? (TapDownDetails details) =>
              _doubleTapHit = _Hit(flow.id, details.localPosition)
          : null,
      onDoubleTap: foldable ? () => unawaited(_handleDoubleTap()) : null,
      onLongPressStart: (LongPressStartDetails details) =>
          _longPressHit = _Hit(flow.id, details.localPosition),
      onLongPress: () => unawaited(_handleLongPress()),
      child: SpringFold(
        motion: _motion,
        onHeightChanged: _handleFlowHeightChanged,
        child: text,
      ),
    );
    if (foldable) {
      hit = Semantics(
        container: true,
        label: flow.text,
        onTap: () => _tapSegment(flow.first),
        child: ExcludeSemantics(child: hit),
      );
    }
    return Padding(
      key: ValueKey<String>('reading-flow-${flow.id}'),
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_showsSpeakerHeader(flow)) _speakerHeader(flow),
          hit,
          ..._statusRows(flow, theme),
        ],
      ),
    );
  }

  Widget _buildGap(BuildContext context, TranscriptFlow flow) {
    final ThemeData theme = Theme.of(context);
    final contract.SegmentView segment = flow.first;
    final GapReason? reason = segment.segment.gapReason;
    return Padding(
      key: ValueKey<String>('reading-gap-block-${flow.id}'),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        key: _gapKey(flow.id),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => unawaited(showGapDetailsDialog(context, segment: segment)),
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
  }

  Widget _buildPartial(BuildContext context, contract.TranscriptUiState state) {
    final ThemeData theme = Theme.of(context);
    final String text = state.livePartialText!;
    final String shown = _reveal.shownText(_partialKey);
    final String? startMs = state.livePartialStartMs?.toString();
    final String range =
        startMs != null && state.livePartialEndMs != null
            ? '${formatDuration(state.livePartialStartMs!)}–'
                '${formatDuration(state.livePartialEndMs!)}'
            : '识别中';
    final TextStyle style = theme.textTheme.bodyLarge?.copyWith(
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
            TextSpan(children: <InlineSpan>[
              if (shown.isNotEmpty) TextSpan(text: shown),
              if (shown.length < text.length)
                TextSpan(text: text.substring(shown.length), style: _hidden),
            ]),
            style: style,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final contract.TranscriptUiState state = _last;
    final bool hasPartial =
        state.livePartialText != null && state.livePartialText!.isNotEmpty;

    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Listener(
            onPointerDown: (PointerDownEvent _) => _enterFreeReading(),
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
        if (state.isFreeReading)
          Positioned(
            right: 16,
            bottom: 16,
            child: SafeArea(
              child: FilledButton.tonalIcon(
                key: const ValueKey<String>('reading-back-to-latest'),
                onPressed: _returnToLatest,
                icon: const Icon(Icons.vertical_align_bottom),
                label: const Text('回到最新'),
              ),
            ),
          ),
      ],
    );
  }
}

/// 手势命中的流与块内局部坐标。
final class _Hit {
  const _Hit(this.flowId, this.local);

  final String flowId;
  final Offset local;
}

/// 阅读位置锚点：段 ID 与它到视口顶部的距离。
final class _ReaderAnchor {
  const _ReaderAnchor(this.segmentId, this.offset);

  final String segmentId;
  final double offset;
}