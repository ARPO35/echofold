import 'dart:convert';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/ui/diagnostics/debug_log.dart';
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

final class _FakeTicker implements PerformanceRefreshTicker {
  bool active = false;
  Duration? interval;

  @override
  void start(Duration interval, VoidCallback onTick) {
    this.interval = interval;
    active = true;
  }

  @override
  void stop() => active = false;
}

void main() {
  late EchoDatabase db;

  setUp(() {
    db = EchoDatabase.inMemory();
    DebugLog.instance.configure(enabled: false);
  });

  tearDown(() async {
    DebugLog.instance.configure(enabled: false);
    await db.close();
  });

  test('无 ui.settings.v1 时沿用默认：惯性 100、TapeStop 180、性能关、日志关', () async {
    final _FakeSource source = _FakeSource();
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: source));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scratchConfig.dragInertiaMs, 100);
    expect(settings.scratchConfig.tapeStopMs, 180);
    expect(settings.performanceEnabled, isFalse);
    expect(settings.performanceMetrics, <PerformanceMetric>{
      PerformanceMetric.build,
      PerformanceMetric.raster,
    });
    expect(settings.performanceWindowMs, 3000);
    expect(settings.performanceRefresh60Hz, isFalse);
    expect(settings.performance.enabled, isFalse);
    expect(settings.performance.window, const Duration(seconds: 3));
    expect(settings.performance.refresh60Hz, isFalse);
    expect(source.callbacks, isEmpty);

    expect(settings.debugLogEnabled, isFalse);
    expect(settings.debugLogCategories, DebugLogCategory.values.toSet());
    for (final DebugLogCategory category in DebugLogCategory.values) {
      expect(settings.debugLogLevel(category), DebugLogLevel.info);
    }
    expect(DebugLog.instance.enabled, isFalse);
    for (final DebugLogCategory category in DebugLogCategory.values) {
      expect(DebugLog.instance.isCategoryEnabled(category), isFalse,
          reason: '总开关关闭时没有分类处于启用状态');
    }
  });

  test('保存后新实例恢复搓碟、性能与日志选择', () async {
    final _FakeTicker firstTicker = _FakeTicker();
    final AppSettings first = AppSettings(
      db,
      performance: FrameTimingMonitor(source: _FakeSource(), refreshTicker: firstTicker),
    );
    await first.load();
    await first.setScratchDragInertiaMs(250);
    await first.setScratchTapeStopMs(500);
    await first.setPerformanceEnabled(true);
    await first.setPerformanceMetric(PerformanceMetric.gpu, true);
    await first.setPerformanceMetric(PerformanceMetric.build, false);
    await first.setPerformanceWindowMs(7500);
    await first.setPerformanceRefresh60Hz(true);
    expect(first.performance.window, const Duration(milliseconds: 7500));
    expect(first.performance.refresh60Hz, isTrue);
    expect(firstTicker.active, isTrue);
    await first.setDebugLogEnabled(true);
    await first.setDebugLogCategory(DebugLogCategory.asr, false);
    await first.setDebugLogLevel(DebugLogCategory.recording, DebugLogLevel.warning);
    first.dispose();
    expect(firstTicker.active, isFalse, reason: '销毁设置应取消刷新定时器');

    final _FakeTicker secondTicker = _FakeTicker();
    final AppSettings second = AppSettings(
      db,
      performance: FrameTimingMonitor(source: _FakeSource(), refreshTicker: secondTicker),
    );
    addTearDown(second.dispose);
    await second.load();

    expect(second.scratchConfig.dragInertiaMs, 250);
    expect(second.scratchConfig.tapeStopMs, 500);
    expect(second.performanceEnabled, isTrue);
    expect(second.performanceMetrics, <PerformanceMetric>{
      PerformanceMetric.raster,
      PerformanceMetric.gpu,
    });
    expect(second.performanceWindowMs, 7500);
    expect(second.performanceRefresh60Hz, isTrue);
    expect(second.performance.window, const Duration(milliseconds: 7500));
    expect(second.performance.refresh60Hz, isTrue);
    expect(secondTicker.active, isTrue, reason: '持久化开启时启动刷新');
    expect(second.debugLogEnabled, isTrue);
    expect(second.debugLogCategories, isNot(contains(DebugLogCategory.asr)));
    expect(second.debugLogLevel(DebugLogCategory.recording), DebugLogLevel.warning);
    expect(DebugLog.instance.enabled, isTrue);
    expect(DebugLog.instance.thresholds, <DebugLogCategory, DebugLogLevel>{
      for (final DebugLogCategory category in DebugLogCategory.values)
        if (category != DebugLogCategory.asr)
          category: category == DebugLogCategory.recording
              ? DebugLogLevel.warning
              : DebugLogLevel.info,
    });
  });

  test('旧 scrubEasing=false 迁移为惯性 0 ms，TapeStop 保持独立默认 180', () async {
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

    expect(settings.scratchConfig.dragInertiaMs, 0);
    expect(settings.scratchConfig.tapeStopMs, 180);
  });

  test('旧 scrubEasing=true 迁移为默认惯性 100 ms', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{'scrubEasing': true}),
          ),
        );
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scratchConfig.dragInertiaMs, 100);
    expect(settings.scratchConfig.tapeStopMs, 180);
  });

  test('越界时长收敛到 0–300 / 0–600，未知日志项逐项回退', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'scratch': <String, Object?>{
                'dragInertiaMs': -40,
                'tapeStopMs': 9999,
              },
              'logging': <String, Object?>{
                'enabled': 'bad',
                'categories': <String>['bogus'],
                'levels': <String, Object?>{'asr': 'loud'},
              },
            }),
          ),
        );
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scratchConfig.dragInertiaMs, 0);
    expect(settings.scratchConfig.tapeStopMs, AppSettings.maxTapeStopMs);
    expect(settings.debugLogEnabled, isFalse);
    expect(settings.debugLogCategories, DebugLogCategory.values.toSet());
    expect(settings.debugLogLevel(DebugLogCategory.asr), DebugLogLevel.info);
  });

  test('性能窗口时长默认 3 秒、夹在 1–10 秒、持久化且兼容缺字段旧数据', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'performance': <String, Object?>{
                'enabled': false,
                'metrics': <String>['build'],
                'windowMs': 200,
                'refresh60Hz': 'bad',
              },
            }),
          ),
        );
    final AppSettings low = AppSettings(
      db,
      performance: FrameTimingMonitor(source: _FakeSource(), refreshTicker: _FakeTicker()),
    );
    addTearDown(low.dispose);
    await low.load();
    expect(low.performanceWindowMs, AppSettings.minPerformanceWindowMs);
    expect(low.performanceRefresh60Hz, isFalse);
    expect(low.performance.window, const Duration(seconds: 1));

    await low.setPerformanceWindowMs(20000);
    expect(low.performanceWindowMs, AppSettings.maxPerformanceWindowMs);
    expect(low.performance.window, const Duration(seconds: 10));
    await low.setPerformanceWindowMs(-5);
    expect(low.performanceWindowMs, AppSettings.minPerformanceWindowMs);
    await low.setPerformanceWindowMs(7000);
    await low.setPerformanceRefresh60Hz(true);
    expect(low.performance.window, const Duration(milliseconds: 7000));
    expect(low.performance.refresh60Hz, isTrue);
    low.dispose();

    final AppSettings restored = AppSettings(
      db,
      performance: FrameTimingMonitor(source: _FakeSource(), refreshTicker: _FakeTicker()),
    );
    addTearDown(restored.dispose);
    await restored.load();
    expect(restored.performanceWindowMs, 7000);
    expect(restored.performanceRefresh60Hz, isTrue);
    expect(restored.performance.window, const Duration(milliseconds: 7000));
    expect(restored.performance.refresh60Hz, isTrue);

    // 旧数据只有 enabled/metrics，没有窗口与刷新字段时回退默认值。
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'performance': <String, Object?>{
                'enabled': true,
                'metrics': <String>['build'],
              },
            }),
          ),
        );
    final AppSettings legacy = AppSettings(
      db,
      performance: FrameTimingMonitor(source: _FakeSource(), refreshTicker: _FakeTicker()),
    );
    addTearDown(legacy.dispose);
    await legacy.load();
    expect(legacy.performanceWindowMs, AppSettings.defaultPerformanceWindowMs);
    expect(legacy.performanceRefresh60Hz, isFalse);
    expect(legacy.performance.window, const Duration(seconds: 3));
    expect(legacy.performance.refresh60Hz, isFalse);
  });

  test('显式空日志分类也持久化，不被默认集合覆盖', () async {
    final AppSettings first =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    await first.load();
    for (final DebugLogCategory category in DebugLogCategory.values) {
      await first.setDebugLogCategory(category, false);
    }
    expect(first.debugLogCategories, isEmpty);
    first.dispose();

    final AppSettings second =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(second.dispose);
    await second.load();
    expect(second.debugLogCategories, isEmpty);
  });

  test('搓碟参数经 listenable 发布启动值与调节，持久化值可恢复', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'scratch': <String, Object?>{
                'dragInertiaMs': 0,
                'tapeStopMs': 420,
              },
            }),
          ),
        );
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    expect(settings.scratchConfigListenable.value.dragInertiaMs, 0);
    expect(settings.scratchConfigListenable.value.tapeStopMs, 420);

    int fired = 0;
    void listener() => fired++;
    settings.scratchConfigListenable.addListener(listener);
    addTearDown(() => settings.scratchConfigListenable.removeListener(listener));

    await settings.setScratchDragInertiaMs(180);
    await settings.setScratchTapeStopMs(600);
    expect(settings.scratchConfigListenable.value.dragInertiaMs, 180);
    expect(settings.scratchConfigListenable.value.tapeStopMs, 600);
    expect(fired, 2, reason: '两次调节都应经 ValueListenable 通知播放模块');
  });

  test('日志配置只把选中分类交给 DebugLog，并按等级阈值过滤', () async {
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();
    await settings.setDebugLogEnabled(true);
    await settings.setDebugLogLevel(DebugLogCategory.recording, DebugLogLevel.warning);
    await settings.setDebugLogCategory(DebugLogCategory.asr, false);

    DebugLog.instance.clear();
    DebugLog.instance.write(DebugLogCategory.recording, DebugLogLevel.info, 'dropped');
    DebugLog.instance.write(DebugLogCategory.recording, DebugLogLevel.warning, 'kept');
    DebugLog.instance.write(DebugLogCategory.asr, DebugLogLevel.error, 'dropped-asr');

    final List<DebugLogEntry> entries = DebugLog.instance.recentEntries();
    expect(entries, hasLength(1));
    expect(entries.single.message, 'kept');
  });

  test('持久化开启日志后，加载本身会记录数据边界事件', () async {
    await db.into(db.settings).insertOnConflictUpdate(
          SettingRow(
            settingKey: AppSettings.storageKey,
            settingValue: jsonEncode(<String, Object?>{
              'logging': <String, Object?>{
                'enabled': true,
                'categories': <String>['data'],
                'levels': <String, String>{'data': 'info'},
              },
            }),
          ),
        );
    DebugLog.instance.clear();
    final AppSettings settings =
        AppSettings(db, performance: FrameTimingMonitor(source: _FakeSource()));
    addTearDown(settings.dispose);
    await settings.load();

    final List<DebugLogEntry> entries = DebugLog.instance.recentEntries();
    expect(
      entries.any((DebugLogEntry e) =>
          e.category == DebugLogCategory.data && e.message == 'settings.loaded'),
      isTrue,
      reason: '配置生效后应能观察到真实的数据读取事件',
    );
  });
}
