/// 居中播放波形（纯呈现）。
/// 播放点在视口中央，波形沿原录音采音毫秒横向滚动；水平拖动由录音页稳定父级
/// 识别器统一处理，这里只负责绘制。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';
import '../waveform/waveform_envelope.dart';

/// 水平拖动像素到时间轴位移的换算。
/// 手指右移（dx>0）让内容右移、时间轴后退，因此返回负位移。
/// 一次手势只 [start] 一次，之后每次 [update] 返回“累计取整之差”，避免舍入漂移。
class WaveformDragTracker {
  WaveformDragTracker({this.windowMs = PlaybackWaveform.defaultWindowMs});

  final int windowMs;

  double _startX = 0;
  int _reportedCumulativeMs = 0;

  /// 手指按下位置（局部坐标）；重置累计位移。
  void start(double localX) {
    _startX = localX;
    _reportedCumulativeMs = 0;
  }

  /// 当前累计位移毫秒（负=时间轴后退）。
  int get cumulativeMs => _reportedCumulativeMs;

  /// 用最新局部 x 与可用宽度换算自上次调用以来的位移毫秒。
  int update(double localX, double width) {
    final double cumulativePx = localX - _startX;
    final double pxPerMs = width / math.max(windowMs, 1);
    if (!pxPerMs.isFinite || pxPerMs <= 0) return 0;
    final int rounded = (-cumulativePx / pxPerMs).round();
    final int delta = rounded - _reportedCumulativeMs;
    _reportedCumulativeMs = rounded;
    return delta;
  }
}

class PlaybackWaveform extends StatefulWidget {
  const PlaybackWaveform({
    super.key,
    required this.amplitudes,
    required this.positionMs,
    required this.active,
    this.playing = false,
    this.height = 96,
    this.windowMs = defaultWindowMs,
    this.scratchAvailable = true,
  });

  /// 播放波形默认可见时间窗；页面、拖动换算与空视口提示共用同一常量。
  static const int defaultWindowMs = 12000;

  /// 真实 PCM 包络，按 `capturedEndMs` 升序；为空时只画中线。
  final List<AmplitudePoint> amplitudes;
  final int positionMs;
  final bool active;
  final bool playing;
  final double height;
  final int windowMs;
  /// 平台是否具备有声搓碟能力；只影响提示文案，定位始终可用。
  final bool scratchAvailable;

  @override
  State<PlaybackWaveform> createState() => _PlaybackWaveformState();
}

class _PlaybackWaveformState extends State<PlaybackWaveform>
    with SingleTickerProviderStateMixin {
  late final AnimationController _entry;
  bool _reduceMotion = false;

  // 固定渐隐画笔按尺寸/配色缓存；位置变化只平移路径，不重建 shader。
  ({Size size, Color wave, Color baseline, WaveformEnvelopePainter painter})?
  _envelope;
  // 可见窗口包络缓存：位置推进只平移已构建的 Path，不重新二分/分配 Float64List。
  final _EnvelopeWindowCache _envelopeWindow = _EnvelopeWindowCache();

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
    if (!widget.active && oldWidget.active) _entry.value = 0;
  }

  @override
  void dispose() {
    _entry.dispose();
    super.dispose();
  }

  WaveformEnvelopePainter _envelopeFor(Size size, ColorScheme colors) {
    final Color waveColor = colors.onSurface;
    final Color baselineColor = colors.outlineVariant;
    final current = _envelope;
    if (current != null &&
        current.size == size &&
        current.wave == waveColor &&
        current.baseline == baselineColor) {
      return current.painter;
    }
    final WaveformEnvelopePainter painter = WaveformEnvelopePainter(
      color: waveColor,
      size: size,
      baselineColor: baselineColor,
      baselineAlpha: 0.4,
    );
    _envelope = (
      size: size,
      wave: waveColor,
      baseline: baselineColor,
      painter: painter,
    );
    return painter;
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final double height = widget.height;
    return Semantics(
      label: '录音播放波形',
      hint: widget.scratchAvailable ? '左右拖动搓碟：向前或向后变调播放' : '左右拖动定位',
      slider: true,
      value: _formatMs(widget.positionMs),
      child: ClipRect(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double width = constraints.maxWidth;
            final Size size = Size(width, height);
            final WaveformEnvelopePainter envelope = _envelopeFor(size, colors);
            return AnimatedBuilder(
              animation: _entry,
              builder: (BuildContext context, Widget? _) {
                final double t = _entry.value.clamp(0.0, 1.0);
                final double playheadX = width * (0.5 - 0.5 * (1 - t));
                // 隔离波形重绘：位置变化不连带 header 其他内容重绘。
                return RepaintBoundary(
                  child: CustomPaint(
                    size: size,
                    painter: _PlaybackWavePainter(
                      points: widget.amplitudes,
                      positionMs: widget.positionMs,
                      pxPerMs: width / math.max(widget.windowMs, 1),
                      windowMs: widget.windowMs,
                      playheadX: playheadX,
                      active: widget.active,
                      playing: widget.playing,
                      playheadColor: colors.primary,
                      envelope: envelope,
                      cache: _envelopeWindow,
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

String _formatMs(int ms) {
  final int total = ms ~/ 1000;
  final String seconds = (total % 60).toString().padLeft(2, '0');
  return '${total ~/ 60} 分 $seconds 秒';
}

/// 可见窗口包络缓存。
///
/// 播放位置逐帧推进，但可见样本区间通常数秒才变化一次。Path 按可见窗口再向两侧
/// 各扩展一个窗口构建：只要可见区仍落在已构建窗口内就复用同一个 Path，位置变化
/// 只由 [WaveformEnvelopePainter.paint] 平移画布，不重新二分、不分配 Float64List、
/// 不构造新 Path。样本列表换对象（波形窗口加载）或尺寸/缩放变化时才重建。
final class _EnvelopeWindowCache {
  List<AmplitudePoint>? _points;
  double _pxPerMs = 0;
  double _height = 0;
  int _windowMs = 0;
  int _fromMs = 0;
  int _toMs = 0;

  /// 当前 [path] 的 x 原点，即构建时首样本的采音毫秒。
  int originMs = 0;
  Path path = Path();

  void ensure({
    required List<AmplitudePoint> points,
    required double pxPerMs,
    required double height,
    required int visibleFromMs,
    required int visibleToMs,
    required int windowMs,
    required int gapBreakMs,
  }) {
    final List<AmplitudePoint>? cached = _points;
    if (cached != null &&
        identical(cached, points) &&
        _pxPerMs == pxPerMs &&
        _height == height &&
        _windowMs == windowMs &&
        visibleFromMs >= _fromMs &&
        visibleToMs <= _toMs) {
      return;
    }
    _points = points;
    _pxPerMs = pxPerMs;
    _height = height;
    _windowMs = windowMs;

    final int pad = windowMs > 0 ? windowMs : 1;
    final int from = visibleFromMs - pad;
    final int to = visibleToMs + pad;
    _fromMs = from;
    _toMs = to;
    final (int start, int end) = _visibleRange(points, from, to);
    if (end <= start) {
      path = Path();
      originMs = visibleFromMs;
      return;
    }
    originMs = points[start].capturedEndMs;
    path = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: pxPerMs,
      height: height,
      originMs: originMs,
      startIndex: start,
      endIndex: end,
      maxGapMs: gapBreakMs,
      minTickPx: 1.2,
    );
  }

  (int, int) _visibleRange(List<AmplitudePoint> source, int fromMs, int toMs) {
    if (source.isEmpty) return (0, 0);
    // 二分定位，仅在真正需要重建窗口时执行。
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
}

class _PlaybackWavePainter extends CustomPainter {
  const _PlaybackWavePainter({
    required this.points,
    required this.positionMs,
    required this.pxPerMs,
    required this.windowMs,
    required this.playheadX,
    required this.active,
    required this.playing,
    required this.playheadColor,
    required this.envelope,
    required this.cache,
  });

  final List<AmplitudePoint> points;
  final int positionMs;
  final double pxPerMs;
  final int windowMs;
  final double playheadX;
  final bool active;
  final bool playing;
  final Color playheadColor;
  final WaveformEnvelopePainter envelope;
  final _EnvelopeWindowCache cache;

  static final Path _emptyPath = Path();

  /// 相邻样本间隔超过它即视为真实音频缺口，断开包络（4 个 40ms 桶的容差）。
  static const int _gapBreakMs = 160;

  @override
  void paint(Canvas canvas, Size size) {
    Path path = _emptyPath;
    double originMs = positionMs.toDouble();
    final double pxPerMs = this.pxPerMs;
    if (points.isNotEmpty && pxPerMs.isFinite && pxPerMs > 0) {
      // 可见区以实际绘制坐标求：进入播放时 playheadX 仍从左侧缓动到中央。
      const double marginMs = 40;
      final int fromMs =
          (positionMs - playheadX / pxPerMs - marginMs).floor();
      final int toMs =
          (positionMs + (size.width - playheadX) / pxPerMs + marginMs).ceil();
      cache.ensure(
        points: points,
        pxPerMs: pxPerMs,
        height: size.height,
        visibleFromMs: fromMs,
        visibleToMs: toMs,
        windowMs: windowMs,
        gapBreakMs: _gapBreakMs,
      );
      path = cache.path;
      originMs = cache.originMs.toDouble();
    }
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
    canvas.drawLine(Offset(playheadX, top), Offset(playheadX, bottom), playhead);
    if (playing) {
      canvas.drawCircle(
        Offset(playheadX, top - 2),
        3,
        Paint()..color = playheadColor,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PlaybackWavePainter oldDelegate) =>
      oldDelegate.positionMs != positionMs ||
      oldDelegate.points != points ||
      oldDelegate.pxPerMs != pxPerMs ||
      oldDelegate.windowMs != windowMs ||
      oldDelegate.playheadX != playheadX ||
      oldDelegate.active != active ||
      oldDelegate.playing != playing ||
      oldDelegate.playheadColor != playheadColor ||
      oldDelegate.envelope != envelope ||
      oldDelegate.cache != cache;
}
