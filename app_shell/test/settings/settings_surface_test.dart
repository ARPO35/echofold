import 'dart:convert';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/ui/diagnostics/debug_log.dart';
import 'package:echofold_app/ui/diagnostics/frame_timing_monitor.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/settings/app_settings.dart';
import 'package:echofold_app/ui/settings/settings_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import '../recording/app_test_harness.dart';
import '../recording/fake_recording_platform.dart';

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
  testWidgets('设置顶层五分类可进入，回放含惯性/TapeStop，调试含日志/性能/诊断/导出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final FakeRecordingPlatform platform = FakeRecordingPlatform();
    final RecordingController recording = RecordingController(platform: platform);
    final EchoDatabase database = EchoDatabase.inMemory();
    final RecordingAppController app = buildTestAppController(
      database: database,
      recording: recording,
      bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
    );
    final _FakeSource source = _FakeSource();
    final _FakeTicker ticker = _FakeTicker();
    final AppSettings settings = AppSettings(
      database,
      performance: FrameTimingMonitor(source: source, refreshTicker: ticker),
    );
    await settings.load();
    addTearDown(() async {
      settings.dispose();
      await app.disposeController();
      await database.close();
      recording.dispose();
      await platform.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SettingsSurface(app: app, admin: app, settings: settings),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-category-model')), findsOneWidget);
    expect(find.byKey(const Key('settings-category-llm')), findsOneWidget);
    expect(find.byKey(const Key('settings-category-correction')), findsOneWidget);
    expect(find.byKey(const Key('settings-category-playback')), findsOneWidget);
    expect(find.byKey(const Key('settings-category-debug')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-category-model')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('model-import')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-llm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('llm-base-url')), findsOneWidget);
    expect(find.byKey(const Key('llm-correction-model')), findsNothing);

    await tester.tap(find.byKey(const Key('settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-correction')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('llm-correction-model')), findsOneWidget);
    expect(find.byKey(const Key('llm-threshold-l1-chars')), findsOneWidget);
    expect(find.byKey(const Key('llm-base-url')), findsNothing);

    // 拖动惯性/TapeStop 归入独立「回放」页，默认 100/180 ms，经 ValueListenable 即时刷新。
    await tester.tap(find.byKey(const Key('settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-playback')));
    await tester.pumpAndSettle();
    final Finder dragSlider = find.byKey(const Key('scratch-drag-inertia-slider'));
    final Finder tapeSlider = find.byKey(const Key('scratch-tape-stop-slider'));
    expect(dragSlider, findsOneWidget);
    expect(tapeSlider, findsOneWidget);
    expect(tester.widget<Slider>(dragSlider).max, 300);
    expect(tester.widget<Slider>(tapeSlider).max, 600);
    expect(settings.scratchConfig.dragInertiaMs, 100);
    expect(settings.scratchConfig.tapeStopMs, 180);

    await settings.setScratchDragInertiaMs(250);
    await settings.setScratchTapeStopMs(500);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(dragSlider).value, 250);
    expect(tester.widget<Slider>(tapeSlider).value, 500);
    expect(find.text('拖动惯性：250 ms'), findsOneWidget);
    expect(find.text('TapeStop：500 ms'), findsOneWidget);

    // 调试配置包含日志、性能、诊断与导出，不再含回放滑杆。
    await tester.tap(find.byKey(const Key('settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-debug')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('scratch-drag-inertia-slider')), findsNothing);
    expect(find.text('性能折线图'), findsOneWidget);
    expect(find.byKey(const Key('export-audio')), findsOneWidget);
    expect(find.byKey(const Key('refresh-diagnostics')), findsOneWidget);

    final Finder logToggle = find.byKey(const Key('debug-log-toggle'));
    await tester.ensureVisible(logToggle);
    expect(tester.widget<SwitchListTile>(logToggle).value, isFalse);
    expect(find.byKey(const Key('debug-log-category-asr')), findsOneWidget);
    expect(find.byKey(const Key('debug-log-level-asr')), findsOneWidget);
    await tester.tap(logToggle);
    await tester.pump();
    expect(settings.debugLogEnabled, isTrue);
    expect(DebugLog.instance.enabled, isTrue);

    await settings.setDebugLogLevel(DebugLogCategory.asr, DebugLogLevel.warning);
    await tester.pump();
    expect(
      tester.widget<DropdownButton<DebugLogLevel>>(
        find.byKey(const Key('debug-log-level-asr')),
      ).value,
      DebugLogLevel.warning,
    );

    final Finder master = find.byKey(const Key('performance-monitoring-toggle'));
    await tester.ensureVisible(master);
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    await tester.tap(master);
    await tester.pump();
    expect(settings.performanceEnabled, isTrue);
    expect(settings.performance.enabled, isTrue);

    final Finder refresh = find.byKey(const Key('performance-refresh-60hz-toggle'));
    await tester.ensureVisible(refresh);
    expect(tester.widget<SwitchListTile>(refresh).value, isFalse);
    await tester.tap(refresh);
    await tester.pump();
    expect(settings.performanceRefresh60Hz, isTrue);
    expect(settings.performance.refresh60Hz, isTrue);
    expect(ticker.active, isTrue);
    expect(ticker.interval, const Duration(milliseconds: 16));

    final Finder windowSlider = find.byKey(const Key('performance-window-slider'));
    await tester.ensureVisible(windowSlider);
    final Slider slider = tester.widget<Slider>(windowSlider);
    expect(slider.min, 1);
    expect(slider.max, 10);
    expect(slider.value, 3);
    expect(find.text('时间窗口：3 秒'), findsOneWidget);
    slider.onChanged!(7);
    await tester.pumpAndSettle();
    expect(settings.performanceWindowMs, 7000);
    expect(settings.performance.window, const Duration(seconds: 7));
    expect(find.text('时间窗口：7 秒'), findsOneWidget);

    final Finder gpu = find.byKey(const Key('performance-metric-gpu'));
    await tester.ensureVisible(gpu);
    await tester.tap(gpu);
    await tester.pump();
    expect(settings.performanceMetrics, contains(PerformanceMetric.gpu));

    await tester.ensureVisible(master);
    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(settings.performance.enabled, isFalse);
    expect(ticker.active, isFalse, reason: '关闭总开关立即取消 60Hz 刷新定时器');
    expect(source.callbacks, isEmpty);
  });

  testWidgets('回放滑杆启动加载即取存储值，外部调节经 ValueListenable 即时刷新', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final EchoDatabase database = EchoDatabase.inMemory();
    await database.into(database.settings).insertOnConflictUpdate(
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
    final FakeRecordingPlatform platform = FakeRecordingPlatform();
    final RecordingController recording = RecordingController(platform: platform);
    final RecordingAppController app = buildTestAppController(
      database: database,
      recording: recording,
      bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
    );
    // 不显式 await load：挂载后由启动加载把存储值灌入界面。
    final AppSettings settings = AppSettings(
      database,
      performance: FrameTimingMonitor(source: _FakeSource()),
    );
    addTearDown(() async {
      settings.dispose();
      await app.disposeController();
      await database.close();
      recording.dispose();
      await platform.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SettingsSurface(app: app, admin: app, settings: settings),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-playback')));
    await tester.pumpAndSettle();

    final Finder dragSlider = find.byKey(const Key('scratch-drag-inertia-slider'));
    final Finder tapeSlider = find.byKey(const Key('scratch-tape-stop-slider'));
    await tester.ensureVisible(dragSlider);
    expect(tester.widget<Slider>(dragSlider).value, 0,
        reason: '启动加载应即时反映持久化的惯性 0 ms');
    expect(tester.widget<Slider>(tapeSlider).value, 420);
    expect(settings.scratchConfig.dragInertiaMs, 0);
    expect(settings.scratchConfig.tapeStopMs, 420);

    // 外部（例如播放集成）调节运行时值也应立即反映到滑杆。
    await settings.setScratchTapeStopMs(600);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(tapeSlider).value, 600,
        reason: 'ValueListenable 让外部调节即时刷新');
  });

  testWidgets('叠图显示当前值与单位，GPU 无数据为破折号且关闭后不占位', (WidgetTester tester) async {
    final _FakeProbe probe = _FakeProbe()
      ..cpu = 12.5
      ..gpu = null;
    final AppSettings settings = AppSettings(
      null,
      performance: FrameTimingMonitor(source: _FakeSource(), probe: probe),
    );
    addTearDown(settings.dispose);
    await settings.load();
    await settings.setPerformanceEnabled(true);
    await settings.setPerformanceMetric(PerformanceMetric.cpu, true);
    await settings.setPerformanceMetric(PerformanceMetric.gpu, true);
    settings.performance.sampleNow();

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(
          children: <Widget>[PerformanceChartOverlay(settings: settings)],
        ),
      ),
    ));
    await tester.pump();

    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('performance-summary-cpu'))).data,
        '当前 12.5% · 最高 12.5%');
    expect(tester.widget<Text>(find.byKey(const Key('performance-summary-gpu'))).data,
        '当前 — · 最高 —',
        reason: 'GPU 不可读显示破折号，不假报 0');

    probe.gpu = 42;
    settings.performance.sampleNow();
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('performance-summary-cpu'))).data,
        '当前 12.5% · 最高 12.5 / 12.5%');
    expect(tester.widget<Text>(find.byKey(const Key('performance-summary-gpu'))).data,
        '当前 42.0% · 最高 42.0%');

    await settings.setPerformanceEnabled(false);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing,
        reason: '淡出结束释放折线图，总开关关闭后不占位');
  });

  testWidgets('性能卡片区域穿透：开启与关闭时下方重叠按钮都可点击', (WidgetTester tester) async {
    final AppSettings settings = AppSettings(
      null,
      performance: FrameTimingMonitor(source: _FakeSource()),
    );
    addTearDown(settings.dispose);
    await settings.load();

    int taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox.expand(
          child: Stack(
            children: <Widget>[
              // 真实可点击按钮，铺在卡片将覆盖的右上角区域下方。
              Positioned.fill(
                child: Align(
                  alignment: Alignment.topRight,
                  child: SizedBox(
                    width: 320,
                    height: 220,
                    child: ElevatedButton(
                      key: const Key('under-chart-button'),
                      onPressed: () => taps++,
                      child: const Text('卡片下方按钮'),
                    ),
                  ),
                ),
              ),
              PerformanceChartOverlay(settings: settings),
            ],
          ),
        ),
      ),
    ));
    await tester.pump();

    // 开启：卡片存在并与按钮重叠，点击重叠处应命中按钮而非卡片。
    await settings.setPerformanceEnabled(true);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);
    final Rect chartRect = tester.getRect(find.byKey(const Key('frame-timing-chart')));
    final Rect buttonRect = tester.getRect(find.byKey(const Key('under-chart-button')));
    expect(buttonRect.contains(chartRect.center), isTrue,
        reason: '测试需保证卡片与按钮真实重叠才有意义');
    await tester.tapAt(chartRect.center);
    await tester.pump();
    expect(taps, 1, reason: '卡片已有 IgnorePointer，点击应穿透到下方按钮');

    // 关闭：淡出过程中仍然挂载但必须保持穿透，结束后释放折线图。
    await settings.setPerformanceEnabled(false);
    await tester.pump(const Duration(milliseconds: 70));
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget,
        reason: '退出动画未结束，折线图仍在树上');
    await tester.tapAt(chartRect.center);
    await tester.pump();
    expect(taps, 2, reason: '淡出动画期间点击仍穿透到下方按钮');

    await tester.pumpAndSettle();
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing,
        reason: '退出完成释放折线图');
    await tester.tapAt(chartRect.center);
    await tester.pump();
    expect(taps, 3);
    await tester.pumpAndSettle();
  });

  testWidgets('减少动态效果时叠图立即切换，不排退出动画', (WidgetTester tester) async {
    final AppSettings settings = AppSettings(
      null,
      performance: FrameTimingMonitor(source: _FakeSource()),
    );
    addTearDown(settings.dispose);
    await settings.load();

    await tester.pumpWidget(MaterialApp(
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: Scaffold(
        body: Stack(
          children: <Widget>[PerformanceChartOverlay(settings: settings)],
        ),
      ),
    ));
    await tester.pump();

    await settings.setPerformanceEnabled(true);
    await tester.pump();
    expect(find.byKey(const Key('frame-timing-chart')), findsOneWidget);

    await settings.setPerformanceEnabled(false);
    await tester.pump();
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing,
        reason: '减少动态效果不保留淡出帧');
    expect(tester.binding.transientCallbackCount, 0);
  });
}

final class _FakeProbe implements PerformanceProbe {
  double? cpu;
  double? gpu;

  @override
  double? cpuPercent() => cpu;

  @override
  double? gpuPercent() => gpu;

  @override
  void reset() {}
}
