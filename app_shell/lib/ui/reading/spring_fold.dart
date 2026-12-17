/// 可打断的折叠/展开高度动画：自然高度变化时用弹簧逼近，减少动态或隐藏页直接落位。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:flutter/rendering.dart' show PaintingContext, RenderProxyBox;
import 'package:flutter/scheduler.dart';

import '../motion/echo_motion.dart';

class SpringFold extends StatefulWidget {
  const SpringFold({
    super.key,
    required this.motion,
    required this.child,
    this.onHeightChanged,
  });

  final EchoMotion motion;
  final Widget child;

  /// 当前布局高度变化时回调，阅读区据此逐帧补偿锚点。
  final VoidCallback? onHeightChanged;

  @override
  State<SpringFold> createState() => _SpringFoldState();
}

class _SpringFoldState extends State<SpringFold>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller =
      AnimationController.unbounded(vsync: this);
  double? _measured;
  double? _height;
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_handleTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool enabled = TickerMode.valuesOf(context).enabled;
    final bool wasEnabled = _tickerEnabled;
    _tickerEnabled = enabled;
    if (!enabled && wasEnabled) {
      final double? target = _measured;
      if (target != null) {
        _controller.stop();
        _controller.value = target;
        _height = target;
      }
    }
  }

  @override
  void didUpdateWidget(SpringFold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.motion.reduceMotion && _controller.isAnimating) {
      _settle(_measured ?? _height ?? 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleTick() {
    final double next = math.max(0, _controller.value);
    if (_height == next) {
      return;
    }
    setState(() => _height = next);
    widget.onHeightChanged?.call();
  }

  void _handleChildHeight(double measured) {
    if (!mounted || (_measured != null && (_measured! - measured).abs() < 0.01)) {
      return;
    }
    _measured = measured;
    if (_height == null) {
      _controller.value = measured;
      setState(() => _height = measured);
      return;
    }
    _animateTo(measured);
  }

  void _settle(double target) {
    _controller.stop();
    _controller.value = target;
    if (_height != target) {
      setState(() => _height = target);
    }
  }

  void _animateTo(double target) {
    if (widget.motion.reduceMotion || !_tickerEnabled) {
      _settle(target);
      return;
    }
    final double current = _height ?? target;
    final double velocity = _controller.isAnimating ? _controller.velocity : 0;
    _controller.stop();
    _controller.value = current;
    _controller.animateWith(
      SpringSimulation(widget.motion.spring, current, target, velocity),
    );
  }

  @override
  Widget build(BuildContext context) => _SpringHeightBox(
        height: _height,
        onChildHeight: _handleChildHeight,
        child: widget.child,
      );
}

class _SpringHeightBox extends SingleChildRenderObjectWidget {
  const _SpringHeightBox({
    required this.height,
    required this.onChildHeight,
    super.child,
  });

  final double? height;
  final ValueChanged<double> onChildHeight;

  @override
  _RenderSpringHeight createRenderObject(BuildContext context) =>
      _RenderSpringHeight(height, onChildHeight: onChildHeight);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderSpringHeight renderObject,
  ) {
    renderObject
      ..height = height
      ..onChildHeight = onChildHeight;
  }
}

class _RenderSpringHeight extends RenderProxyBox {
  _RenderSpringHeight(this._height, {required this.onChildHeight});

  ValueChanged<double> onChildHeight;
  double? _reportedHeight;
  double? _height;

  double? get height => _height;

  set height(double? value) {
    if (_height == value) {
      return;
    }
    _height = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final RenderBox? child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(
      constraints.copyWith(minHeight: 0, maxHeight: double.infinity),
      parentUsesSize: true,
    );
    final double width =
        constraints.hasBoundedWidth ? constraints.maxWidth : child.size.width;
    size = constraints.constrain(Size(width, height ?? child.size.height));
    final double measured = child.size.height;
    if (_reportedHeight == null || (_reportedHeight! - measured).abs() >= 0.01) {
      _reportedHeight = measured;
      final ValueChanged<double> callback = onChildHeight;
      SchedulerBinding.instance.addPostFrameCallback((Duration _) {
        callback(measured);
      });
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final RenderBox? child = this.child;
    if (child == null) {
      return;
    }
    if (size.height + 0.01 < child.size.height) {
      context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        (PaintingContext inner, Offset innerOffset) =>
            inner.paintChild(child, innerOffset),
      );
    } else {
      context.paintChild(child, offset);
    }
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final RenderBox? child = this.child;
    if (child == null) {
      return constraints.smallest;
    }
    final Size childSize = child.getDryLayout(
      constraints.copyWith(minHeight: 0, maxHeight: double.infinity),
    );
    final double width =
        constraints.hasBoundedWidth ? constraints.maxWidth : childSize.width;
    return constraints.constrain(Size(width, height ?? childSize.height));
  }
}
