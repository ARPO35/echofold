/// 居中播放波形。
///
/// 播放点在视口中央，波形沿原录音采音毫秒横向滚动。水平拖动默认是有声搓碟
/// （变调、可反向，由控制器暂停普通播放并驱动 PCM 采样）；平台不具备搓碟能力时
/// 退化为静默 seek。进入播放时把锚点从左侧缓动对到中央；减少动态效果直接对齐。
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';
import '../recording/amplitude_curve.dart';

class PlaybackWaveform extends StatefulWidget {
  const PlaybackWaveform({
    super.key,
    required this.amplitudes,
    required this.positionMs,
    required this.durationMs,
    required this.active,
    this.playing = false,
    this.height = 96,
    this.windowMs = 12000,
    this.scratchEnabled = true,
    this.onScrubStart,
    this.onScrubPreview,
    this.onScrubEnd,
    this.onScratchStart,
    this.onScratchRate,
    this.onScratchEnd,
  });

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
  final Stopwatch _scratchClock = Stopwatch();
  double _lastScratchDx = 0;
  int _lastScratchTickMs = 0;
  double _scratchRate = 0;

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
    _entry.dispose();
    super.dispose();
  }

  int get _positionMs => _previewMs ?? widget.positionMs;

  int _clamp(int value) => value.clamp(0, math.max(widget.durationMs, 0));

  double _pxPerMs(double width) => width / math.max(widget.windowMs, 1);

  void _onDragStart(DragStartDetails details) {
    if (!widget.active || widget.durationMs <= 0) return;
    _dragStartX = details.localPosition.dx;
    if (widget.scratchEnabled) {
      setState(() {
        _scratching = true;
        _previewMs = null;
        _lastScratchDx = 0;
        _lastScratchTickMs = 0;
        _scratchRate = 0;
      });
      _scratchClock
        ..reset()
        ..start();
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
      final int now = _scratchClock.elapsedMilliseconds;
      final int deltaMs = _lastScratchTickMs == 0
          ? 16
          : math.max(1, now - _lastScratchTickMs);
      _lastScratchTickMs = now;
      final double cumulative = details.localPosition.dx - _dragStartX;
      final double dx = cumulative - _lastScratchDx;
      _lastScratchDx = cumulative;
      // 手指向右 = 向前播放；倍率 = 时间轴移动毫秒 / 实际耗时毫秒。
      final double raw = (dx / _pxPerMs(width)) / deltaMs;
      _scratchRate = (_scratchRate * 0.55 + raw * 0.45).clamp(-4.0, 4.0);
      widget.onScratchRate?.call(_scratchRate);
      return;
    }
    if (!_dragging) return;
    final double dx = details.localPosition.dx - _dragStartX;
    final int next = _clamp(_dragStartMs - (dx / _pxPerMs(width)).round());
    setState(() => _previewMs = next);
    widget.onScrubPreview?.call(next);
  }

  void _onDragEnd(DragEndDetails details) {
    if (_scratching) {
      _scratching = false;
      _scratchClock.stop();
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
    if (_scratching) {
      _scratching = false;
      _scratchClock.stop();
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
    final Paint baseline = Paint()
      ..color = baselineColor.withValues(alpha: 0.45)
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height / 2),
      Offset(size.width, size.height / 2),
      baseline,
    );

    final double halfWindowMs = (size.width / 2) / pxPerMs;
    final int fromMs = (positionMs - halfWindowMs - 200).round();
    final int toMs = (positionMs + halfWindowMs + 200).round();
    final List<AmplitudePoint> visible = _visible(points, fromMs, toMs);
    if (visible.length >= 2 && pxPerMs > 0) {
      final double pathHeight = size.height * 0.78;
      final Path path = buildAmplitudeEnvelope(
        visible,
        pixelsPerMs: pxPerMs,
        height: pathHeight,
      );
      final Paint fill = Paint()
        ..style = PaintingStyle.fill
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
      canvas.translate(
        playheadX - (visible.first.capturedEndMs - positionMs) * pxPerMs,
        (size.height - pathHeight) / 2,
      );
      canvas.drawPath(path, fill);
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

  List<AmplitudePoint> _visible(
    List<AmplitudePoint> source,
    int fromMs,
    int toMs,
  ) {
    if (source.isEmpty) return const <AmplitudePoint>[];
    // 二分定位可见区间，避免长会话每帧扫描全部点。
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
    return source.sublist(start, end);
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
