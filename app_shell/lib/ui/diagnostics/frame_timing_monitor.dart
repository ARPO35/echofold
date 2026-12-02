/// Flutter 帧耗时折线：只用 `SchedulerBinding` 的帧时间回调，展示构建/光栅毫秒数。
///
/// 设计约束：
/// - 开关默认关；开启才注册 [SchedulerBinding.addTimingsCallback]，关闭/销毁立即解绑。
/// - 固定约 60 点环形缓冲；不每帧全局 `setState`，只用一个 `ChangeNotifier` 驱动
///   [FrameTimingChart] 内的 [CustomPaint]。
/// - 收到样本不自己造帧：仅安排一次「搭下一次自然帧」的
///   `scheduleFrameCallback(scheduleNewFrame: false)`，并去重；没有新帧就不重绘。
/// - 只报 Flutter 构建/光栅耗时（ms），不报系统 FPS、不采集用户输入。
library;

import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 一条帧耗时样本；单位毫秒。
@immutable
final class FrameTimingSample {
  const FrameTimingSample({required this.buildMs, required this.rasterMs});

  final double buildMs;
  final double rasterMs;
}

/// 帧回调所需的绑定能力；测试注入假实现即可断言注册/解绑与去重。
abstract interface class FrameTimingsSource {
  void addTimingsCallback(TimingsCallback callback);

  void removeTimingsCallback(TimingsCallback callback);

  /// 返回回调 id，便于在关闭时取消尚未执行的等待回调。
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true});

  void cancelFrameCallbackWithId(int id);
}

/// 生产实现：全部委托给 [SchedulerBinding.instance]。
final class SchedulerFrameTimingsSource implements FrameTimingsSource {
  const SchedulerFrameTimingsSource();

  @override
  void addTimingsCallback(TimingsCallback callback) =>
      SchedulerBinding.instance.addTimingsCallback(callback);

  @override
  void removeTimingsCallback(TimingsCallback callback) =>
      SchedulerBinding.instance.removeTimingsCallback(callback);

  @override
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true}) =>
      SchedulerBinding.instance.scheduleFrameCallback(
        callback,
        scheduleNewFrame: scheduleNewFrame,
      );

  @override
  void cancelFrameCallbackWithId(int id) =>
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
}

/// 帧耗时环形缓冲 + 惰性重绘通知。
final class FrameTimingMonitor extends ChangeNotifier {
  FrameTimingMonitor({int capacity = 60, FrameTimingsSource? source})
      : assert(capacity > 0),
        _capacity = capacity,
        _source = source ?? const SchedulerFrameTimingsSource();

  final int _capacity;
  final FrameTimingsSource _source;
  final ListQueue<FrameTimingSample> _samples = ListQueue<FrameTimingSample>();

  bool _enabled = false;
  bool _disposed = false;
  int? _pendingFrameCallbackId;
  int _revision = 0;

  bool get enabled => _enabled;

  int get capacity => _capacity;

  /// 绘制层用它判断是否需要重绘；只在真正刷新时递增。
  int get revision => _revision;

  List<FrameTimingSample> get samples =>
      List<FrameTimingSample>.unmodifiable(_samples);

  /// 开关；重复调用同一值无副作用。开启注册回调，关闭解绑并清空缓冲。
  void setEnabled(bool value) {
    if (_disposed || _enabled == value) return;
    _enabled = value;
    if (value) {
      _source.addTimingsCallback(_onTimings);
      return;
    }
    _source.removeTimingsCallback(_onTimings);
    _cancelPendingFrame();
    _samples.clear();
    _revision++;
    notifyListeners();
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_enabled || _disposed || timings.isEmpty) return;
    for (final FrameTiming timing in timings) {
      _samples.addLast(FrameTimingSample(
        buildMs: timing.buildDuration.inMicroseconds / 1000.0,
        rasterMs: timing.rasterDuration.inMicroseconds / 1000.0,
      ));
    }
    while (_samples.length > _capacity) {
      _samples.removeFirst();
    }
    _scheduleLazyRepaint();
  }

  void _scheduleLazyRepaint() {
    if (!_enabled || _disposed || _pendingFrameCallbackId != null) return;
    _pendingFrameCallbackId = _source.scheduleFrameCallback(
      (Duration _) {
        _pendingFrameCallbackId = null;
        if (_disposed || !_enabled) return;
        _revision++;
        notifyListeners();
      },
      // 只搭下一次自然帧，绝不自己造帧，避免折线自激。
      scheduleNewFrame: false,
    );
  }

  void _cancelPendingFrame() {
    final int? id = _pendingFrameCallbackId;
    _pendingFrameCallbackId = null;
    if (id != null) _source.cancelFrameCallbackWithId(id);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_enabled) {
      _source.removeTimingsCallback(_onTimings);
      _enabled = false;
    }
    _cancelPendingFrame();
    _samples.clear();
    super.dispose();
  }
}

/// 紧凑、非交互的帧耗时折线；放在页面内容层之上但用 [IgnorePointer] 穿透输入。
class FrameTimingChart extends StatelessWidget {
  const FrameTimingChart({
    super.key,
    required this.monitor,
    this.width = 132,
    this.height = 50,
  });

  final FrameTimingMonitor monitor;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    return IgnorePointer(
      child: Semantics(
        key: const Key('frame-timing-chart'),
        container: false,
        label: 'Flutter 帧耗时折线',
        child: MediaQuery.withNoTextScaling(
          child: RepaintBoundary(
            child: Container(
              width: width,
              height: height,
              padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(10),
              ),
              child: ListenableBuilder(
                listenable: monitor,
                builder: (BuildContext context, Widget? _) {
                  final List<FrameTimingSample> samples = monitor.samples;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: <Widget>[
                          _LegendDot(color: colors.primary),
                          const SizedBox(width: 2),
                          Text('构建', style: text.labelSmall),
                          const SizedBox(width: 6),
                          _LegendDot(color: colors.tertiary),
                          const SizedBox(width: 2),
                          Text('光栅', style: text.labelSmall),
                          const SizedBox(width: 4),
                          Text('ms', style: text.labelSmall),
                        ],
                      ),
                      Expanded(
                        child: CustomPaint(
                          painter: FrameTimingPainter(
                            samples: samples,
                            buildColor: colors.primary,
                            rasterColor: colors.tertiary,
                            revision: monitor.revision,
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 6,
        height: 6,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
}

/// 两条折线：构建（primary）与光栅（tertiary）。
class FrameTimingPainter extends CustomPainter {
  FrameTimingPainter({
    required this.samples,
    required this.buildColor,
    required this.rasterColor,
    required this.revision,
  });

  final List<FrameTimingSample> samples;
  final Color buildColor;
  final Color rasterColor;
  final int revision;

  /// 纵轴下限：16 ms 附近是 60 Hz 单帧预算，低于它也能看清波动。
  static const double _minScaleMs = 16;

  @override
  void paint(Canvas canvas, Size size) {
    if (samples.isEmpty || size.width <= 0 || size.height <= 0) return;
    double maxMs = _minScaleMs;
    for (final FrameTimingSample sample in samples) {
      if (sample.buildMs > maxMs) maxMs = sample.buildMs;
      if (sample.rasterMs > maxMs) maxMs = sample.rasterMs;
    }
    maxMs *= 1.15;

    const double pad = 1.5;
    final double width = size.width - pad * 2;
    final double height = size.height - pad * 2;
    final int count = samples.length;

    double dx(int index) =>
        count <= 1 ? pad + width / 2 : pad + width * index / (count - 1);
    double dy(double ms) =>
        pad + height - (ms / maxMs).clamp(0.0, 1.0) * height;

    void stroke(double Function(FrameTimingSample) pick, Color color) {
      final Paint paint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      final Path path = Path();
      for (int i = 0; i < count; i++) {
        final double x = dx(i);
        final double y = dy(pick(samples[i]));
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path, paint);
    }

    stroke((FrameTimingSample s) => s.buildMs, buildColor);
    stroke((FrameTimingSample s) => s.rasterMs, rasterColor);
  }

  @override
  bool shouldRepaint(covariant FrameTimingPainter oldDelegate) =>
      oldDelegate.revision != revision ||
      oldDelegate.buildColor != buildColor ||
      oldDelegate.rasterColor != rasterColor;
}
