/// Flutter 性能采样与叠图：只用本地帧回调、`/proc` 与设备开放 sysfs。
///
/// 设计约束：
/// - 总开关默认关；开启才注册所需的帧时间/帧生产回调与采样计时器，关闭立即解绑。
/// - 构建/光栅耗时来自 `SchedulerBinding.addTimingsCallback`；应用帧率来自真实帧生产
///   （persistent frame callback 计数），不是把光栅耗时冒充帧率。
/// - CPU 是进程自身 CPU 时间增量 / 墙钟增量（100% = 单核）；GPU 只读设备真实
///   busy/load 节点，读不到返回 `null`（界面显示“—”），绝不报假 0。
/// - 固定环形缓冲；收到样本只安排一次“搭下一次自然帧”的刷新，不自激造帧。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 可独立开关的性能指标；顺序即叠图行顺序。
enum PerformanceMetric {
  build('构建', 'ms', Icons.timer_outlined),
  raster('光栅', 'ms', Icons.gradient),
  fps('帧率', 'fps', Icons.speed),
  cpu('CPU', '%', Icons.memory),
  gpu('GPU', '%', Icons.developer_board);

  const PerformanceMetric(this.label, this.unit, this.icon);

  final String label;
  final String unit;
  final IconData icon;
}

/// 默认保留原有内容：构建与光栅耗时。
const Set<PerformanceMetric> defaultPerformanceMetrics = <PerformanceMetric>{
  PerformanceMetric.build,
  PerformanceMetric.raster,
};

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

/// 采样时钟；测试可注入假时间。
abstract interface class PerformanceClock {
  Duration get elapsed;

  void reset();
}

final class StopwatchPerformanceClock implements PerformanceClock {
  final Stopwatch _watch = Stopwatch()..start();

  @override
  Duration get elapsed => _watch.elapsed;

  @override
  void reset() {
    _watch
      ..reset()
      ..start();
  }
}

/// 进程 CPU 与 GPU 指标来源；`null` 表示设备当前不可读，不是 0。
abstract interface class PerformanceProbe {
  void reset();

  double? cpuPercent();

  double? gpuPercent();
}

/// 生产实现：CPU 读 `/proc/self/stat`，GPU 读设备开放的 sysfs 节点。
///
/// CPU 口径：进程 utime+stime 增量（USER_HZ=100）除以墙钟增量，100% 为单核满载，
/// 多核可超过 100%；不按核数归一。GPU 只接受 busy/load 语义节点，不把光栅耗时
/// 或帧耗时当 GPU 占用。
final class SystemPerformanceProbe implements PerformanceProbe {
  final Stopwatch _clock = Stopwatch();
  int? _lastCpuTicks;
  int _lastCpuMicros = 0;

  static const List<String> _gpuPaths = <String>[
    '/sys/class/kgsl/kgsl-3d0/gpubusy',
    '/sys/class/kgsl/kgsl-3d0/gpu_busy_percentage',
    '/sys/class/kgsl/kgsl-3d0/devfreq/load',
    '/sys/class/misc/mali0/device/utilisation',
    '/sys/class/misc/mali0/device/load',
    '/sys/kernel/gpu/gpu_busy',
    '/sys/kernel/gpu/gpu_utilization',
    '/sys/class/devfreq/gpu/load',
  ];

  @override
  void reset() {
    _clock
      ..stop()
      ..reset();
    _lastCpuTicks = null;
    _lastCpuMicros = 0;
  }

  @override
  double? cpuPercent() {
    final int? ticks = _readCpuTicks();
    if (ticks == null) return null;
    final int nowMicros = _clock.elapsedMicroseconds;
    final int? previousTicks = _lastCpuTicks;
    if (previousTicks == null) {
      _clock.start();
      _lastCpuTicks = ticks;
      _lastCpuMicros = nowMicros;
      return null;
    }
    final int elapsedMicros = nowMicros - _lastCpuMicros;
    final int deltaTicks = ticks - previousTicks;
    _lastCpuTicks = ticks;
    _lastCpuMicros = nowMicros;
    if (elapsedMicros <= 0 || deltaTicks < 0) return null;
    // USER_HZ=100：deltaTicks / 100 秒 CPU 时间，换算百分比的 100 相消。
    return deltaTicks * Duration.microsecondsPerSecond / elapsedMicros;
  }

  @override
  double? gpuPercent() {
    for (final String path in _gpuPaths) {
      final String? raw = _readText(path);
      if (raw == null) continue;
      final double? parsed = _parseBusy(raw);
      if (parsed != null) return parsed;
    }
    return null;
  }

  int? _readCpuTicks() {
    final String? raw = _readText('/proc/self/stat');
    if (raw == null) return null;
    final int commEnd = raw.lastIndexOf(')');
    if (commEnd < 0 || commEnd + 2 >= raw.length) return null;
    final List<String> fields = raw.substring(commEnd + 2).trim().split(RegExp(r'\s+'));
    // 跳过 comm 后：state 为 fields[0]，utime/stime 分别是 fields[11]/fields[12]。
    if (fields.length <= 12) return null;
    final int? utime = int.tryParse(fields[11]);
    final int? stime = int.tryParse(fields[12]);
    if (utime == null || stime == null) return null;
    return utime + stime;
  }

  String? _readText(String path) {
    try {
      final File file = File(path);
      if (!file.existsSync()) return null;
      return file.readAsStringSync().trim();
    } on FileSystemException {
      return null;
    }
  }

  /// 支持 “busy total”（kgsl）、“12 %” 与纯数字 load。
  static double? _parseBusy(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final List<String> parts = trimmed.split(RegExp(r'\s+'));
    if (parts.length >= 2) {
      final double? busy = double.tryParse(parts[0]);
      final double? total = double.tryParse(parts[1]);
      if (busy != null && total != null && total > 0) {
        return (busy / total * 100).clamp(0.0, 100.0);
      }
    }
    final double? value = double.tryParse(trimmed.replaceAll('%', '').trim());
    if (value == null || value < 0) return null;
    return value.clamp(0.0, 100.0);
  }
}

/// 帧耗时/帧生产/系统指标环形缓冲 + 惰性重绘通知。
final class FrameTimingMonitor extends ChangeNotifier {
  FrameTimingMonitor({
    int capacity = 60,
    FrameTimingsSource? source,
    PerformanceProbe? probe,
    PerformanceClock? clock,
    this.sampleInterval = const Duration(seconds: 1),
  })  : assert(capacity > 0),
        _capacity = capacity,
        _source = source ?? const SchedulerFrameTimingsSource(),
        _probe = probe ?? SystemPerformanceProbe(),
        _clock = clock ?? StopwatchPerformanceClock() {
    for (final PerformanceMetric metric in PerformanceMetric.values) {
      _history[metric] = ListQueue<double>();
    }
  }

  final int _capacity;
  final FrameTimingsSource _source;
  final PerformanceProbe _probe;
  final PerformanceClock _clock;
  final Duration sampleInterval;

  final ListQueue<FrameTimingSample> _samples = ListQueue<FrameTimingSample>();
  final Map<PerformanceMetric, ListQueue<double>> _history =
      <PerformanceMetric, ListQueue<double>>{};
  final Map<PerformanceMetric, double?> _latest = <PerformanceMetric, double?>{};

  bool _enabled = false;
  bool _disposed = false;
  bool _timingsAttached = false;
  bool _frameAttached = false;
  Set<PerformanceMetric> _metrics = <PerformanceMetric>{...defaultPerformanceMetrics};
  Timer? _sampleTimer;
  int? _pendingFrameCallbackId;
  int? _frameProbeCallbackId;
  int _revision = 0;
  int _framesSinceSample = 0;
  Duration _lastFpsAt = Duration.zero;

  bool get enabled => _enabled;

  int get capacity => _capacity;

  /// 当前开启的指标集合；关闭总开关不丢失选择。
  Set<PerformanceMetric> get enabledMetrics =>
      Set<PerformanceMetric>.unmodifiable(_metrics);

  /// 绘制层用它判断是否需要重绘；只在真正刷新时递增。
  int get revision => _revision;

  List<FrameTimingSample> get samples =>
      List<FrameTimingSample>.unmodifiable(_samples);

  /// 某指标的最近若干样本；停用该指标后为空。
  List<double> history(PerformanceMetric metric) =>
      List<double>.unmodifiable(_history[metric] ?? const <double>[]);

  /// 某指标最近一次采样值；从未采样或设备不可读时为 `null`。
  double? value(PerformanceMetric metric) => _latest[metric];

  /// 总开关；保留已经选择的指标，关闭时解绑所有采样并清空缓冲。
  void setEnabled(bool value) => configure(enabled: value, metrics: _metrics);

  /// 设置总开关与指标集合；重复调用相同值无副作用。
  void configure({
    required bool enabled,
    required Set<PerformanceMetric> metrics,
  }) {
    if (_disposed) return;
    final Set<PerformanceMetric> next = <PerformanceMetric>{...metrics};
    if (_enabled == enabled && setEquals(_metrics, next)) return;
    final bool masterChanged = _enabled != enabled;
    final Set<PerformanceMetric> removed =
        _metrics.difference(next);
    final Set<PerformanceMetric> added = next.difference(_metrics);
    final bool notify = !enabled || (!masterChanged && removed.isNotEmpty);
    _detach();
    _enabled = enabled;
    _metrics = next;
    if (masterChanged) {
      _clearBuffers();
    } else if (removed.isNotEmpty) {
      for (final PerformanceMetric metric in removed) {
        _history[metric]!.clear();
        _latest.remove(metric);
      }
      _revision++;
    }
    if (_enabled) {
      if (masterChanged || added.contains(PerformanceMetric.fps)) {
        _clock.reset();
        _lastFpsAt = Duration.zero;
        _framesSinceSample = 0;
      }
      if (masterChanged ||
          added.contains(PerformanceMetric.cpu) ||
          added.contains(PerformanceMetric.gpu)) {
        _probe.reset();
      }
      _attach();
    }
    if (notify) notifyListeners();
  }

  void setMetricEnabled(PerformanceMetric metric, bool value) {
    if (_disposed) return;
    final Set<PerformanceMetric> next = <PerformanceMetric>{..._metrics};
    if (value) {
      next.add(metric);
    } else {
      next.remove(metric);
    }
    if (setEquals(_metrics, next)) return;
    if (_enabled) {
      configure(enabled: true, metrics: next);
      return;
    }
    _metrics = next;
    notifyListeners();
  }

  /// 立即按当前时钟采一次计时器指标；生产由 1 秒定时器调用，测试可直接触发。
  void sampleNow() {
    if (_disposed || !_enabled) return;
    bool changed = false;

    if (_metrics.contains(PerformanceMetric.fps)) {
      final Duration now = _clock.elapsed;
      final Duration delta = now - _lastFpsAt;
      if (delta > Duration.zero) {
        final double seconds = delta.inMicroseconds / Duration.microsecondsPerSecond;
        final double fps = seconds > 0 ? _framesSinceSample / seconds : 0;
        _record(PerformanceMetric.fps, fps);
        _framesSinceSample = 0;
        _lastFpsAt = now;
        changed = true;
      }
    }

    if (_metrics.contains(PerformanceMetric.cpu)) {
      changed = _recordOrClear(PerformanceMetric.cpu, _probe.cpuPercent()) || changed;
    }
    if (_metrics.contains(PerformanceMetric.gpu)) {
      changed = _recordOrClear(PerformanceMetric.gpu, _probe.gpuPercent()) || changed;
    }

    if (changed) {
      _revision++;
      notifyListeners();
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_enabled || _disposed || timings.isEmpty) return;
    for (final FrameTiming timing in timings) {
      final double buildMs = timing.buildDuration.inMicroseconds / 1000.0;
      final double rasterMs = timing.rasterDuration.inMicroseconds / 1000.0;
      _samples.addLast(FrameTimingSample(buildMs: buildMs, rasterMs: rasterMs));
      if (_metrics.contains(PerformanceMetric.build)) {
        _record(PerformanceMetric.build, buildMs);
      }
      if (_metrics.contains(PerformanceMetric.raster)) {
        _record(PerformanceMetric.raster, rasterMs);
      }
    }
    while (_samples.length > _capacity) {
      _samples.removeFirst();
    }
    _scheduleLazyRepaint();
  }

  void _onFrame(Duration _) {
    _frameProbeCallbackId = null;
    if (!_enabled || _disposed || !_metrics.contains(PerformanceMetric.fps)) return;
    _framesSinceSample++;
    _scheduleFrameProbe();
  }

  /// 帧生产计数：只搭下一次自然帧，回调里再搭下一次；不自造帧。
  void _scheduleFrameProbe() {
    if (!_enabled ||
        _disposed ||
        !_metrics.contains(PerformanceMetric.fps) ||
        _frameProbeCallbackId != null) {
      return;
    }
    _frameProbeCallbackId = _source.scheduleFrameCallback(
      _onFrame,
      scheduleNewFrame: false,
    );
  }

  void _attach() {
    if (_metrics.contains(PerformanceMetric.build) ||
        _metrics.contains(PerformanceMetric.raster)) {
      _source.addTimingsCallback(_onTimings);
      _timingsAttached = true;
    }
    if (_metrics.contains(PerformanceMetric.fps)) {
      _frameAttached = true;
      _scheduleFrameProbe();
    }
    if (_metrics.contains(PerformanceMetric.fps) ||
        _metrics.contains(PerformanceMetric.cpu) ||
        _metrics.contains(PerformanceMetric.gpu)) {
      _sampleTimer = Timer.periodic(sampleInterval, (Timer _) => sampleNow());
    }
  }

  void _detach() {
    if (_timingsAttached) {
      _source.removeTimingsCallback(_onTimings);
      _timingsAttached = false;
    }
    if (_frameAttached) {
      final int? id = _frameProbeCallbackId;
      _frameProbeCallbackId = null;
      if (id != null) _source.cancelFrameCallbackWithId(id);
      _frameAttached = false;
    }
    _sampleTimer?.cancel();
    _sampleTimer = null;
    _cancelPendingFrame();
  }

  void _clearBuffers() {
    _samples.clear();
    for (final ListQueue<double> queue in _history.values) {
      queue.clear();
    }
    _latest.clear();
    _framesSinceSample = 0;
    _lastFpsAt = Duration.zero;
    _revision++;
  }

  void _record(PerformanceMetric metric, double value) {
    final ListQueue<double> queue = _history[metric]!;
    queue.addLast(value);
    while (queue.length > _capacity) {
      queue.removeFirst();
    }
    _latest[metric] = value;
  }

  bool _recordOrClear(PerformanceMetric metric, double? value) {
    final double? previous = _latest[metric];
    if (value == null) {
      if (previous == null) return false;
      _latest[metric] = null;
      return true;
    }
    _record(metric, value);
    return true;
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
    _detach();
    _enabled = false;
    _samples.clear();
    for (final ListQueue<double> queue in _history.values) {
      queue.clear();
    }
    _latest.clear();
    super.dispose();
  }
}

/// 紧凑、非交互的性能叠图；放在页面内容层之上但用 [IgnorePointer] 穿透输入。
class FrameTimingChart extends StatelessWidget {
  const FrameTimingChart({
    super.key,
    required this.monitor,
    this.width = 224,
  });

  final FrameTimingMonitor monitor;
  final double width;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    return IgnorePointer(
      child: Semantics(
        key: const Key('frame-timing-chart'),
        container: false,
        label: '性能折线图',
        child: MediaQuery.withNoTextScaling(
          child: RepaintBoundary(
            child: Container(
              width: width,
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.58),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: colors.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: ListenableBuilder(
                listenable: monitor,
                builder: (BuildContext context, Widget? _) {
                  final List<PerformanceMetric> metrics =
                      PerformanceMetric.values.where(monitor.enabledMetrics.contains).toList();
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        '性能折线图',
                        style: text.labelSmall?.copyWith(
                          color: colors.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      if (metrics.isEmpty)
                        Text('未选择指标', style: text.labelSmall?.copyWith(color: colors.onSurfaceVariant))
                      else
                        for (final PerformanceMetric metric in metrics)
                          _MetricRow(
                            metric: metric,
                            color: _metricColor(colors, metric),
                            values: monitor.history(metric),
                            value: monitor.value(metric),
                            revision: monitor.revision,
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

class _MetricRow extends StatelessWidget {
  const _MetricRow({
    required this.metric,
    required this.color,
    required this.values,
    required this.value,
    required this.revision,
  });

  final PerformanceMetric metric;
  final Color color;
  final List<double> values;
  final double? value;
  final int revision;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final String valueText = formatMetricValue(metric, value);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Semantics(
        label: _semantics(metric, value, valueText),
        excludeSemantics: true,
        child: Row(
          children: <Widget>[
            _LegendDot(color: color),
            const SizedBox(width: 4),
            SizedBox(
              width: 34,
              child: Text(metric.label, style: text.labelSmall?.copyWith(color: colors.onSurface)),
            ),
            SizedBox(
              width: 42,
              height: 14,
              child: CustomPaint(
                painter: _SparklinePainter(values: values, color: color, revision: revision),
              ),
            ),
            const Spacer(),
            Text(
              valueText,
              style: text.labelSmall?.copyWith(
                color: value == null ? colors.onSurfaceVariant : colors.onSurface,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 指标展示值：带单位；无数据为“—”，不伪造 0。
String formatMetricValue(PerformanceMetric metric, double? value) {
  if (value == null) return '—';
  return switch (metric) {
    PerformanceMetric.build || PerformanceMetric.raster =>
      '${value.toStringAsFixed(1)} ${metric.unit}',
    PerformanceMetric.fps => '${value.toStringAsFixed(0)} ${metric.unit}',
    PerformanceMetric.cpu || PerformanceMetric.gpu =>
      '${value.toStringAsFixed(1)}${metric.unit}',
  };
}

String _semantics(PerformanceMetric metric, double? value, String valueText) {
  if (value == null) {
    return metric == PerformanceMetric.gpu ? 'GPU 占用不可用' : '${metric.label}暂无数据';
  }
  return switch (metric) {
    PerformanceMetric.cpu => 'CPU 进程占用（单核满载为 100%） $valueText',
    PerformanceMetric.gpu => 'GPU 占用 $valueText',
    _ => '${metric.label} $valueText',
  };
}

Color _metricColor(ColorScheme colors, PerformanceMetric metric) => switch (metric) {
      PerformanceMetric.build => colors.primary,
      PerformanceMetric.raster => colors.tertiary,
      PerformanceMetric.fps => colors.secondary,
      PerformanceMetric.cpu => colors.error,
      PerformanceMetric.gpu => colors.inversePrimary,
    };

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

/// 单指标迷你折线：各自独立归一化，避免毫秒/百分比/fps 共用纵轴。
class _SparklinePainter extends CustomPainter {
  _SparklinePainter({
    required this.values,
    required this.color,
    required this.revision,
  });

  final List<double> values;
  final Color color;
  final int revision;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    if (values.isEmpty) return;
    double maxValue = values.reduce((double a, double b) => a > b ? a : b);
    if (maxValue <= 0) maxValue = 1;
    maxValue *= 1.15;
    const double pad = 1.5;
    final double width = size.width - pad * 2;
    final double height = size.height - pad * 2;
    final int count = values.length;
    double dx(int index) =>
        count <= 1 ? pad + width / 2 : pad + width * index / (count - 1);
    double dy(double value) =>
        pad + height - (value / maxValue).clamp(0.0, 1.0) * height;

    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    if (count == 1) {
      canvas.drawCircle(Offset(dx(0), dy(values.first)), 1.2, Paint()..color = color);
      return;
    }
    final Path path = Path();
    for (int i = 0; i < count; i++) {
      final double x = dx(i);
      final double y = dy(values[i]);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) =>
      oldDelegate.revision != revision ||
      oldDelegate.color != color ||
      oldDelegate.values.length != values.length;
}
