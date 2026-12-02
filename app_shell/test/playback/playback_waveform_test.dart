import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/playback/playback_waveform.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

List<AmplitudePoint> _points() => <AmplitudePoint>[
  for (int ms = 0; ms <= 6000; ms += 100)
    AmplitudePoint(
      monoNs: 0,
      capturedEndMs: ms,
      rms: 0.3 + (ms % 700) / 1000,
      peak: 0.8,
    ),
];

Future<void> _mount(
  WidgetTester tester, {
  int positionMs = 3000,
  int durationMs = 6000,
  bool active = true,
  bool scratchEnabled = true,
  bool reduceMotion = true,
  VoidCallback? onScrubStart,
  ValueChanged<int>? onScrubPreview,
  ValueChanged<bool>? onScrubEnd,
  VoidCallback? onScratchStart,
  ValueChanged<double>? onScratchRate,
  VoidCallback? onScratchEnd,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduceMotion),
        child: Center(
          child: SizedBox(
            width: 400,
            child: PlaybackWaveform(
              amplitudes: _points(),
              positionMs: positionMs,
              durationMs: durationMs,
              active: active,
              scratchEnabled: scratchEnabled,
              onScrubStart: onScrubStart,
              onScrubPreview: onScrubPreview,
              onScrubEnd: onScrubEnd,
              onScratchStart: onScratchStart,
              onScratchRate: onScratchRate,
              onScratchEnd: onScratchEnd,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('水平拖动默认有声搓碟且只走 scratch 回调', (WidgetTester tester) async {
    bool scratchStarted = false;
    bool scratchEnded = false;
    bool scrubStarted = false;
    final List<double> rates = <double>[];
    await _mount(
      tester,
      positionMs: 3000,
      onScratchStart: () => scratchStarted = true,
      onScratchRate: rates.add,
      onScratchEnd: () => scratchEnded = true,
      onScrubStart: () => scrubStarted = true,
    );

    await tester.drag(find.byType(PlaybackWaveform), const Offset(120, 0));
    await tester.pump();

    expect(scratchStarted, isTrue);
    expect(rates, isNotEmpty);
    expect(rates.last, greaterThan(0), reason: '向右拖动 = 向前变调播放');
    expect(scratchEnded, isTrue);
    expect(scrubStarted, isFalse);
  });

  testWidgets('向左拖动搓碟为反向负速率', (WidgetTester tester) async {
    final List<double> rates = <double>[];
    await _mount(tester, positionMs: 3000, onScratchRate: rates.add);
    await tester.drag(find.byType(PlaybackWaveform), const Offset(-120, 0));
    await tester.pump();
    expect(rates, isNotEmpty);
    expect(rates.last, lessThan(0));
  });

  testWidgets('平台无搓碟能力时退化为静默 seek 单一路径', (WidgetTester tester) async {
    bool scrubStarted = false;
    bool? scrubEnded;
    bool scratchStarted = false;
    final List<int> previews = <int>[];
    await _mount(
      tester,
      positionMs: 3000,
      scratchEnabled: false,
      onScrubStart: () => scrubStarted = true,
      onScrubPreview: previews.add,
      onScrubEnd: (bool value) => scrubEnded = value,
      onScratchStart: () => scratchStarted = true,
    );

    await tester.drag(find.byType(PlaybackWaveform), const Offset(200, 0));
    await tester.pump();

    expect(scrubStarted, isTrue);
    expect(previews, isNotEmpty);
    expect(previews.last, 0, reason: '约 0.033px/ms，200px 右拖越过起点应钳到 0');
    expect(scrubEnded, isFalse);
    expect(scratchStarted, isFalse);
  });

  testWidgets('静默 seek 向左拖动向前且不越过时长上界', (WidgetTester tester) async {
    final List<int> previews = <int>[];
    await _mount(
      tester,
      positionMs: 0,
      scratchEnabled: false,
      onScrubPreview: previews.add,
    );
    await tester.drag(find.byType(PlaybackWaveform), const Offset(-200, 0));
    await tester.pump();
    expect(previews, isNotEmpty);
    expect(previews.last, lessThanOrEqualTo(6000));
    expect(previews.last, greaterThan(0));
  });

  testWidgets('未激活时不接受拖动回调', (WidgetTester tester) async {
    bool started = false;
    await _mount(tester, active: false, onScratchStart: () => started = true);
    await tester.drag(find.byType(PlaybackWaveform), const Offset(-100, 0));
    await tester.pump();
    expect(started, isFalse);
  });

  testWidgets('减少动态效果下仍可渲染语义波形', (WidgetTester tester) async {
    await _mount(tester, reduceMotion: true);
    expect(find.bySemanticsLabel('录音播放波形'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
