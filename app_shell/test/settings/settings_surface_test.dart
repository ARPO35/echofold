import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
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

void main() {
  testWidgets('设置顶层四分类可进入，旧控件保留且性能指标独立开关', (WidgetTester tester) async {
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
    final AppSettings settings = AppSettings(
      database,
      performance: FrameTimingMonitor(source: source),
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

    await tester.tap(find.byKey(const Key('settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-category-debug')));
    await tester.pumpAndSettle();

    expect(find.text('性能折线图'), findsOneWidget);
    expect(find.byKey(const Key('export-audio')), findsOneWidget);
    expect(find.byKey(const Key('refresh-diagnostics')), findsOneWidget);
    expect(find.byKey(const Key('scrub-easing-toggle')), findsOneWidget);
    final Finder master = find.byKey(const Key('performance-monitoring-toggle'));
    await tester.ensureVisible(master);
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    await tester.tap(master);
    await tester.pump();
    expect(settings.performanceEnabled, isTrue);
    expect(settings.performance.enabled, isTrue);

    final Finder gpu = find.byKey(const Key('performance-metric-gpu'));
    await tester.ensureVisible(gpu);
    await tester.tap(gpu);
    await tester.pump();
    expect(settings.performanceMetrics, contains(PerformanceMetric.gpu));

    final Finder scrub = find.byKey(const Key('scrub-easing-toggle'));
    await tester.ensureVisible(scrub);
    expect(tester.widget<SwitchListTile>(scrub).value, isTrue);
    await tester.tap(scrub);
    await tester.pump();
    expect(settings.scrubEasing, isFalse);

    await tester.ensureVisible(master);
    await tester.tap(master);
    await tester.pumpAndSettle();
    expect(settings.performance.enabled, isFalse);
    expect(source.callbacks, isEmpty);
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
    expect(find.text('12.5%'), findsOneWidget);
    expect(find.text('—'), findsWidgets, reason: 'GPU 不可读显示破折号，不假报 0');

    probe.gpu = 42;
    settings.performance.sampleNow();
    await tester.pump();
    expect(find.text('42.0%'), findsOneWidget);

    await settings.setPerformanceEnabled(false);
    await tester.pump();
    expect(find.byKey(const Key('frame-timing-chart')), findsNothing);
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
