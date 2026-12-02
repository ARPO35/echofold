import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/ui/recording/amplitude_strip.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/recording_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_harness.dart';
import 'fake_recording_platform.dart';

void main() {
  testWidgets('纯计时与振幅更新只刷新录音头部，不重建壳层和隐藏页', (WidgetTester tester) async {
    final FakeRecordingPlatform platform = FakeRecordingPlatform();
    final RecordingController recording = RecordingController(platform: platform);
    final EchoDatabase database = EchoDatabase.inMemory();
    final RecordingAppController app = buildTestAppController(
      database: database,
      recording: recording,
      bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
    );
    addTearDown(() async {
      await app.disposeController();
      await database.close();
      recording.dispose();
      await platform.dispose();
    });
    await app.initialize();
    await tester.pumpWidget(MaterialApp(home: RecordingPage(app: app)));
    await tester.pumpAndSettle();

    // 模型不可用 -> 显式仅录音，进入录音状态后再观察纯高频更新。
    await tester.tap(find.byKey(const Key('recording-main-action')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '开始仅录音'));
    await tester.pumpAndSettle();
    expect(app.recording.state.name, 'recording');

    final Map<String, int> counts = <String, int>{};
    void Function(Element, bool)? previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (Element element, bool _) {
      final String key = element.widget.runtimeType.toString();
      counts[key] = (counts[key] ?? 0) + 1;
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previous);

    counts.clear();
    platform.amplitude(1, 2345);
    await tester.pump();

    // 纯振幅批只应重建录音头部（ValueListenableBuilder 作用域），不触达壳层/列表/设置/阅读。
    expect(counts['RecordingPage'] ?? 0, 0, reason: '壳层不应因纯振幅 setState');
    expect(counts['SessionListPanel'] ?? 0, 0, reason: '隐藏列表不应重建');
    expect(counts['LlmSettingsPanel'] ?? 0, 0, reason: '隐藏设置页不应重建');
    expect(counts['TranscriptReader'] ?? 0, 0, reason: '隐藏阅读页不应重建');
    expect(counts['AmplitudeStrip'] ?? 0, greaterThan(0), reason: '波形需随振幅刷新');
    expect(
      tester.widget<AmplitudeStrip>(find.byType(AmplitudeStrip)).amplitudes,
      hasLength(1),
    );

    // 时钟事件（elapsed）也必须把录音页计时刷新到最新。
    platform.publish('RECORDING', capturedMs: 2345);
    await tester.pump();
    expect(find.text('00:00:02'), findsOneWidget, reason: '录音页计时仍需更新');
  });
}
