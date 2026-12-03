/// 阅读流的内容变化动效：块高弹簧变形 + 旧/新正文交叉过渡。
///
/// 段文字收到矫正/折叠结果时，[SpringFold] 继续按 [EchoMotion] 的几何弹簧把
/// 容器高度从旧值连续逼近新值，使相邻段位置随过渡移动；同时把被替换掉的正文
/// 快照以短缓动淡出，盖在当前正文之上，避免新文字整块瞬闪。透明度使用
/// [EchoMotion.fade]，几何使用弹簧，二者互不延迟。
///
/// 系统减少动态效果、离开页面（[TickerMode] 关闭）或调用方显式关闭动画时直接
/// 落位：不保留旧文字快照，也不播放高度弹簧。
library;

import 'package:flutter/material.dart';

import '../motion/echo_motion.dart';
import 'spring_fold.dart';

/// 阅读流变化动效容器。
///
/// [text] 为当前流完整文字；[previousText] 是父级为过渡计算出的旧文字前缀
/// （仅含仍留在本流中的段），为空表示无需过渡（新流或没有共享前缀）。
class ReadingFlowMotion extends StatelessWidget {
  const ReadingFlowMotion({
    super.key,
    required this.motion,
    required this.flowId,
    required this.text,
    required this.style,
    required this.animate,
    required this.child,
    this.previousText,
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

  /// 当前正文内容（含背景画笔与真实段落）。
  final Widget child;

  /// 容器高度逐帧变化时回调；阅读区据此补偿滚动锚点。
  final VoidCallback? onHeightChanged;

  @override
  Widget build(BuildContext context) {
    return SpringFold(
      motion: motion,
      onHeightChanged: onHeightChanged,
      child: _ReadingFlowCrossFade(
        motion: motion,
        flowId: flowId,
        text: text,
        style: style,
        animate: animate,
        previousText: previousText,
        child: child,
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
    if (outgoing == null) {
      return widget.child;
    }
    // 旧文字用定位层覆盖，不参与 Stack 尺寸：Stack 始终取当前正文高度，于是
    // SpringFold 能从旧高连续弹簧到新高，邻段位置随过渡移动而不是先等淡出结
    // 束再跳变。收缩时多余的旧行随容器和 Stack 一起被裁切。
    return Stack(
      alignment: AlignmentDirectional.topStart,
      children: <Widget>[
        widget.child,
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
