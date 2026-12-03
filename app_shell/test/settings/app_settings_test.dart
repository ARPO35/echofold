import 'dart:convert';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/ui/diagnostics/frame_timing_monitor.dart';
import 'package:echofold_app/ui/settings/app_settings.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeSource implements FrameTimingsSource {
  final List<TimingsCallback> callbacks = <TimingsCallback>[];

  @override
  void addTimingsCallback(TimingsCallback callback) => callbacks.add(callback);

  @override
  void removeTimingsCallback(TimingsCallback callback) => callbacks.remove(callback);

  @override
  int scheduleFrameCallback(FrameCallback callback, {bool scheduleNewFrame = true}) => 1;

  @override
  void cancelFrameCallbackWithId(int id) {}
}

void main() {
  late EchoDatabase db;

  setUp(() => db = EchoDatabase.inMemory());

  tearDown(() => db.close());

  test('无 ui.settings.v1 时沿用旧默认：搓碟缓动开、性能关、构建/光栅', () async {
    final _FakeSource source = _FakeSource();
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: source));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scrubEasing, isTrue);
    expect(settings.performanceEnabled, isFalse);
    expect(settings.performanceMetrics, <PerformanceMetric>{
      PerformanceMetric.build,
      PerformanceMetric.raster,
    });
    expect(settings.performance.enabled, isFalse);
    expect(source.callbacks, isEmpty);
  });

  test('保存后新实例恢复选择，指标顺序与集合稳定', () async {
    final AppSettings first =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    await first.load();
    await first.setScrubEasing(false);
    await first.setPerformanceEnabled(true);
    await first.setPerformanceMetric(PerformanceMetric.gpu, true);
    await first.setPerformanceMetric(PerformanceMetric.build, false);
    first.dispose();

    final AppSettings second =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(second.dispose);
    await second.load();

    expect(second.scrubEasing, isFalse);
    expect(second.performanceEnabled, isTrue);
    expect(second.performanceMetrics, <PerformanceMetric>{
      PerformanceMetric.raster,
      PerformanceMetric.gpu,
    });
  });

  test('全部指标显式关闭也持久化，不被默认集合覆盖', () async {
    final AppSettings first =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    await first.load();
    await first.setPerformanceMetric(PerformanceMetric.build, false);
    await first.setPerformanceMetric(PerformanceMetric.raster, false);
    expect(first.performanceMetrics, isEmpty);
    first.dispose();

    final AppSettings second =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(second.dispose);
    await second.load();
    expect(second.performanceMetrics, isEmpty);
  });

  test('损坏或未知指标回退默认，不抛出', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'scrubEasing': 'bad',
              'performance': <String, Object?>{
                'enabled': 'bad',
                'metrics': <String>['bogus'],
              },
            }),
          ),
        );
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scrubEasing, isTrue);
    expect(settings.performanceEnabled, isFalse);
    expect(settings.performanceMetrics, <PerformanceMetric>{
      PerformanceMetric.build,
      PerformanceMetric.raster,
    });
  });

  test('搓碟缓动经 listenable 发布启动值与切换，持久化 false 可恢复', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{'scrubEasing': false}),
          ),
        );
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    // 启动加载把存储的 false 灌入运行时 listenable，界面据此即时更新。
    expect(settings.scrubEasingListenable.value, isFalse);
    expect(settings.scrubEasing, isFalse);

    bool fired = false;
    void listener() => fired = true;
    settings.scrubEasingListenable.addListener(listener);
    addTearDown(() => settings.scrubEasingListenable.removeListener(listener));

    await settings.setScrubEasing(true);
    expect(settings.scrubEasingListenable.value, isTrue);
    expect(fired, isTrue, reason: '切换应经 ValueListenable 通知订阅者');
  });
}
