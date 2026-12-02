import 'package:echofold_app/ui/diagnostics/frame_timing_monitor.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeSource implements FrameTimingsSource {
  final List<TimingsCallback> callbacks = <TimingsCallback>[];
  final List<bool> scheduleNewFrameFlags = <bool>[];
  final List<FrameCallback> scheduledCallbacks = <FrameCallback>[];
  final List<int> cancelled = <int>[];
  int _nextId = 1;

  @override
  void addTimingsCallback(TimingsCallback callback) => callbacks.add(callback);

  @override
  void removeTimingsCallback(TimingsCallback callback) => callbacks.remove(callback);

  @override
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true}) {
    scheduledCallbacks.add(callback);
    scheduleNewFrameFlags.add(scheduleNewFrame);
    return _nextId++;
  }

  @override
  void cancelFrameCallbackWithId(int id) => cancelled.add(id);

  void emit(List<FrameTiming> timings) {
    for (final TimingsCallback callback in List<TimingsCallback>.of(callbacks)) {
      callback(timings);
    }
  }

  void fireScheduled(int index) => scheduledCallbacks[index](Duration.zero);
}

FrameTiming _timing({double buildMs = 1, double rasterMs = 1}) => FrameTiming(
      vsyncStart: 0,
      buildStart: 1000,
      buildFinish: 1000 + (buildMs * 1000).round(),
      rasterStart: 0,
      rasterFinish: (rasterMs * 1000).round(),
      rasterFinishWallTime: 0,
    );

void main() {
  test('默认关闭不注册回调，开启注册、关闭解绑并清空缓冲', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(source: source);
    addTearDown(monitor.dispose);

    expect(monitor.enabled, isFalse);
    expect(source.callbacks, isEmpty);

    monitor.setEnabled(true);
    expect(monitor.enabled, isTrue);
    expect(source.callbacks, hasLength(1));

    source.emit(<FrameTiming>[_timing()]);
    expect(monitor.samples, hasLength(1));

    monitor.setEnabled(false);
    expect(monitor.enabled, isFalse);
    expect(source.callbacks, isEmpty);
    expect(monitor.samples, isEmpty);
  });

  test('环形缓冲固定容量，只保留最新样本', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(capacity: 5, source: source);
    addTearDown(monitor.dispose);
    monitor.setEnabled(true);

    source.emit(<FrameTiming>[
      for (int i = 1; i <= 8; i++) _timing(buildMs: i.toDouble(), rasterMs: i.toDouble()),
    ]);

    expect(monitor.samples, hasLength(5));
    expect(monitor.samples.first.buildMs, closeTo(4, 0.01));
    expect(monitor.samples.last.buildMs, closeTo(8, 0.01));
    expect(monitor.samples.last.rasterMs, closeTo(8, 0.01));
  });

  test('样本只安排一次搭自然帧的回调并去重，不自激造帧', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(source: source);
    addTearDown(monitor.dispose);
    int notifications = 0;
    monitor.addListener(() => notifications++);
    monitor.setEnabled(true);

    // 空闲：没有样本就不安排任何回调。
    expect(source.scheduledCallbacks, isEmpty);

    source.emit(<FrameTiming>[_timing()]);
    source.emit(<FrameTiming>[_timing()]);
    expect(source.scheduledCallbacks, hasLength(1), reason: '重复样本必须去重');
    expect(source.scheduleNewFrameFlags.single, isFalse,
        reason: '只搭下一次自然帧，不能 scheduleNewFrame:true 自激');
    expect(notifications, 0, reason: '通知应在帧回调里发生，而不是收到样本时');

    source.fireScheduled(0);
    expect(notifications, 1);

    source.emit(<FrameTiming>[_timing()]);
    expect(source.scheduledCallbacks, hasLength(2), reason: '上一帧回调完成后可再次安排');
  });

  test('关闭时取消尚未执行的帧回调', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(source: source);
    addTearDown(monitor.dispose);
    monitor.setEnabled(true);
    source.emit(<FrameTiming>[_timing()]);
    expect(source.scheduledCallbacks, hasLength(1));

    monitor.setEnabled(false);
    expect(source.cancelled, hasLength(1));
  });

  test('销毁移除回调并解绑', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(source: source);
    monitor.setEnabled(true);
    expect(source.callbacks, hasLength(1));
    monitor.dispose();
    expect(source.callbacks, isEmpty);
  });

  test('指标独立开关：关闭光栅不影响构建，关掉两者后不再注册帧时间回调', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor = FrameTimingMonitor(source: source);
    addTearDown(monitor.dispose);
    monitor.setEnabled(true);
    source.emit(<FrameTiming>[_timing(buildMs: 4, rasterMs: 8)]);
    expect(monitor.history(PerformanceMetric.build), <double>[4]);
    expect(monitor.history(PerformanceMetric.raster), <double>[8]);

    monitor.setMetricEnabled(PerformanceMetric.raster, false);
    source.emit(<FrameTiming>[_timing(buildMs: 6, rasterMs: 10)]);
    expect(monitor.history(PerformanceMetric.build), <double>[4, 6]);
    expect(monitor.history(PerformanceMetric.raster), isEmpty);
    expect(source.callbacks, hasLength(1));

    monitor.setMetricEnabled(PerformanceMetric.build, false);
    expect(source.callbacks, isEmpty, reason: '两项都关后不注册帧时间回调');
  });

  test('帧生产计数得出应用帧率，关闭帧率后取消待执行帧回调', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, probe: _FakeProbe());
    addTearDown(monitor.dispose);
    monitor.configure(
      enabled: true,
      metrics: <PerformanceMetric>{PerformanceMetric.fps},
    );
    expect(source.scheduledCallbacks, hasLength(1));
    for (int i = 0; i < 3; i++) {
      source.fireScheduled(i);
    }
    expect(source.scheduledCallbacks, hasLength(4), reason: '回调里只搭下一次自然帧');
    clock.advance(const Duration(seconds: 1));
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.fps), closeTo(3, 0.001));
    expect(monitor.history(PerformanceMetric.fps).single, closeTo(3, 0.001));

    monitor.setMetricEnabled(PerformanceMetric.fps, false);
    expect(source.cancelled, contains(4), reason: '关闭帧率应取消未执行的帧回调');
  });

  test('CPU/GPU 只记录真实读数；GPU 不可读保持空显示值', () {
    final _FakeProbe probe = _FakeProbe();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: _FakeSource(), probe: probe, clock: _FakeClock());
    addTearDown(monitor.dispose);
    monitor.configure(
      enabled: true,
      metrics: <PerformanceMetric>{PerformanceMetric.cpu, PerformanceMetric.gpu},
    );

    probe
      ..cpu = 12.5
      ..gpu = null;
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.cpu), 12.5);
    expect(monitor.value(PerformanceMetric.gpu), isNull);
    expect(monitor.history(PerformanceMetric.gpu), isEmpty);
    expect(formatMetricValue(PerformanceMetric.gpu, monitor.value(PerformanceMetric.gpu)), '—');

    probe.gpu = 0;
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.gpu), 0);
    expect(formatMetricValue(PerformanceMetric.gpu, 0), '0.0%');
  });

  test('总开关关闭后不再采样，单指标值清空', () {
    final _FakeSource source = _FakeSource();
    final _FakeProbe probe = _FakeProbe()..cpu = 10;
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, probe: probe, clock: _FakeClock());
    addTearDown(monitor.dispose);
    monitor.configure(
      enabled: true,
      metrics: <PerformanceMetric>{PerformanceMetric.cpu},
    );
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.cpu), 10);

    monitor.setEnabled(false);
    expect(monitor.value(PerformanceMetric.cpu), isNull);
    expect(monitor.enabledMetrics, <PerformanceMetric>{PerformanceMetric.cpu});
    probe.cpu = 99;
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.cpu), isNull, reason: '关闭后绝不采样');
  });
}

final class _FakeProbe implements PerformanceProbe {
  double? cpu;
  double? gpu;
  int resets = 0;

  @override
  double? cpuPercent() => cpu;

  @override
  double? gpuPercent() => gpu;

  @override
  void reset() => resets++;
}

final class _FakeClock implements PerformanceClock {
  Duration _elapsed = Duration.zero;

  @override
  Duration get elapsed => _elapsed;

  void advance(Duration delta) => _elapsed += delta;

  @override
  void reset() => _elapsed = Duration.zero;
}
