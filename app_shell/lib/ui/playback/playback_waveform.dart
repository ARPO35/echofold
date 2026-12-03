/// 居中播放波形。
///
/// 播放点在视口中央，波形沿原录音采音毫秒横向滚动。水平拖动默认是有声搓碟
/// （变调、可反向，由控制器暂停普通播放并驱动 PCM 采样）；平台不具备搓碟能力时
/// 退化为静默 seek。进入播放时把锚点从左侧缓动对到中央；减少动态效果直接对齐。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';
import '../waveform/waveform_envelope.dart';

class PlaybackWaveform extends StatefulWidget {
  const PlaybackWaveform({
    super.key,
    required this.amplitudes,
    required this.positionMs,
    required this.durationMs,
    required this.active,
    this.playing = false,
    this.height = 96,
    this.windowMs = defaultWindowMs,
    this.scratchEnabled = true,
    this.onScratchStart,
    this.onScratchDeltaMs,
    this.onScratchRate,
    this.onScratchEnd,
  });

  /// 播放波形默认可见时间窗；页面与空视口提示共用同一常量。
  static const int defaultWindowMs = 12000;

  /// 真实 PCM 包络，按 `capturedEndMs` 升序；为空时只画中线。
  final List<AmplitudePoint> amplitudes;
  final int positionMs;
  final int durationMs;
  final bool active;
  final bool playing;
  final double height;
  final int windowMs;
  final bool scratchEnabled;
  final VoidCallback? onScratchStart;

  /// 本次事件真实位移（时间轴毫秒，向右/向前为正），与速率同源、只推进一次位置。
  final ValueChanged<int>? onScratchDeltaMs;
  final ValueChanged<double>? onScratchRate;
  final VoidCallback? onScratchEnd;

  @override
  State<PlaybackWaveform> createState() => _PlaybackWaveformState();
}

class _PlaybackWaveformState extends State<PlaybackWaveform>
    with SingleTickerProviderStateMixin {
  late final AnimationController _entry;

  bool _reduceMotion = false;
  double _dragStartX = 0;

  bool _scratching = false;
  double _lastScratchDx = 0;
  Duration? _lastScratchStamp;
  double _scratchRate = 0;
  // 本手势已经上报的累计绝对位移（毫秒，取整）；逐事件取整会累积舍入漂移，
  // 只发“累计取整之差”可保证长距离拖动仍精确回到 1:1。
  int _reportedCumulativeMs = 0;
  Timer? _scratchHoldTimer;

  // 固定渐隐画笔按尺寸/配色缓存；位置变化只平移路径，不重建 shader。
  WaveformEnvelopePainter? _envelope;
  Size _envelopeSize = Size.zero;
  Color? _envelopeWaveColor;
  Color? _envelopeBaselineColor;

  @override
  void initState() {
    super.initState();
    _entry = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduce = EchoMotion.of(context).reduceMotion;
    if (reduce != _reduceMotion) {
      _reduceMotion = reduce;
      _entry.duration = reduce
          ? Duration.zero
          : const Duration(milliseconds: 280);
    }
    if (widget.active && _entry.value == 0 && !_entry.isAnimating) {
      if (reduce) {
        _entry.value = 1;
      } else {
        _entry.forward();
      }
    }
  }

  @override
  void didUpdateWidget(covariant PlaybackWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active && widget.active) {
      if (_reduceMotion) {
        _entry.value = 1;
      } else {
        _entry.forward(from: 0);
      }
    }
    if (!widget.active && oldWidget.active) {
      _entry.value = 0;
      _scratchHoldTimer?.cancel();
      _scratching = false;
    }
  }

  @override
  void dispose() {
    _scratchHoldTimer?.cancel();
    _entry.dispose();
    super.dispose();
  }

  int get _positionMs => widget.positionMs;

  double _pxPerMs(double width) => width / math.max(widget.windowMs, 1);

  void _onDragStart(DragStartDetails details) {
    if (!widget.active || widget.durationMs <= 0) return;
    _dragStartX = details.localPosition.dx;
    _scratchHoldTimer?.cancel();
    setState(() {
      _scratching = true;
      _lastScratchDx = 0;
      _lastScratchStamp = null;
      _scratchRate = 0;
      _reportedCumulativeMs = 0;
    });
    widget.onScratchStart?.call();
  }

  void _onDragUpdate(DragUpdateDetails details, double width) {
    if (!_scratching) return;
    final double pixelsPerMs = _pxPerMs(width);
    if (!pixelsPerMs.isFinite || pixelsPerMs <= 0) return;
    final double cumulative = details.localPosition.dx - _dragStartX;
    final double dx = cumulative - _lastScratchDx;
    _lastScratchDx = cumulative;
    int sampleMs = 16;
    final Duration? stamp = details.sourceTimeStamp;
    if (stamp != null) {
      final Duration? previous = _lastScratchStamp;
      _lastScratchStamp = stamp;
      if (previous != null) {
        final int raw = (stamp - previous).inMilliseconds;
        if (raw > 0 && raw <= 200) sampleMs = raw;
      }
    }
    // 指针与视口包络同向等距：指尖右移(dx>0)让内容右移 dx，时间轴位置按
    // -dx/scale 后退、音轨为负速率；左移反之。位置只由累计位移推进一次。
    // 用“累计取整之差”上报，长距离拖动不会因逐事件取整而漂移。
    final int roundedCumulativeMs = (-cumulative / pixelsPerMs).round();
    final int positionDeltaMs = roundedCumulativeMs - _reportedCumulativeMs;
    _reportedCumulativeMs = roundedCumulativeMs;
    if (positionDeltaMs != 0) {
      widget.onScratchDeltaMs?.call(positionDeltaMs);
    }
    final double rate = (-dx / pixelsPerMs) / sampleMs;
    _scratchRate = (_scratchRate * 0.55 + rate * 0.45).clamp(-4.0, 4.0);
    widget.onScratchRate?.call(_scratchRate);
    _scheduleScratchHold();
  }

  /// 手指停住不再产生拖动事件时，把速率归零，避免沿用上一帧速率持续滑行。
  void _scheduleScratchHold() {
    _scratchHoldTimer?.cancel();
    _scratchHoldTimer = Timer(const Duration(milliseconds: 90), () {
      if (!mounted || !_scratching) return;
      _scratchRate = 0;
      widget.onScratchRate?.call(0);
    });
  }

  void _onDragEnd(DragEndDetails details) {
    _scratchHoldTimer?.cancel();
    if (!_scratching) return;
    _scratching = false;
    widget.onScratchEnd?.call();
  }

  void _onDragCancel() {
    _scratchHoldTimer?.cancel();
    if (!_scratching) return;
    _scratching = false;
    widget.onScratchEnd?.call();
  }

  WaveformEnvelopePainter _envelopeFor(Size size, ColorScheme colors) {
    final Color waveColor = colors.onSurface;
    final Color baselineColor = colors.outlineVariant;
    final WaveformEnvelopePainter? current = _envelope;
    if (current == null ||
        _envelopeSize != size ||
        _envelopeWaveColor != waveColor ||
        _envelopeBaselineColor != baselineColor) {
      final WaveformEnvelopePainter next = WaveformEnvelopePainter(
        color: waveColor,
        size: size,
        baselineColor: baselineColor,
        baselineAlpha: 0.4,
      );
      _envelope = next;
      _envelopeSize = size;
      _envelopeWaveColor = waveColor;
      _envelopeBaselineColor = baselineColor;
      return next;
    }
    return current;
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final double height = widget.height;
    final String scratchHint = widget.scratchEnabled
        ? '左右拖动搓碟：向前或向后变调播放'
        : '左右拖动定位';
    return Semantics(
      label: '录音播放波形',
      hint: scratchHint,
      slider: true,
      value: _formatMs(_positionMs),
      child: ClipRect(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double width = constraints.maxWidth;
            final Size size = Size(width, height);
            final WaveformEnvelopePainter envelope = _envelopeFor(size, colors);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: _onDragStart,
              onHorizontalDragUpdate: (DragUpdateDetails details) =>
                  _onDragUpdate(details, width),
              onHorizontalDragEnd: _onDragEnd,
              onHorizontalDragCancel: _onDragCancel,
              child: AnimatedBuilder(
                animation: _entry,
                builder: (BuildContext context, Widget? _) {
                  final double t = _entry.value.clamp(0.0, 1.0);
                  final double playheadX = width * (0.5 - 0.5 * (1 - t));
                  return CustomPaint(
                    size: size,
                    painter: _PlaybackWavePainter(
                      points: widget.amplitudes,
                      positionMs: _positionMs,
                      pxPerMs: _pxPerMs(width),
                      playheadX: playheadX,
                      active: widget.active,
                      playing: widget.playing,
                      playheadColor: colors.primary,
                      envelope: envelope,
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }
}

String _formatMs(int ms) {
  final int total = ms ~/ 1000;
  final int minutes = total ~/ 60;
  final int seconds = total % 60;
  return '$minutes 分 ${seconds.toString().padLeft(2, '0')} 秒';
}

class _PlaybackWavePainter extends CustomPainter {
  const _PlaybackWavePainter({
    required this.points,
    required this.positionMs,
    required this.pxPerMs,
    required this.playheadX,
    required this.active,
    required this.playing,
    required this.playheadColor,
    required this.envelope,
  });

  final List<AmplitudePoint> points;
  final int positionMs;
  final double pxPerMs;
  final double playheadX;
  final bool active;
  final bool playing;
  final Color playheadColor;
  final WaveformEnvelopePainter envelope;

  /// 相邻样本间隔超过它即视为真实音频缺口，断开包络。
  ///
  /// 原生波形按约 40ms 分桶解码；4 个桶的容差既能跨越块内正常抖动，也不会把
  /// 真实缺失的音频段连成实心波形。
  static const int _gapBreakMs = 160;

  @override
  void paint(Canvas canvas, Size size) {
    Path path = Path();
    double originMs = positionMs.toDouble();
    if (points.isNotEmpty && pxPerMs.isFinite && pxPerMs > 0) {
      // 可见区必须以实际绘制坐标求：进入播放时 playheadX 仍从左侧缓动到中央，
      // 若按“位置居中”估算会把真正落在屏幕内的样本裁掉，表现为回放波形空白。
      const double marginMs = 40;
      final int fromMs =
          (positionMs - playheadX / pxPerMs - marginMs).floor();
      final int toMs =
          (positionMs + (size.width - playheadX) / pxPerMs + marginMs).ceil();
      final (int startIndex, int endIndex) = _visibleRange(
        points,
        fromMs,
        toMs,
      );
      if (endIndex > startIndex) {
        originMs = points[startIndex].capturedEndMs.toDouble();
        path = buildAmplitudeEnvelope(
          points,
          pixelsPerMs: pxPerMs,
          height: size.height,
          originMs: originMs.toInt(),
          startIndex: startIndex,
          endIndex: endIndex,
          maxGapMs: _gapBreakMs,
          minTickPx: 1.2,
        );
      }
    }
    // 与录音共用双边平滑包络与固定渐隐；只有平移量随播放位置/进入动效变化。
    envelope.paint(
      canvas,
      size,
      path: path,
      originMs: originMs,
      anchorX: playheadX,
      positionMs: positionMs.toDouble(),
      pixelsPerMs: pxPerMs,
    );

    if (!active) return;
    final Paint playhead = Paint()
      ..color = playheadColor
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final double top = size.height * 0.18;
    final double bottom = size.height * 0.82;
    canvas.drawLine(
      Offset(playheadX, top),
      Offset(playheadX, bottom),
      playhead,
    );
    if (playing) {
      canvas.drawCircle(
        Offset(playheadX, top - 2),
        3,
        Paint()..color = playheadColor,
      );
    }
  }

  (int, int) _visibleRange(
    List<AmplitudePoint> source,
    int fromMs,
    int toMs,
  ) {
    if (source.isEmpty) return (0, 0);
    // 二分定位可见区间，避免长会话每帧扫描全部点，也不复制切片。
    int low = 0;
    int high = source.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (source[mid].capturedEndMs < fromMs) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final int start = math.max(0, low - 1);
    int end = start;
    while (end < source.length && source[end].capturedEndMs <= toMs) {
      end++;
    }
    if (end < source.length) end++;
    return (start, end);
  }

  @override
  bool shouldRepaint(covariant _PlaybackWavePainter oldDelegate) =>
      oldDelegate.positionMs != positionMs ||
      oldDelegate.points != points ||
      oldDelegate.pxPerMs != pxPerMs ||
      oldDelegate.playheadX != playheadX ||
      oldDelegate.active != active ||
      oldDelegate.playing != playing ||
      oldDelegate.playheadColor != playheadColor ||
      oldDelegate.envelope != envelope;
}
