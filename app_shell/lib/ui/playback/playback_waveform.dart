/// 居中播放波形。
///
/// 播放点在视口中央，波形沿原录音采音毫秒横向滚动。水平拖动默认是有声搓碟
/// （变调、可反向，由控制器暂停普通播放并驱动 PCM 采样）；平台不具备搓碟能力时
/// 退化为静默 seek。进入播放时把锚点从左侧缓动对到中央；减少动态效果直接对齐。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';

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
    this.onScrubStart,
    this.onScrubPreview,
    this.onScrubEnd,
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
  final VoidCallback? onScrubStart;
  final ValueChanged<int>? onScrubPreview;
  final ValueChanged<bool>? onScrubEnd;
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
  bool _dragging = false;
  int? _previewMs;
  double _dragStartX = 0;
  int _dragStartMs = 0;

  bool _scratching = false;
  double _lastScratchDx = 0;
  Duration? _lastScratchStamp;
  double _scratchRate = 0;
  Timer? _scratchHoldTimer;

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
      _previewMs = null;
      _dragging = false;
      _scratchHoldTimer?.cancel();
      _scratching = false;
    }
    if (!_dragging &&
        !_scratching &&
        _previewMs != null &&
        widget.positionMs != oldWidget.positionMs) {
      _previewMs = null;
    }
  }

  @override
  void dispose() {
    _scratchHoldTimer?.cancel();
    _entry.dispose();
    super.dispose();
  }

  int get _positionMs => _previewMs ?? widget.positionMs;

  bool get _useScratchCallbacks =>
      widget.onScratchStart != null ||
      widget.onScratchDeltaMs != null ||
      widget.onScratchRate != null ||
      widget.onScratchEnd != null;

  int _clamp(int value) => value.clamp(0, math.max(widget.durationMs, 0));

  double _pxPerMs(double width) => width / math.max(widget.windowMs, 1);

  void _onDragStart(DragStartDetails details) {
    if (!widget.active || widget.durationMs <= 0) return;
    _dragStartX = details.localPosition.dx;
    // 只要页面接了搓碟回调就始终走同一条手势链；设备无有声能力时由控制器在
    // 同一链路里静默定位，避免另一套 scrub 映射出现方向/暂停先后差异。
    if (_useScratchCallbacks) {
      _scratchHoldTimer?.cancel();
      setState(() {
        _scratching = true;
        _previewMs = null;
        _lastScratchDx = 0;
        _lastScratchStamp = null;
        _scratchRate = 0;
      });
      widget.onScratchStart?.call();
    } else {
      setState(() {
        _dragging = true;
        _previewMs = _positionMs;
        _dragStartMs = _positionMs;
      });
      widget.onScrubStart?.call();
    }
  }

  void _onDragUpdate(DragUpdateDetails details, double width) {
    if (_scratching) {
      final double cumulative = details.localPosition.dx - _dragStartX;
      final double dx = cumulative - _lastScratchDx;
      _lastScratchDx = cumulative;
      int deltaMs = 16;
      final Duration? stamp = details.sourceTimeStamp;
      if (stamp != null) {
        final Duration? previous = _lastScratchStamp;
        _lastScratchStamp = stamp;
        if (previous != null) {
          final int raw = (stamp - previous).inMilliseconds;
          if (raw > 0 && raw <= 200) deltaMs = raw;
        }
      }
      // 手指向右 = 向前播放；位移与倍率同源，但位置只由位移推进一次。
      final double displacementMs = dx / _pxPerMs(width);
      widget.onScratchDeltaMs?.call(displacementMs.round());
      final double raw = displacementMs / deltaMs;
      _scratchRate = (_scratchRate * 0.55 + raw * 0.45).clamp(-4.0, 4.0);
      widget.onScratchRate?.call(_scratchRate);
      _scheduleScratchHold();
      return;
    }
    if (!_dragging) return;
    final double dx = details.localPosition.dx - _dragStartX;
    final int next = _clamp(_dragStartMs - (dx / _pxPerMs(width)).round());
    setState(() => _previewMs = next);
    widget.onScrubPreview?.call(next);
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
    if (_scratching) {
      _scratching = false;
      widget.onScratchEnd?.call();
      return;
    }
    if (!_dragging) return;
    final int finalMs = _positionMs;
    setState(() => _dragging = false);
    widget.onScrubEnd?.call(false);
    // 等外部位置流追上后再清预览，避免一帧跳回旧位置。
    Future<void>.microtask(() {
      if (mounted) setState(() => _previewMs = finalMs);
    });
  }

  void _onDragCancel() {
    _scratchHoldTimer?.cancel();
    if (_scratching) {
      _scratching = false;
      widget.onScratchEnd?.call();
      return;
    }
    if (!_dragging) return;
    setState(() => _dragging = false);
    widget.onScrubEnd?.call(false);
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
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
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
                    size: Size(width, height),
                    painter: _PlaybackWavePainter(
                      points: widget.amplitudes,
                      positionMs: _positionMs,
                      pxPerMs: _pxPerMs(width),
                      playheadX: playheadX,
                      active: widget.active,
                      playing: widget.playing,
                      waveformColor: colors.onSurface,
                      playheadColor: colors.primary,
                      baselineColor: colors.outlineVariant,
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
    required this.waveformColor,
    required this.playheadColor,
    required this.baselineColor,
  });

  final List<AmplitudePoint> points;
  final int positionMs;
  final double pxPerMs;
  final double playheadX;
  final bool active;
  final bool playing;
  final Color waveformColor;
  final Color playheadColor;
  final Color baselineColor;

  @override
  void paint(Canvas canvas, Size size) {
    final double baselineY = size.height / 2;
    // 零点基线：没有样本或样本为零时用户仍能看到时间轴中心。
    canvas.drawLine(
      Offset(0, baselineY),
      Offset(size.width, baselineY),
      Paint()
        ..color = baselineColor.withValues(alpha: 0.4)
        ..strokeWidth = 1,
    );

    if (points.isNotEmpty && pxPerMs > 0) {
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

      // 播放器专用视口：绝对坐标为 x = playheadX + (采样毫秒 - 位置毫秒) * px，
      // 与文本光标/播放位置共用同一会话毫秒轴，不再复用录音视口的路径变换。
      // 固定列宽把同一列的多个点压成一列并取最大幅值；空白与音频缺口保持空。
      const double columnWidth = 2.5;
      final int columnCount = (size.width / columnWidth).ceil() + 1;
      final double amplitudeHeight = size.height * 0.42;
      final Paint stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = columnWidth * 0.72
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(size.width, 0),
          <Color>[
            waveformColor.withValues(alpha: 0.0),
            waveformColor.withValues(alpha: 0.92),
            waveformColor.withValues(alpha: 0.92),
            waveformColor.withValues(alpha: 0.0),
          ],
          <double>[0.0, 0.18, 0.82, 1.0],
        );

      canvas.save();
      canvas.clipRect(Offset.zero & size);
      int column = -1;
      double peak = 0;
      double rms = 0;

      void flushColumn() {
        if (column < 0 || column >= columnCount) return;
        if (peak <= 0 && rms <= 0) return;
        final double x = column * columnWidth + columnWidth / 2;
        // 极轻样本也保留可见线；正高度画实测峰，负高度画实测 RMS。
        final double up = math.max(peak * amplitudeHeight, 0.8);
        final double down = math.max(rms * amplitudeHeight, 0.8);
        canvas.drawLine(
          Offset(x, baselineY - up),
          Offset(x, baselineY + down),
          stroke,
        );
      }

      for (int index = startIndex; index < endIndex; index++) {
        final AmplitudePoint point = points[index];
        final double x =
            playheadX + (point.capturedEndMs - positionMs) * pxPerMs;
        if (x < 0 || x > size.width) continue;
        final int next = (x / columnWidth).floor();
        if (next != column) {
          flushColumn();
          column = next;
          peak = 0;
          rms = 0;
        }
        final double pointPeak = point.peak.isFinite
            ? point.peak.clamp(0.0, 1.0).toDouble()
            : 0.0;
        final double pointRms = point.rms.isFinite
            ? point.rms.clamp(0.0, 1.0).toDouble()
            : pointPeak;
        if (pointPeak > peak) peak = pointPeak;
        if (pointRms > rms) rms = pointRms;
      }
      flushColumn();
      canvas.restore();
    }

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
      oldDelegate.waveformColor != waveformColor ||
      oldDelegate.playheadColor != playheadColor ||
      oldDelegate.baselineColor != baselineColor;
}
