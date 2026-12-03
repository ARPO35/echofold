/// 阅读流的内容变化动效：块高弹簧变形 + 旧/新正文交叉过渡。
///
/// 段文字收到矫正/折叠结果时，[SpringFold] 继续按 [EchoMotion] 的几何弹簧把
/// 容器高度从旧值连续逼近新值，使相邻段位置随过渡移动；同时把被替换掉的正文
/// 快照以短缓动淡出，盖在当前正文之上，避免新文字整块瞬闪。透明度使用
/// [EchoMotion.fade]，几何使用弹簧，二者互不延迟。
///
/// 折叠在流的中间段处分流时，后段独立成新流，没有旧文字快照（不能重复画）。
/// 此时由父级通过 [ReadingFlowMotion.previousHeight] 给出旧布局分配给它的
/// 高度预算，折叠高度从该预算弹簧到自然高度；不复制旧文本。
///
/// 系统减少动态效果、离开页面（[TickerMode] 关闭）或调用方显式关闭动画时直接
/// 落位：不保留旧文字快照，也不播放高度弹簧。
library;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../motion/echo_motion.dart';
import 'spring_fold.dart';

/// 阅读流变化动效容器。
///
/// [text] 为当前流完整文字；[previousText] 是父级为过渡计算出的旧文字前缀
/// （仅含仍留在本流中的段），为空表示无需过渡（新流或没有共享前缀）。
///
/// 分流/合并时新流没有旧文字快照，父级可改用 [previousHeight] 给出该流在旧
/// 布局中占用的高度预算：折叠高度首帧从该预算起算，再弹簧到自然高度，避免新
/// 流正文与相邻段瞬移，同时不复制、不重绘旧文本。
class ReadingFlowMotion extends StatefulWidget {
  const ReadingFlowMotion({
    super.key,
    required this.motion,
    required this.flowId,
    required this.text,
    required this.style,
    required this.animate,
    required this.child,
    this.previousText,
    this.previousHeight,
    this.onHeightChanged,
  });

  final EchoMotion motion;

  /// 仅用于过渡层键与测试定位。
  final String flowId;

  /// 当前流完整文字。
  final String text;

  /// 与正文完全一致的排版样式；旧文字快照必须复用，避免换行/字高漂移。
  final TextStyle? style;

  /// 是否允许播放动画；减少动态效果、隐藏页或非活动页时为 false。
  final bool animate;

  /// 旧文字快照；为空表示没有可过渡的共享前缀。
  final String? previousText;

  /// 本流在过渡首帧应占用的高度（旧流按 id 分配的预算，逻辑像素）。
  ///
  /// 用于新流出现或保留流被重新分配高度时，让折叠高度先落在旧布局给它留下
  /// 的位置，再从该预算弹簧到自然高度；新流不要传 [previousText]，避免重复。
  /// 为空表示没有预算，按自然高度落位。
  final double? previousHeight;

  /// 当前正文内容（含背景画笔与真实段落）。
  final Widget child;

  /// 容器高度逐帧变化时回调；阅读区据此补偿滚动锚点。
  final VoidCallback? onHeightChanged;

  @override
  State<ReadingFlowMotion> createState() => _ReadingFlowMotionState();
}

class _ReadingFlowMotionState extends State<ReadingFlowMotion> {
  /// 折叠世代；预算变化时递增，让 [SpringFold] 以新预算重新起算。
  int _generation = 0;

  /// 本世代的首帧高度预算；只在首次测量时交给子组件。
  double? _budget;

  /// 本世代的预算是否已在 build 中消费，避免后续重建持续锁高。
  bool _budgetConsumed = false;

  @override
  void initState() {
    super.initState();
    _budget = _sanitizeBudget(widget.previousHeight);
  }

  @override
  void didUpdateWidget(ReadingFlowMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.previousHeight == oldWidget.previousHeight) {
      return;
    }
    final double? next = _sanitizeBudget(widget.previousHeight);
    if (next == null) {
      return;
    }
    // 保留流在分流/合并中被重新分配高度：以新预算重启折叠，首帧与旧布局连续。
    _generation++;
    _budget = next;
    _budgetConsumed = false;
  }

  static double? _sanitizeBudget(double? height) {
    if (height == null || !height.isFinite || height < 0) {
      return null;
    }
    return height;
  }

  @override
  Widget build(BuildContext context) {
    final bool canAnimate = widget.animate &&
        !widget.motion.reduceMotion &&
        TickerMode.valuesOf(context).enabled;
    double? budget;
    if (!_budgetConsumed) {
      _budgetConsumed = true;
      if (canAnimate) {
        budget = _budget;
      }
    }
    final Widget fold = SpringFold(
      key: ValueKey<int>(_generation),
      motion: widget.motion,
      onHeightChanged: widget.onHeightChanged,
      child: budget == null
          ? widget.child
          : _MountBudget(budget: budget, child: widget.child),
    );
    // 旧文字过渡层放在折叠外层：保留流重启折叠时仍保留快照状态，且 Stack 会按
    // 折叠后的高度裁切旧文字，不参与尺寸测量。
    return _ReadingFlowCrossFade(
      motion: widget.motion,
      flowId: widget.flowId,
      text: widget.text,
      style: widget.style,
      animate: widget.animate,
      previousText: widget.previousText,
      child: fold,
    );
  }
}

/// 首帧按给定预算占高，下一帧放开让 [SpringFold] 测量自然高度并起弹。
class _MountBudget extends StatefulWidget {
  const _MountBudget({
    required this.budget,
    required this.child,
  });

  final double budget;
  final Widget child;

  @override
  State<_MountBudget> createState() => _MountBudgetState();
}

class _MountBudgetState extends State<_MountBudget> {
  bool _released = false;

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPostFrameCallback((Duration _) {
      if (mounted) {
        setState(() => _released = true);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_released) {
      return widget.child;
    }
    // 子组件按自然尺寸排版，首帧只暴露预算高度；超出部分被裁掉，随高度变大
    // 逐步露出，正文从上往下保持可读。
    return SizedBox(
      height: widget.budget,
      child: ClipRect(
        child: OverflowBox(
          alignment: AlignmentDirectional.topStart,
          minHeight: 0,
          maxHeight: double.infinity,
          child: widget.child,
        ),
      ),
    );
  }
}

/// 在 [child] 之上淡出被替换的正文快照。
class _ReadingFlowCrossFade extends StatefulWidget {
  const _ReadingFlowCrossFade({
    required this.motion,
    required this.flowId,
    required this.text,
    required this.style,
    required this.animate,
    required this.child,
    this.previousText,
  });

  final EchoMotion motion;
  final String flowId;
  final String text;
  final TextStyle? style;
  final bool animate;
  final String? previousText;
  final Widget child;

  @override
  State<_ReadingFlowCrossFade> createState() => _ReadingFlowCrossFadeState();
}

class _ReadingFlowCrossFadeState extends State<_ReadingFlowCrossFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.motion.fade,
  );
  late final CurvedAnimation _curve = CurvedAnimation(
    parent: _controller,
    curve: widget.motion.fadeCurve,
  );
  late final Animation<double> _opacity = ReverseAnimation(_curve);

  /// 正在淡出的旧文字；为空表示当前没有过渡。
  String? _outgoing;

  /// 当前 ticker 是否可推进；隐藏页直接落位，不保留旧文字快照。
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_handleStatus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool enabled = TickerMode.valuesOf(context).enabled;
    final bool wasEnabled = _tickerEnabled;
    _tickerEnabled = enabled;
    if (!enabled && wasEnabled) {
      // 生命周期内紧接着会 build，直接丢弃快照即可。
      _clearOutgoing(notify: false);
    }
  }

  @override
  void didUpdateWidget(_ReadingFlowCrossFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    _controller.duration = widget.motion.fade;
    _curve.curve = widget.motion.fadeCurve;
    if (!widget.animate || widget.motion.reduceMotion || !_tickerEnabled) {
      _clearOutgoing(notify: false);
      return;
    }
    if (oldWidget.text == widget.text) {
      return;
    }
    // 父级是过渡快照的唯一来源：旧流移出本流的部分必须被裁掉，这里不能用
    // oldWidget.text 兜底，否则折叠拆分时会把已独立成新流的正文重复画一遍。
    final String? candidate = widget.previousText;
    if (candidate == null || candidate.isEmpty || candidate == widget.text) {
      _clearOutgoing(notify: false);
      return;
    }
    _outgoing = candidate;
    _controller
      ..stop()
      ..value = 0;
    _controller.forward();
  }

  void _handleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _clearOutgoing();
    }
  }

  void _clearOutgoing({bool notify = true}) {
    final bool hadOutgoing = _outgoing != null;
    _controller.stop();
    _outgoing = null;
    if (hadOutgoing && notify && mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 读取 TickerMode 建立依赖：隐藏页不呈现旧文字快照，也不让透明度停在中途。
    if (!TickerMode.valuesOf(context).enabled || !widget.animate) {
      return widget.child;
    }
    final String? outgoing = _outgoing;
    // 始终用 Stack 承载折叠层与可选旧文字层：若在“无旧文字”与“有旧文字”之间
    // 切换返回类型，[SpringFold] 会被重新挂载而丢失连续高度。
    return Stack(
      alignment: AlignmentDirectional.topStart,
      children: <Widget>[
        widget.child,
        if (outgoing != null)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: FadeTransition(
                  key: ValueKey<String>('reading-flow-fade-${widget.flowId}'),
                  opacity: _opacity,
                  child: Text.rich(
                    TextSpan(text: outgoing),
                    key: ValueKey<String>(
                      'reading-flow-outgoing-${widget.flowId}',
                    ),
                    style: widget.style,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
