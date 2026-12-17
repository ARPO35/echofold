/// 录音页顶部振幅条。
///
/// 只用原生上报的真实振幅样本；游标在样本批次之间平滑推进，但不会越过真实数据。
library;
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';
import '../waveform/waveform_envelope.dart';

/// 顶部实时振幅曲线。
class AmplitudeStrip extends StatefulWidget {
  const AmplitudeStrip({
    super.key,
    required this.amplitudes,
    required this.frozen,
    this.window = const Duration(seconds: 8),
    this.height = 72,
  });

  final List<AmplitudePoint> amplitudes;
  final bool frozen;
  final Duration window;
  final double height;

  /// 仅供测试：最近一次挂载的包络重建次数；每次 initState 归零。
  @visibleForTesting
  static int pathBuildCount = 0;

  @override
  State<AmplitudeStrip> createState() => _AmplitudeStripState();
}

class _AmplitudeStripState extends State<AmplitudeStrip>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const int _displayLagMs = 100;

  late final Ticker _ticker;
  late final AnimationController _emphasis;
  final ValueNotifier<double> _cursorMs = ValueNotifier<double>(0);
  Path _path = Path();
  Size _pathSize = Size.zero;

  // 路径以绝对时间 0 为原点构建；缓存样本用于判断可见区是否变化。
  List<AmplitudePoint> _pathPoints = const <AmplitudePoint>[];

  bool _reduceMotion = false;
  bool _tickerModeEnabled = true;
  bool _appResumed = true;
  bool _needsCursorAlignment = false;
  Duration _lastTickElapsed = Duration.zero;
  int? _firstCapturedMs;
  int? _latestCapturedMs;

  double get _targetCursorMs => (_latestCapturedMs ?? 0).toDouble();

  @override
  void initState() {
    super.initState();
    AmplitudeStrip.pathBuildCount = 0;
    _ticker = createTicker(_onTick);
    _emphasis = AnimationController(
      vsync: this,
      value: widget.frozen ? 0.38 : 1,
      lowerBound: 0.38,
    );
    final AppLifecycleState? lifecycle = WidgetsBinding.instance.lifecycleState;
    _appResumed = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _updateSamples(reset: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = EchoMotion.of(context).reduceMotion;
    _tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    _syncTicker();
    _syncEmphasis();
  }

  @override
  void didUpdateWidget(covariant AmplitudeStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.amplitudes, widget.amplitudes)) {
      _updateSamples();
      // 新批次通常只是尾部追加：可见样本没变时复用已构建的 Path。
      if (!_reuseEnvelopePath()) _rebuildPath(_pathSize);
    }
    if (oldWidget.window != widget.window || oldWidget.height != widget.height) {
      _rebuildPath(_pathSize);
    }
    if (oldWidget.frozen != widget.frozen) {
      _syncTicker();
      _syncEmphasis();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    _syncTicker();
  }

  void _updateSamples({bool reset = false}) {
    final List<AmplitudePoint> points = widget.amplitudes;
    if (points.isEmpty) {
      _firstCapturedMs = null;
      _latestCapturedMs = null;
      _needsCursorAlignment = false;
      _cursorMs.value = 0;
      _syncTicker();
      return;
    }

    final int first = points.first.capturedEndMs;
    final int latest = points.last.capturedEndMs;
    final bool samplesAdvanced = _latestCapturedMs == null || latest > _latestCapturedMs!;
    reset = reset || _latestCapturedMs == null || first < _firstCapturedMs! || latest < _latestCapturedMs!;
    _firstCapturedMs = first;
    _latestCapturedMs = latest;
    if (reset) {
      // 保留一批真实采样余量；后续按帧推进，断流后最多追到最后真实样本。
      _needsCursorAlignment = false;
      _ticker.stop();
      _cursorMs.value = (latest - _displayLagMs).clamp(first, latest).toDouble();
    }
    _syncTicker();
    if (samplesAdvanced && !widget.frozen && _tickerModeEnabled && _appResumed) {
      // 恢复回调可能先于积压样本重建；收到可见时的新采样才消费对齐请求。
      _needsCursorAlignment = false;
    }
  }

  void _onTick(Duration elapsed) {
    final double current = _cursorMs.value;
    final double deltaMs = (elapsed - _lastTickElapsed).inMicroseconds / 1000;
    _lastTickElapsed = elapsed;
    final double next = (current + deltaMs).clamp(current, _targetCursorMs);
    if (next != current) _cursorMs.value = next;
    if (next >= _targetCursorMs) _ticker.stop();
  }

  void _syncTicker() {
    if (!mounted) return;
    if (!_tickerModeEnabled || !_appResumed) {
      _needsCursorAlignment = true;
    } else if (!widget.frozen && _needsCursorAlignment && _latestCapturedMs != null) {
      // 只补真实音频进度，不补后台墙钟；没有积压时也不能向右回跳。
      final double aligned = (_latestCapturedMs! - _displayLagMs)
          .clamp(_firstCapturedMs!, _latestCapturedMs!)
          .toDouble();
      if (_cursorMs.value < aligned) {
        _ticker.stop();
        _cursorMs.value = aligned;
      }
    }
    if (_reduceMotion && !widget.frozen && _tickerModeEnabled && _appResumed) {
      _cursorMs.value = _targetCursorMs;
    }
    final bool canAnimate = !widget.frozen &&
        !_reduceMotion &&
        _tickerModeEnabled &&
        _appResumed &&
        _cursorMs.value < _targetCursorMs;
    if (canAnimate) {
      if (!_ticker.isActive) {
        // 每次恢复都从零累计；暂停及后台经过的墙钟时间不参与推进。
        _lastTickElapsed = Duration.zero;
        _ticker.start();
      }
    } else if (_ticker.isActive) {
      _ticker.stop();
    }
  }

  void _syncEmphasis() {
    final double target = widget.frozen ? 0.38 : 1;
    if (_reduceMotion) {
      _emphasis.stop();
      _emphasis.value = target;
    } else if (_emphasis.value != target) {
      _emphasis.animateTo(target, duration: EchoMotion.of(context).base, curve: Curves.easeOut);
    }
  }

  void _rebuildPath(Size size) {
    if (!size.width.isFinite ||
        !size.height.isFinite ||
        size.width <= 0 ||
        size.height <= 0) {
      _path = Path();
      _pathPoints = const <AmplitudePoint>[];
      _pathSize = size;
      return;
    }
    final int windowMs = widget.window.inMilliseconds.clamp(1, 1 << 31);
    final List<AmplitudePoint> points = widget.amplitudes;
    _pathPoints = points;
    // 固定绝对原点 0：路径坐标就是 capturedEndMs * pixelsPerMs，
    // 与批次首样本无关，因此仅追加/裁掉视口外样本时可复用。
    _path = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: size.width / windowMs,
      height: size.height,
      originMs: 0,
    );
    AmplitudeStrip.pathBuildCount++;
    _pathSize = size;
  }

  /// 新批次相对缓存批次仅追加右侧、裁掉左侧，且变化都在视口外时复用 Path。
  bool _reuseEnvelopePath() {
    final List<AmplitudePoint> cached = _pathPoints;
    final List<AmplitudePoint> next = widget.amplitudes;
    if (cached.isEmpty || next.isEmpty) return false;

    final int startTime = next.first.capturedEndMs;
    int low = 0;
    int high = cached.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (cached[mid].capturedEndMs < startTime) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final int start = low;
    final int shared = math.min(cached.length - start, next.length);
    if (shared <= 0) return false;
    for (int i = 0; i < shared; i++) {
      if (!identical(cached[start + i], next[i])) return false;
    }

    final int windowMs = widget.window.inMilliseconds;
    final double cursor = _cursorMs.value;
    final double visibleFrom = cursor - windowMs;
    // 被裁掉的左侧样本必须已离开视口；新增的右侧样本必须还在视口外。
    if (start > 0 && cached[start - 1].capturedEndMs > visibleFrom) {
      return false;
    }
    if (shared < next.length && next[shared].capturedEndMs <= cursor) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final Color color = Theme.of(context).colorScheme.onSurface;
    final double height = widget.height.isFinite && widget.height > 0 ? widget.height : 0;
    return Semantics(
      label: widget.frozen ? '振幅已冻结' : '实时振幅',
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double width = constraints.hasBoundedWidth ? constraints.maxWidth : 0;
            final Size size = Size(width, height);
            if (_pathSize != size) _rebuildPath(size);
            return RepaintBoundary(
              child: ClipRect(
                child: CustomPaint(
                  size: size,
                  painter: _AmplitudePainter(
                    path: _path,
                    cursor: _cursorMs,
                    windowMs: widget.window.inMilliseconds,
                    color: color,
                    emphasis: _emphasis,
                    size: size,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _emphasis.dispose();
    _cursorMs.dispose();
    super.dispose();
  }
}

final class _AmplitudePainter extends CustomPainter {
  _AmplitudePainter({
    required this.path,
    required this.cursor,
    required this.windowMs,
    required this.color,
    required this.emphasis,
    required Size size,
  })  : _envelope = WaveformEnvelopePainter(color: color, size: size),
        super(repaint: Listenable.merge(<Listenable>[cursor, emphasis]));

  final Path path;
  final ValueListenable<double> cursor;
  final int windowMs;
  final Color color;
  final Animation<double> emphasis;
  final WaveformEnvelopePainter _envelope;

  @override
  void paint(Canvas canvas, Size size) {
    final int safeWindow = windowMs < 1 ? 1 : windowMs;
    _envelope.paint(
      canvas,
      size,
      path: path,
      originMs: 0,
      anchorX: size.width,
      positionMs: cursor.value,
      pixelsPerMs: size.width / safeWindow,
      opacity: emphasis.value,
    );
  }

  @override
  bool shouldRepaint(_AmplitudePainter oldDelegate) =>
      !identical(oldDelegate.path, path) ||
      oldDelegate.windowMs != windowMs ||
      oldDelegate.color != color;
}
