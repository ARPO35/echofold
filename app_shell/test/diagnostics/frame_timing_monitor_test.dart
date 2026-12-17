import 'package:echofold_app/ui/diagnostics/frame_timing_monitor.dart';
import 'package:flutter/material.dart';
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

final class _FakeTicker implements PerformanceRefreshTicker {
  bool active = false;
  Duration? interval;
  VoidCallback? _onTick;
  int starts = 0;
  int stops = 0;

  @override
  void start(Duration interval, VoidCallback onTick) {
    starts++;
    this.interval = interval;
    _onTick = onTick;
    active = true;
  }

  @override
  void stop() {
    stops++;
    active = false;
    _onTick = null;
  }

  void tick() {
    if (active) _onTick?.call();
  }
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
    expect(monitor.history(PerformanceMetric.build), hasLength(1));

    monitor.setEnabled(false);
    expect(monitor.enabled, isFalse);
    expect(source.callbacks, isEmpty);
    expect(monitor.history(PerformanceMetric.build), isEmpty);
  });

  test('样本带时钟时间戳并覆盖超过 60 个样本的窗口，超出最大窗口后裁剪', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});

    for (int i = 0; i < 120; i++) {
      clock.advance(const Duration(milliseconds: 25));
      source.emit(<FrameTiming>[_timing(buildMs: i.toDouble())]);
    }
    expect(monitor.samplesFor(PerformanceMetric.build), hasLength(120),
        reason: '按时间保留，不因旧容量 60 截断');
    expect(monitor.samplesFor(PerformanceMetric.build).first.at, const Duration(milliseconds: 25));
    expect(monitor.samplesFor(PerformanceMetric.build).last.at, const Duration(milliseconds: 3000));

    clock.advance(const Duration(seconds: 11));
    source.emit(<FrameTiming>[_timing(buildMs: 7)]);
    expect(monitor.samplesFor(PerformanceMetric.build), hasLength(1));
    expect(monitor.samplesFor(PerformanceMetric.build).single.at, const Duration(seconds: 14));
    expect(monitor.samplesFor(PerformanceMetric.build).single.value, closeTo(7, 0.001));
  });

  test('样本只安排一次搭自然帧的回调并去重，不自激造帧', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, refreshTicker: _FakeTicker());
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
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.setEnabled(true);
    source.emit(<FrameTiming>[_timing()]);
    expect(source.scheduledCallbacks, hasLength(1));

    monitor.setEnabled(false);
    expect(source.cancelled, hasLength(1));
  });

  test('销毁移除回调并解绑', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, refreshTicker: _FakeTicker());
    monitor.setEnabled(true);
    expect(source.callbacks, hasLength(1));
    monitor.dispose();
    expect(source.callbacks, isEmpty);
  });

  test('指标独立开关：关闭光栅不影响构建，关掉两者后不再注册帧时间回调', () {
    final _FakeSource source = _FakeSource();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, refreshTicker: _FakeTicker());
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
    final FrameTimingMonitor monitor = FrameTimingMonitor(
      source: source,
      clock: clock,
      probe: _FakeProbe(),
      refreshTicker: _FakeTicker(),
    );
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
    expect(monitor.samplesFor(PerformanceMetric.fps).single.at, const Duration(seconds: 1));

    monitor.setMetricEnabled(PerformanceMetric.fps, false);
    expect(source.cancelled, contains(4), reason: '关闭帧率应取消未执行的帧回调');
  });

  test('CPU/GPU 只记录真实读数；GPU 不可读保持空显示值', () {
    final _FakeProbe probe = _FakeProbe();
    final FrameTimingMonitor monitor = FrameTimingMonitor(
      source: _FakeSource(),
      probe: probe,
      clock: _FakeClock(),
      refreshTicker: _FakeTicker(),
    );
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
    expect(monitor.topTwo(PerformanceMetric.gpu), isEmpty);
    expect(formatMetricValue(PerformanceMetric.gpu, monitor.value(PerformanceMetric.gpu)), '—');

    probe.gpu = 0;
    monitor.sampleNow();
    expect(monitor.value(PerformanceMetric.gpu), 0);
    expect(formatMetricValue(PerformanceMetric.gpu, 0), '0.0%');
  });

  test('总开关关闭后不再采样，单指标值清空', () {
    final _FakeSource source = _FakeSource();
    final _FakeProbe probe = _FakeProbe()..cpu = 10;
    final FrameTimingMonitor monitor = FrameTimingMonitor(
      source: source,
      probe: probe,
      clock: _FakeClock(),
      refreshTicker: _FakeTicker(),
    );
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

  test('窗口时长夹在 1–10 秒，Top2 只取窗口内真实样本并排除过期值', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});

    expect(monitor.window, const Duration(seconds: 3));
    monitor.setWindow(const Duration(milliseconds: 100));
    expect(monitor.window, const Duration(seconds: 1));
    monitor.setWindow(const Duration(seconds: 30));
    expect(monitor.window, const Duration(seconds: 10));
    monitor.setWindow(const Duration(seconds: 3));

    expect(monitor.topTwo(PerformanceMetric.build), isEmpty);
    expect(formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
        '当前 — · 最高 —');

    source.emit(<FrameTiming>[_timing(buildMs: 100)]);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 20)]);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 10)]);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 15)]);

    expect(monitor.topTwo(PerformanceMetric.build), <double>[100, 20]);
    source.fireScheduled(0);
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 15.0 ms · 最高 100.0 / 20.0 ms',
    );

    // 前进 1 秒后，t=0 的 100 已滑出 3 秒窗口，不能继续出现在最高两值中。
    clock.advance(const Duration(seconds: 1));
    expect(monitor.topTwo(PerformanceMetric.build), <double>[20, 15]);
    source.emit(<FrameTiming>[_timing(buildMs: 5)]);
    source.fireScheduled(1);
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 5.0 ms · 最高 20.0 / 15.0 ms',
    );

    // 缩小到 1 秒窗口后仅 t=3 与 t=4 仍在窗口内。
    monitor.setWindow(const Duration(seconds: 1));
    expect(monitor.topTwo(PerformanceMetric.build), <double>[15, 5]);
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 5.0 ms · 最高 15.0 / 5.0 ms',
    );
  });

  test('所有曲线共享按真实时间映射的 x 轴', () {
    const Duration window = Duration(seconds: 3);
    const Duration now = Duration(seconds: 5);
    const double width = 300;
    expect(performanceTimeToX(const Duration(seconds: 2), now: now, window: window, width: width), 0);
    expect(performanceTimeToX(const Duration(seconds: 3), now: now, window: window, width: width), 100);
    expect(performanceTimeToX(const Duration(milliseconds: 3500), now: now, window: window, width: width),
        150);
    expect(performanceTimeToX(const Duration(seconds: 5), now: now, window: window, width: width), width);

    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(
      enabled: true,
      metrics: <PerformanceMetric>{PerformanceMetric.build, PerformanceMetric.raster},
    );
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 24, rasterMs: 12)]);
    final MetricSample buildSample = monitor.samplesFor(PerformanceMetric.build).single;
    final MetricSample rasterSample = monitor.samplesFor(PerformanceMetric.raster).single;
    expect(buildSample.at, rasterSample.at);
    expect(
      performanceTimeToX(buildSample.at, now: clock.elapsed, window: monitor.window, width: width),
      performanceTimeToX(rasterSample.at, now: clock.elapsed, window: monitor.window, width: width),
    );
  });

  test('60Hz 刷新默认关闭，仅触发画布重绘并在关闭/总开关/销毁时取消', () {
    final _FakeTicker ticker = _FakeTicker();
    final FrameTimingMonitor monitor = FrameTimingMonitor(
      source: _FakeSource(),
      clock: _FakeClock(),
      refreshTicker: ticker,
    );
    addTearDown(monitor.dispose);

    expect(monitor.refresh60Hz, isFalse);
    expect(ticker.active, isFalse);

    monitor.setRefresh60Hz(true);
    expect(ticker.active, isFalse, reason: '总开关关闭时不启动刷新');
    monitor.setEnabled(true);
    expect(ticker.active, isTrue);
    expect(ticker.interval, performanceRefreshInterval);
    expect(performanceRefreshInterval, const Duration(milliseconds: 16));

    int changes = 0;
    int displayChanges = 0;
    int repaints = 0;
    monitor.addListener(() => changes++);
    monitor.metricDisplay(PerformanceMetric.build).addListener(() => displayChanges++);
    monitor.repaintListenable.addListener(() => repaints++);

    ticker.tick();
    expect(repaints, 1);
    expect(changes, 0, reason: '60Hz tick 不触发 ChangeNotifier 重建');
    expect(displayChanges, 0, reason: '摘要未变化时不通知文字层');

    monitor.setRefresh60Hz(false);
    expect(ticker.active, isFalse);
    ticker.tick();
    expect(repaints, 1, reason: '关闭后立即取消，后续不再重绘');

    monitor.setRefresh60Hz(true);
    expect(ticker.active, isTrue);
    monitor.setEnabled(false);
    expect(ticker.active, isFalse, reason: '总开关关闭立即取消');
    monitor.setEnabled(true);
    expect(ticker.active, isTrue);
    monitor.dispose();
    expect(ticker.active, isFalse, reason: '销毁不得残留 Timer/Ticker');
  });

  test('摘要更新按 100ms 节流，显示值变化延迟到下一次帧回调', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});

    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 10)]);
    source.fireScheduled(0);
    expect(monitor.metricDisplay(PerformanceMetric.build).value.current, 10);

    int summaryChanges = 0;
    int repaints = 0;
    monitor.metricDisplay(PerformanceMetric.build).addListener(() => summaryChanges++);
    monitor.repaintListenable.addListener(() => repaints++);

    clock.advance(const Duration(milliseconds: 50));
    source.emit(<FrameTiming>[_timing(buildMs: 20)]);
    source.fireScheduled(1);
    expect(repaints, 1, reason: '画布仍每帧重绘');
    expect(summaryChanges, 0, reason: '未到 100ms 不更新摘要');
    expect(formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
        '当前 10.0 ms · 最高 10.0 ms');

    clock.advance(const Duration(milliseconds: 49));
    source.emit(<FrameTiming>[_timing(buildMs: 30)]);
    source.fireScheduled(2);
    expect(repaints, 2);
    expect(summaryChanges, 0, reason: '99ms 仍小于节流间隔');

    clock.advance(const Duration(milliseconds: 2));
    source.emit(<FrameTiming>[_timing(buildMs: 40)]);
    source.fireScheduled(3);
    expect(repaints, 3);
    expect(summaryChanges, 1, reason: '超过 100ms 后下一次帧回调才发布');
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 40.0 ms · 最高 40.0 / 30.0 ms',
    );
  });

  test('60Hz tick 也遵守摘要节流，并在到间隔后刷新显示值', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final _FakeTicker ticker = _FakeTicker();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: ticker);
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});
    monitor.setRefresh60Hz(true);

    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 10)]);
    source.fireScheduled(0);

    int summaryChanges = 0;
    int repaints = 0;
    monitor.metricDisplay(PerformanceMetric.build).addListener(() => summaryChanges++);
    monitor.repaintListenable.addListener(() => repaints++);

    clock.advance(const Duration(milliseconds: 50));
    source.emit(<FrameTiming>[_timing(buildMs: 20)]);
    ticker.tick();
    expect(repaints, 1);
    expect(summaryChanges, 0);

    clock.advance(const Duration(milliseconds: 60));
    ticker.tick();
    expect(repaints, 2);
    expect(summaryChanges, 1);
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 20.0 ms · 最高 20.0 / 10.0 ms',
    );
    monitor.setRefresh60Hz(false);
  });

  test('窗口、指标开关与总开关配置变化同步立即刷新摘要，不受节流阻塞', () {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(
      enabled: true,
      metrics: <PerformanceMetric>{PerformanceMetric.build, PerformanceMetric.raster},
    );

    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 50, rasterMs: 8)]);
    source.fireScheduled(0);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 20, rasterMs: 4)]);
    source.fireScheduled(1);
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 20.0 ms · 最高 50.0 / 20.0 ms',
    );

    // 距上次摘要更新仅 10ms，窗口配置变化仍应立即刷新。
    clock.advance(const Duration(milliseconds: 10));
    monitor.setWindow(const Duration(seconds: 1));
    expect(
      formatMetricSummary(PerformanceMetric.build, monitor.metricDisplay(PerformanceMetric.build).value),
      '当前 20.0 ms · 最高 20.0 ms',
    );
    expect(
      formatMetricSummary(PerformanceMetric.raster, monitor.metricDisplay(PerformanceMetric.raster).value),
      '当前 4.0 ms · 最高 4.0 ms',
    );

    // 指标开关立即清空被停用指标的摘要。
    clock.advance(const Duration(milliseconds: 10));
    monitor.setMetricEnabled(PerformanceMetric.raster, false);
    expect(monitor.metricDisplay(PerformanceMetric.raster).value, const MetricDisplay());
    expect(monitor.enabledMetrics, <PerformanceMetric>{PerformanceMetric.build});

    // 总开关关闭立即清空全部摘要。
    clock.advance(const Duration(milliseconds: 10));
    monitor.setEnabled(false);
    expect(monitor.metricDisplay(PerformanceMetric.build).value, const MetricDisplay());
    expect(monitor.metricDisplay(PerformanceMetric.raster).value, const MetricDisplay());
  });

  testWidgets('亚显示精度抖动不触发摘要通知与 Text 重建，画布仍每帧重绘', (WidgetTester tester) async {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});

    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 12.30)]);
    source.fireScheduled(0);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 12.28)]);
    source.fireScheduled(1);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: FrameTimingChart(monitor: monitor, width: 240)),
      ),
    ));
    await tester.pump();
    final Finder summary = find.byKey(const Key('performance-summary-build'));
    final Text before = tester.widget<Text>(summary);
    expect(before.data, '当前 12.3 ms · 最高 12.3 / 12.3 ms');

    int displayChanges = 0;
    int repaints = 0;
    monitor.metricDisplay(PerformanceMetric.build).addListener(() => displayChanges++);
    monitor.repaintListenable.addListener(() => repaints++);

    // 12.30 → 12.31 只改变显示精度之外的第 2 位小数。
    clock.advance(const Duration(milliseconds: 200));
    source.emit(<FrameTiming>[_timing(buildMs: 12.31)]);
    source.fireScheduled(2);
    expect(repaints, 1, reason: '画布重绘不受摘要精度/节流影响');
    expect(displayChanges, 0, reason: '亚显示精度变化不通知摘要');
    await tester.pump();
    expect(identical(tester.widget<Text>(summary), before), isTrue,
        reason: 'Text 不应因原始数值微抖动重建');
    expect(tester.widget<Text>(summary).data, '当前 12.3 ms · 最高 12.3 / 12.3 ms');

    clock.advance(const Duration(milliseconds: 200));
    source.emit(<FrameTiming>[_timing(buildMs: 12.26)]);
    source.fireScheduled(3);
    expect(repaints, 2);
    expect(displayChanges, 0);
    await tester.pump();
    expect(identical(tester.widget<Text>(summary), before), isTrue);
  });

  testWidgets('每条指标曲线横向铺满窗口内宽，摘要显示当前与最高两值', (WidgetTester tester) async {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: _FakeTicker());
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});

    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 24.5)]);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 19.8)]);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 12.3)]);
    source.fireScheduled(0);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: FrameTimingChart(monitor: monitor, width: 240)),
      ),
    ));
    await tester.pump();

    expect(find.text('当前 12.3 ms · 最高 24.5 / 19.8 ms'), findsOneWidget);
    final Rect chart = tester.getRect(find.byKey(const Key('frame-timing-chart')));
    final Rect curve = tester.getRect(find.byKey(const Key('performance-curve-build')));
    expect(curve.height, inInclusiveRange(26, 32));
    expect(curve.width, closeTo(chart.width - 18, 2), reason: '曲线横向铺满窗口内宽');
    expect(curve.left, greaterThanOrEqualTo(chart.left + 7));
    expect(curve.right, lessThanOrEqualTo(chart.right - 7));
  });

  testWidgets('60Hz 刷新只重绘画布，不重建摘要文字', (WidgetTester tester) async {
    final _FakeSource source = _FakeSource();
    final _FakeClock clock = _FakeClock();
    final _FakeTicker ticker = _FakeTicker();
    final FrameTimingMonitor monitor =
        FrameTimingMonitor(source: source, clock: clock, refreshTicker: ticker);
    addTearDown(monitor.dispose);
    monitor.configure(enabled: true, metrics: <PerformanceMetric>{PerformanceMetric.build});
    monitor.setRefresh60Hz(true);
    clock.advance(const Duration(seconds: 1));
    source.emit(<FrameTiming>[_timing(buildMs: 5)]);
    source.fireScheduled(0);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: FrameTimingChart(monitor: monitor, width: 240)),
      ),
    ));
    await tester.pump();

    final Finder summary = find.byKey(const Key('performance-summary-build'));
    final Text before = tester.widget<Text>(summary);
    expect(before.data, '当前 5.0 ms · 最高 5.0 ms');
    final int revision = monitor.revision;
    int repaints = 0;
    int changes = 0;
    monitor.repaintListenable.addListener(() => repaints++);
    monitor.addListener(() => changes++);

    clock.advance(const Duration(milliseconds: 16));
    ticker.tick();
    expect(repaints, 1);
    expect(changes, 0);
    expect(monitor.revision, revision);

    await tester.pump();
    expect(identical(tester.widget<Text>(summary), before), isTrue,
        reason: '60Hz 刷新只让 CustomPainter 重绘，不重建 Text/Row');
    monitor.setRefresh60Hz(false);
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
