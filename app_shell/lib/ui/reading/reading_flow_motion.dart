/// 阅读流变化动效：块高弹簧变形 + 旧/新正文交叉过渡。
///
/// 旧文字快照只覆盖父级给出的连续前缀；分流出的新流用 previousHeight 预算
/// 展开，不复制旧文本。减少动态效果、隐藏页（TickerMode 关闭）或 animate
/// 为 false 时直接落位。
library;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../motion/echo_motion.dart';
import 'spring_fold.dart';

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
  final String flowId;
  final String text;
  final TextStyle? style;
  final bool animate;
  final String? previousText;

  /// 本流过渡首帧的旧布局高度预算；为空按自然高度落位。
  final double? previousHeight;
  final Widget child;
  final VoidCallback? onHeightChanged;

  @override
  State<ReadingFlowMotion> createState() => _ReadingFlowMotionState();
}

class _ReadingFlowMotionState extends State<ReadingFlowMotion> {
  int _generation = 0;
  double? _budget;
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
    _generation++;
    _budget = next;
    _budgetConsumed = false;
  }

  static double? _sanitizeBudget(double? height) =>
      height == null || !height.isFinite || height < 0 ? null : height;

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
  const _MountBudget({required this.budget, required this.child});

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
  String? _outgoing;
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener((AnimationStatus status) {
      if (status == AnimationStatus.completed) {
        _clearOutgoing();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool enabled = TickerMode.valuesOf(context).enabled;
    final bool wasEnabled = _tickerEnabled;
    _tickerEnabled = enabled;
    if (!enabled && wasEnabled) {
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
    // 父级是快照唯一来源：不能用 oldWidget.text 兜底，否则拆分时会重复绘制。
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
    if (!TickerMode.valuesOf(context).enabled || !widget.animate) {
      return widget.child;
    }
    final String? outgoing = _outgoing;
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
