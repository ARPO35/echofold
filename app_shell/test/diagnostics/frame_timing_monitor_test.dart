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
}
