/// Flutter 性能采样与叠图：只用本地帧回调、`/proc` 与设备开放 sysfs。
///
/// 总开关默认关；开启才注册回调与采样计时器，关闭立即解绑。CPU 为进程自身 CPU 时间
/// 增量 / 墙钟增量（100% = 单核）；GPU 只读真实 busy/load 节点，读不到为 `null`（显示“—”）。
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

/// 性能折线图默认时间窗口。
const Duration defaultPerformanceWindow = Duration(seconds: 3);
const Duration minPerformanceWindow = Duration(seconds: 1);
const Duration maxPerformanceWindow = Duration(seconds: 10);

/// 60Hz 连续刷新周期（约 16 ms）。
const Duration performanceRefreshInterval = Duration(milliseconds: 16);

/// 文字摘要更新节流间隔；画布绘制不受此限制。
const Duration performanceSummaryUpdateInterval = Duration(milliseconds: 100);

/// 一条带采样时刻的指标样本；时刻来自 [PerformanceClock.elapsed]。
@immutable
final class MetricSample {
  const MetricSample({required this.at, required this.value});

  final Duration at;
  final double value;
}

/// 指标文字摘要：当前值与窗口内最高的两个真实样本（无数据为 `null`）。
@immutable
final class MetricDisplay {
  const MetricDisplay({this.current, this.topFirst, this.topSecond});

  final double? current;
  final double? topFirst;
  final double? topSecond;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MetricDisplay &&
          other.current == current &&
          other.topFirst == topFirst &&
          other.topSecond == topSecond;

  @override
  int get hashCode => Object.hash(current, topFirst, topSecond);
}

/// 帧回调所需的绑定能力；测试注入假实现即可断言注册/解绑与去重。
abstract interface class FrameTimingsSource {
  void addTimingsCallback(TimingsCallback callback);
  void removeTimingsCallback(TimingsCallback callback);
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true});
  void cancelFrameCallbackWithId(int id);
}

/// 生产实现：全部委托给 [SchedulerBinding.instance]。
final class SchedulerFrameTimingsSource implements FrameTimingsSource {
  const SchedulerFrameTimingsSource();

  @override
  void addTimingsCallback(TimingsCallback callback) => SchedulerBinding.instance.addTimingsCallback(callback);

  @override
  void removeTimingsCallback(TimingsCallback callback) =>
      SchedulerBinding.instance.removeTimingsCallback(callback);

  @override
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true}) =>
      SchedulerBinding.instance.scheduleFrameCallback(callback, scheduleNewFrame: scheduleNewFrame);

  @override
  void cancelFrameCallbackWithId(int id) => SchedulerBinding.instance.cancelFrameCallbackWithId(id);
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

/// 60Hz 图表重绘定时器抽象；测试注入假实现即可控制刷新与断言取消。
abstract interface class PerformanceRefreshTicker {
  void start(Duration interval, VoidCallback onTick);
  void stop();
}

/// 生产实现：以 [Timer.periodic] 驱动画布重绘。
final class TimerPerformanceRefreshTicker implements PerformanceRefreshTicker {
  Timer? _timer;

  @override
  void start(Duration interval, VoidCallback onTick) {
    stop();
    _timer = Timer.periodic(interval, (Timer _) => onTick());
  }

  @override
  void stop() {
    final Timer? timer = _timer;
    _timer = null;
    timer?.cancel();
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
/// CPU 口径：进程 utime+stime 增量（USER_HZ=100）除以墙钟增量，多核可超过 100%。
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
    return utime == null || stime == null ? null : utime + stime;
  }

  String? _readText(String path) {
    try {
      final File file = File(path);
      return file.existsSync() ? file.readAsStringSync().trim() : null;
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
      if (busy != null && total != null && total > 0) return (busy / total * 100).clamp(0.0, 100.0);
    }
    final double? value = double.tryParse(trimmed.replaceAll('%', '').trim());
    if (value == null || value < 0) return null;
    return value.clamp(0.0, 100.0);
  }
}

/// 帧耗时/帧生产/系统指标按时间裁剪的缓冲 + 绘制/文字分离的重绘通知。
final class FrameTimingMonitor extends ChangeNotifier {
  FrameTimingMonitor({
    FrameTimingsSource? source,
    PerformanceProbe? probe,
    PerformanceClock? clock,
    PerformanceRefreshTicker? refreshTicker,
    this.sampleInterval = const Duration(seconds: 1),
  })  : _source = source ?? const SchedulerFrameTimingsSource(),
        _probe = probe ?? SystemPerformanceProbe(),
        _clock = clock ?? StopwatchPerformanceClock(),
        _refreshTicker = refreshTicker ?? TimerPerformanceRefreshTicker() {
    _enabledMetrics = ValueNotifier<List<PerformanceMetric>>(_orderedMetrics(_metrics));
    for (final PerformanceMetric metric in PerformanceMetric.values) {
      _history[metric] = ListQueue<MetricSample>();
      _displays[metric] = ValueNotifier<MetricDisplay>(const MetricDisplay());
    }
  }

  /// 同一时刻保留的样本上限，防止时钟不前进时无限增长。
  static const int _maxRetainedSamples = 4096;
  static final int _allMetricsMask = (1 << PerformanceMetric.values.length) - 1;

  final FrameTimingsSource _source;
  final PerformanceProbe _probe;
  final PerformanceClock _clock;
  final PerformanceRefreshTicker _refreshTicker;
  final Duration sampleInterval;

  final Map<PerformanceMetric, ListQueue<MetricSample>> _history =
      <PerformanceMetric, ListQueue<MetricSample>>{};
  final Map<PerformanceMetric, double?> _latest = <PerformanceMetric, double?>{};
  final Map<PerformanceMetric, ValueNotifier<MetricDisplay>> _displays =
      <PerformanceMetric, ValueNotifier<MetricDisplay>>{};
  final Map<PerformanceMetric, Duration?> _displayValidUntil = <PerformanceMetric, Duration?>{};
  final _RepaintSignal _repaint = _RepaintSignal();
  late final ValueNotifier<List<PerformanceMetric>> _enabledMetrics;
  bool _enabled = false;
  bool _disposed = false;
  bool _timingsAttached = false;
  Set<PerformanceMetric> _metrics = <PerformanceMetric>{...defaultPerformanceMetrics};
  Timer? _sampleTimer;
  int? _pendingFrameCallbackId;
  int? _frameProbeCallbackId;
  int _revision = 0;
  int _framesSinceSample = 0;
  int _dirtyMask = 0;
  Duration _lastFpsAt = Duration.zero;
  Duration _lastSummaryAt = Duration.zero;
  Duration _window = defaultPerformanceWindow;
  bool _refresh60Hz = false;

  bool get enabled => _enabled;

  /// 60Hz 连续重绘开关；默认关闭。
  bool get refresh60Hz => _refresh60Hz;

  /// 当前滑动时间窗口；所有指标共享同一 `[now - window, now]`。
  Duration get window => _window;

  /// 采样时钟当前时刻。
  Duration get now => _clock.elapsed;

  /// 当前开启的指标集合；关闭总开关不丢失选择。
  Set<PerformanceMetric> get enabledMetrics => Set<PerformanceMetric>.unmodifiable(_metrics);

  /// 指标列表变更通知；图表仅在布局变化时重建，不跟随每帧数据通知。
  ValueListenable<List<PerformanceMetric>> get metricsListenable => _enabledMetrics;

  /// 绘制层专用重绘信号；数据更新与 60Hz 刷新只通知它，不重建 widget。
  Listenable get repaintListenable => _repaint;

  /// 某指标文字摘要的可监听状态；只在当前值/最高两值实际变化时通知。
  ValueListenable<MetricDisplay> metricDisplay(PerformanceMetric metric) => _displays[metric]!;

  /// 绘制层用于判断是否需要重绘；只在真正刷新时递增。
  int get revision => _revision;

  /// 某指标的最近样本快照（含时间戳）；仅用于外部读取与测试。
  List<MetricSample> samplesFor(PerformanceMetric metric) =>
      List<MetricSample>.unmodifiable(_history[metric]!);

  /// 某指标最近样本值；停用该指标后为空。
  List<double> history(PerformanceMetric metric) => List<double>.unmodifiable(
        <double>[for (final MetricSample sample in _history[metric]!) sample.value],
      );

  /// 某指标最近一次采样值；从未采样或设备不可读时为 `null`。
  double? value(PerformanceMetric metric) => _latest[metric];

  /// 当前滑动窗口内最高的两个真实样本值（降序；不足两个只返回现有值）。
  List<double> topTwo(PerformanceMetric metric) {
    final Duration current = _clock.elapsed;
    final Duration lower = current - _window;
    double? first;
    double? second;
    for (final MetricSample sample in _history[metric]!) {
      if (sample.at < lower || sample.at > current) continue;
      final double value = sample.value;
      if (first == null || value > first) {
        second = first;
        first = value;
      } else if (second == null || value > second) {
        second = value;
      }
    }
    return <double>[?first, ?second];
  }

  /// 设置滑动时间窗口，夹在 1–10 秒；配置变化立即刷新最高两值与画布。
  void setWindow(Duration value) {
    if (_disposed) return;
    final Duration next = _clampDuration(value, minPerformanceWindow, maxPerformanceWindow);
    if (next == _window) return;
    _window = next;
    _flushSummaries(current: _clock.elapsed, mask: _allMetricsMask, force: true);
    _repaint.pulse();
  }

  /// 开关 60Hz 连续重绘；关闭/销毁/总开关关闭时立即取消定时器。
  void setRefresh60Hz(bool value) {
    if (_disposed || _refresh60Hz == value) return;
    _refresh60Hz = value;
    _syncRefreshTicker();
  }

  /// 总开关；保留已经选择的指标，关闭时解绑所有采样并清空缓冲。
  void setEnabled(bool value) => configure(enabled: value, metrics: _metrics);

  bool get _hasFps => _metrics.contains(PerformanceMetric.fps);

  bool get _hasTimings =>
      _metrics.contains(PerformanceMetric.build) || _metrics.contains(PerformanceMetric.raster);

  bool get _hasTimerMetrics =>
      _hasFps ||
      _metrics.contains(PerformanceMetric.cpu) ||
      _metrics.contains(PerformanceMetric.gpu);

  /// 设置总开关与指标集合；重复调用相同值无副作用。
  void configure({required bool enabled, required Set<PerformanceMetric> metrics}) {
    if (_disposed) return;
    final Set<PerformanceMetric> next = <PerformanceMetric>{...metrics};
    if (_enabled == enabled && setEquals(_metrics, next)) return;
    final bool masterChanged = _enabled != enabled;
    final Set<PerformanceMetric> removed = _metrics.difference(next);
    final Set<PerformanceMetric> added = next.difference(_metrics);
    final bool notify = !enabled || (!masterChanged && removed.isNotEmpty);
    _detach();
    _enabled = enabled;
    _metrics = next;
    _enabledMetrics.value = _orderedMetrics(next);
    if (masterChanged) {
      _clearBuffers();
    } else {
      if (removed.isNotEmpty) {
        for (final PerformanceMetric metric in removed) {
          _history[metric]!.clear();
          _latest.remove(metric);
          _displayValidUntil[metric] = null;
          _dirtyMask &= ~(1 << metric.index);
        }
      }
      _flushSummaries(current: _clock.elapsed, mask: _allMetricsMask, force: true);
      _revision++;
    }
    if (_enabled) {
      if (masterChanged) {
        _clock.reset();
        _lastFpsAt = Duration.zero;
        _lastSummaryAt = Duration.zero;
        _framesSinceSample = 0;
      } else if (added.contains(PerformanceMetric.fps)) {
        // 时钟已被既有样本使用，不重置；只从当前时刻重新统计帧率。
        _lastFpsAt = _clock.elapsed;
        _framesSinceSample = 0;
      }
      if (masterChanged ||
          added.contains(PerformanceMetric.cpu) ||
          added.contains(PerformanceMetric.gpu)) {
        _probe.reset();
      }
      _attach();
    }
    _repaint.pulse();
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
    _enabledMetrics.value = _orderedMetrics(next);
    _flushSummaries(current: _clock.elapsed, mask: _allMetricsMask, force: true);
    notifyListeners();
  }

  /// 立即按当前时钟采一次计时器指标；生产由 1 秒定时器调用，测试可直接触发。
  void sampleNow() {
    if (_disposed || !_enabled) return;
    final Duration current = _clock.elapsed;
    bool changed = false;
    if (_hasFps) {
      final Duration delta = current - _lastFpsAt;
      if (delta > Duration.zero) {
        final double seconds = delta.inMicroseconds / Duration.microsecondsPerSecond;
        _record(PerformanceMetric.fps, _framesSinceSample / seconds, at: current);
        _framesSinceSample = 0;
        _lastFpsAt = current;
        changed = true;
      }
    }
    if (_metrics.contains(PerformanceMetric.cpu)) {
      changed = _recordOrClear(PerformanceMetric.cpu, _probe.cpuPercent(), at: current) || changed;
    }
    if (_metrics.contains(PerformanceMetric.gpu)) {
      changed = _recordOrClear(PerformanceMetric.gpu, _probe.gpuPercent(), at: current) || changed;
    }
    if (changed) {
      _flushSummaries(current: current, mask: _dirtyMask, force: true);
      _revision++;
      _repaint.pulse();
      notifyListeners();
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    if (!_enabled || _disposed || timings.isEmpty) return;
    final Duration at = _clock.elapsed;
    for (final FrameTiming timing in timings) {
      final double buildMs = timing.buildDuration.inMicroseconds / 1000.0;
      final double rasterMs = timing.rasterDuration.inMicroseconds / 1000.0;
      if (_metrics.contains(PerformanceMetric.build)) {
        _record(PerformanceMetric.build, buildMs, at: at);
      }
      if (_metrics.contains(PerformanceMetric.raster)) {
        _record(PerformanceMetric.raster, rasterMs, at: at);
      }
    }
    _scheduleLazyRepaint();
  }

  void _onFrame(Duration _) {
    _frameProbeCallbackId = null;
    if (!_enabled || _disposed || !_hasFps) return;
    _framesSinceSample++;
    _scheduleFrameProbe();
  }

  /// 帧生产计数：只搭下一次自然帧，回调里再搭下一次；不自造帧。
  void _scheduleFrameProbe() {
    if (!_enabled || _disposed || !_hasFps || _frameProbeCallbackId != null) return;
    _frameProbeCallbackId = _source.scheduleFrameCallback(_onFrame, scheduleNewFrame: false);
  }

  void _attach() {
    if (_hasTimings) {
      _source.addTimingsCallback(_onTimings);
      _timingsAttached = true;
    }
    if (_hasFps) _scheduleFrameProbe();
    if (_hasTimerMetrics) {
      _sampleTimer = Timer.periodic(sampleInterval, (Timer _) => sampleNow());
    }
    _syncRefreshTicker();
  }

  void _detach() {
    if (_timingsAttached) {
      _source.removeTimingsCallback(_onTimings);
      _timingsAttached = false;
    }
    final int? frameId = _frameProbeCallbackId;
    _frameProbeCallbackId = null;
    if (frameId != null) _source.cancelFrameCallbackWithId(frameId);
    _sampleTimer?.cancel();
    _sampleTimer = null;
    _refreshTicker.stop();
    _cancelPendingFrame();
  }

  /// 60Hz 刷新只驱动画布重绘；关闭总开关、关闭开关或销毁时立即停止。
  void _syncRefreshTicker() {
    if (_enabled && _refresh60Hz && !_disposed) {
      _refreshTicker.start(performanceRefreshInterval, _onRefreshTick);
    } else {
      _refreshTicker.stop();
    }
  }

  void _onRefreshTick() {
    if (_disposed || !_enabled || !_refresh60Hz) return;
    final Duration current = _clock.elapsed;
    for (final PerformanceMetric metric in _metrics) {
      final Duration? until = _displayValidUntil[metric];
      if (until != null && current > until) {
        // 最高值样本滑出窗口：标记待刷新，由节流决定何时发布文字。
        _dirtyMask |= 1 << metric.index;
      }
    }
    _flushSummaries(current: current, mask: _dirtyMask);
    _repaint.pulse();
  }

  void _clearHistory() {
    for (final ListQueue<MetricSample> queue in _history.values) {
      queue.clear();
    }
    _latest.clear();
    _displayValidUntil.clear();
  }

  void _clearBuffers() {
    _clearHistory();
    _dirtyMask = 0;
    _flushSummaries(current: _clock.elapsed, mask: _allMetricsMask, force: true);
    _framesSinceSample = 0;
    _lastFpsAt = Duration.zero;
    _revision++;
  }

  void _record(PerformanceMetric metric, double value, {required Duration at}) {
    final ListQueue<MetricSample> queue = _history[metric]!;
    queue.addLast(MetricSample(at: at, value: value));
    final Duration cutoff = at - maxPerformanceWindow;
    while (queue.isNotEmpty && queue.first.at < cutoff) {
      queue.removeFirst();
    }
    while (queue.length > _maxRetainedSamples) {
      queue.removeFirst();
    }
    _latest[metric] = value;
    _dirtyMask |= 1 << metric.index;
  }

  bool _recordOrClear(PerformanceMetric metric, double? value, {required Duration at}) {
    if (value == null) {
      if (_latest[metric] == null) return false;
      _latest[metric] = null;
      _dirtyMask |= 1 << metric.index;
      return true;
    }
    _record(metric, value, at: at);
    return true;
  }

  /// 重新计算某指标的文字摘要；按显示精度比较，微抖动不触发监听。
  void _updateDisplay(PerformanceMetric metric, {Duration? current}) {
    final Duration now = current ?? _clock.elapsed;
    final Duration lower = now - _window;
    double? topFirst;
    double? topSecond;
    Duration? topFirstAt;
    Duration? topSecondAt;
    for (final MetricSample sample in _history[metric]!) {
      if (sample.at < lower || sample.at > now) continue;
      final double value = sample.value;
      if (topFirst == null || value > topFirst) {
        topSecond = topFirst;
        topSecondAt = topFirstAt;
        topFirst = value;
        topFirstAt = sample.at;
      } else if (topSecond == null || value > topSecond) {
        topSecond = value;
        topSecondAt = sample.at;
      }
    }
    final double? latest = _latest[metric];
    final ValueNotifier<MetricDisplay> notifier = _displays[metric]!;
    final MetricDisplay old = notifier.value;
    if (_quantize(metric, old.current) != _quantize(metric, latest) ||
        _quantize(metric, old.topFirst) != _quantize(metric, topFirst) ||
        _quantize(metric, old.topSecond) != _quantize(metric, topSecond)) {
      notifier.value = MetricDisplay(current: latest, topFirst: topFirst, topSecond: topSecond);
    }
    Duration? validUntil;
    if (topFirstAt != null) validUntil = topFirstAt + _window;
    if (topSecondAt != null) {
      final Duration candidate = topSecondAt + _window;
      if (validUntil == null || candidate < validUntil) validUntil = candidate;
    }
    _displayValidUntil[metric] = validUntil;
  }

  /// 显示精度量化：fps 取整数，其余保留 0.1，与 [formatMetricSummary] 一致。
  static int? _quantize(PerformanceMetric metric, double? value) {
    if (value == null) return null;
    return metric == PerformanceMetric.fps ? value.round() : (value * 10).round();
  }

  /// 仅按节流间隔发布脏摘要；配置/清空/sampleNow 传 force 立即发布。
  void _flushSummaries({required Duration current, required int mask, bool force = false}) {
    if (mask == 0) return;
    if (!force && current - _lastSummaryAt < performanceSummaryUpdateInterval) return;
    for (final PerformanceMetric metric in PerformanceMetric.values) {
      if (mask & (1 << metric.index) != 0) _updateDisplay(metric, current: current);
    }
    _dirtyMask &= ~mask;
    _lastSummaryAt = current;
  }

  void _scheduleLazyRepaint() {
    if (!_enabled || _disposed || _pendingFrameCallbackId != null) return;
    _pendingFrameCallbackId = _source.scheduleFrameCallback(
      (Duration _) {
        _pendingFrameCallbackId = null;
        if (_disposed || !_enabled) return;
        _flushSummaries(current: _clock.elapsed, mask: _dirtyMask);
        _revision++;
        _repaint.pulse();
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

  static List<PerformanceMetric> _orderedMetrics(Set<PerformanceMetric> metrics) =>
      List<PerformanceMetric>.unmodifiable(<PerformanceMetric>[
        for (final PerformanceMetric metric in PerformanceMetric.values)
          if (metrics.contains(metric)) metric,
      ]);

  static Duration _clampDuration(Duration value, Duration min, Duration max) {
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _detach();
    _enabled = false;
    _clearHistory();
    _dirtyMask = 0;
    for (final ValueNotifier<MetricDisplay> notifier in _displays.values) {
      notifier.dispose();
    }
    _enabledMetrics.dispose();
    _repaint.dispose();
    super.dispose();
  }
}

/// 画布重绘信号：只通知 RenderCustomPaint，不触发 widget 重建。
final class _RepaintSignal extends ChangeNotifier {
  void pulse() => notifyListeners();
}

/// 紧凑、非交互的性能叠图；放在页面内容层之上但用 [IgnorePointer] 穿透输入。
class FrameTimingChart extends StatelessWidget {
  const FrameTimingChart({super.key, required this.monitor, this.width = 224});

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
                border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.55)),
              ),
              child: Column(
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
                  ValueListenableBuilder<List<PerformanceMetric>>(
                    valueListenable: monitor.metricsListenable,
                    builder: (BuildContext context, List<PerformanceMetric> metrics, Widget? _) {
                      if (metrics.isEmpty) {
                        return Text(
                          '未选择指标',
                          style: text.labelSmall?.copyWith(color: colors.onSurfaceVariant),
                        );
                      }
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          for (final PerformanceMetric metric in metrics)
                            _MetricRow(
                              monitor: monitor,
                              metric: metric,
                              color: _metricColor(colors, metric),
                            ),
                        ],
                      );
                    },
                  ),
                ],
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
    required this.monitor,
    required this.metric,
    required this.color,
  });

  final FrameTimingMonitor monitor;
  final PerformanceMetric metric;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ValueListenableBuilder<MetricDisplay>(
            valueListenable: monitor.metricDisplay(metric),
            builder: (BuildContext context, MetricDisplay display, Widget? _) => Semantics(
              label: _semantics(metric, display),
              excludeSemantics: true,
              child: Row(
                children: <Widget>[
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 4),
                  Text(metric.label, style: text.labelSmall?.copyWith(color: colors.onSurface)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          formatMetricSummary(metric, display),
                          key: Key('performance-summary-${metric.name}'),
                          style: text.labelSmall?.copyWith(
                            color: display.current == null
                                ? colors.onSurfaceVariant
                                : colors.onSurface,
                            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 2),
          RepaintBoundary(
            child: SizedBox(
              key: Key('performance-curve-${metric.name}'),
              height: 28,
              child: CustomPaint(
                painter: _SparklinePainter(monitor: monitor, metric: metric, color: color),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 指标展示值：带单位；无数据为“—”，不伪造 0。
String formatMetricValue(PerformanceMetric metric, double? value) {
  if (value == null) return '—';
  final String suffix = switch (metric) {
    PerformanceMetric.cpu || PerformanceMetric.gpu => metric.unit,
    _ => ' ${metric.unit}',
  };
  return '${_formatMagnitude(metric, value)}$suffix';
}

/// 单行摘要：当前值与窗口内最高两值；无样本保持“—”，不伪造 0。
String formatMetricSummary(PerformanceMetric metric, MetricDisplay display) {
  final String current = formatMetricValue(metric, display.current);
  final double? first = display.topFirst;
  final String top;
  if (first == null) {
    top = '—';
  } else {
    final String suffix = switch (metric) {
      PerformanceMetric.cpu || PerformanceMetric.gpu => metric.unit,
      _ => ' ${metric.unit}',
    };
    final String firstText = _formatMagnitude(metric, first);
    final double? second = display.topSecond;
    top = second == null
        ? '$firstText$suffix'
        : '$firstText / ${_formatMagnitude(metric, second)}$suffix';
  }
  return '当前 $current · 最高 $top';
}

String _formatMagnitude(PerformanceMetric metric, double value) => switch (metric) {
      PerformanceMetric.fps => value.toStringAsFixed(0),
      _ => value.toStringAsFixed(1),
    };

String _semantics(PerformanceMetric metric, MetricDisplay display) {
  if (display.current == null && display.topFirst == null) {
    return metric == PerformanceMetric.gpu ? 'GPU 占用不可用' : '${metric.label}暂无数据';
  }
  final String summary = formatMetricSummary(metric, display);
  return switch (metric) {
    PerformanceMetric.cpu => 'CPU 进程占用（单核满载为 100%） $summary',
    PerformanceMetric.gpu => 'GPU 占用 $summary',
    _ => '${metric.label} $summary',
  };
}

Color _metricColor(ColorScheme colors, PerformanceMetric metric) => switch (metric) {
      PerformanceMetric.build => colors.primary,
      PerformanceMetric.raster => colors.tertiary,
      PerformanceMetric.fps => colors.secondary,
      PerformanceMetric.cpu => colors.error,
      PerformanceMetric.gpu => colors.inversePrimary,
    };

/// 时间戳映射到共享滑动窗口 `[now - window, now]` 的横向坐标。
double performanceTimeToX(
  Duration timestamp, {
  required Duration now,
  required Duration window,
  required double width,
}) {
  final int windowMicros = window.inMicroseconds;
  if (windowMicros <= 0) return width;
  final int offset = timestamp.inMicroseconds - (now.inMicroseconds - windowMicros);
  return offset / windowMicros * width;
}

/// 单指标满宽折线：按真实时间映射 x 轴、各自独立归一化 y 轴。
///
/// 通过 [repaint] 直接驱动画布重绘，不持有样本副本，也不触发 widget 重建。
class _SparklinePainter extends CustomPainter {
  _SparklinePainter({required this.monitor, required this.metric, required this.color})
      : super(repaint: monitor.repaintListenable);

  final FrameTimingMonitor monitor;
  final PerformanceMetric metric;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final Duration now = monitor.now;
    final Duration window = monitor.window;
    if (window <= Duration.zero) return;
    final Duration lower = now - window;
    final ListQueue<MetricSample> samples = monitor._history[metric]!;
    double? maxValue;
    for (final MetricSample sample in samples) {
      if (sample.at < lower || sample.at > now) continue;
      final double value = sample.value;
      if (maxValue == null || value > maxValue) maxValue = value;
    }
    if (maxValue == null) return;
    if (maxValue <= 0) maxValue = 1;
    maxValue *= 1.15;
    const double pad = 1.5;
    final double height = size.height - pad * 2;
    Offset? first;
    Path? path;
    int count = 0;
    for (final MetricSample sample in samples) {
      if (sample.at < lower || sample.at > now) continue;
      final double x =
          performanceTimeToX(sample.at, now: now, window: window, width: size.width);
      final double y = pad + height - (sample.value / maxValue).clamp(0.0, 1.0) * height;
      if (count == 0) {
        first = Offset(x, y);
      } else {
        path ??= Path()..moveTo(first!.dx, first.dy);
        path.lineTo(x, y);
      }
      count++;
    }
    if (count == 0) return;
    if (count == 1) {
      canvas.drawCircle(first!, 1.2, Paint()..color = color);
      return;
    }
    canvas.drawPath(
      path!,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) =>
      oldDelegate.monitor != monitor ||
      oldDelegate.metric != metric ||
      oldDelegate.color != color;
}
