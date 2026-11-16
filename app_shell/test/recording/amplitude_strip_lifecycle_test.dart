import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/recording/amplitude_strip.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// 与控制器一致：20ms 一个真实样本，只保留最近 8 秒且至多 400 点。
List<AmplitudePoint> _window(int latestMs) => <AmplitudePoint>[
  for (int time = latestMs - 7980; time <= latestMs; time += 20)
    AmplitudePoint(
      monoNs: time * 1000000,
      capturedEndMs: time,
      rms: time % 300 < 100 ? 0.2 : 0.8,
      peak: 0.8,
    ),
];

Future<void> _mount(
  WidgetTester tester,
  ValueNotifier<List<AmplitudePoint>> samples, {
  bool frozen = false,
  bool tickerEnabled = true,
  bool reduceMotion = false,
}) => tester.pumpWidget(MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: reduceMotion),
    child: TickerMode(
      enabled: tickerEnabled,
      child: Center(
        child: SizedBox(
          width: 400,
          child: ValueListenableBuilder<List<AmplitudePoint>>(
            valueListenable: samples,
            builder: (BuildContext context, List<AmplitudePoint> points,
                    Widget? child) =>
                AmplitudeStrip(amplitudes: points, frozen: frozen),
          ),
        ),
      ),
    ),
  ),
));

Future<Uint8List> _pixels(WidgetTester tester, {String? screenshot}) async {
  final Uint8List? result = await tester.runAsync<Uint8List>(() async {
    final RenderRepaintBoundary boundary =
        tester.renderObject<RenderRepaintBoundary>(find.descendant(
      of: find.byType(AmplitudeStrip),
      matching: find.byType(RepaintBoundary),
    ));
    final ui.Image image = await boundary.toImage(pixelRatio: 1);
    try {
      const String directory = String.fromEnvironment('WAVEFORM_SCREENSHOT_DIR');
      if (screenshot != null && directory.isNotEmpty) {
        await Directory(directory).create(recursive: true);
        final ByteData png =
            (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await File('$directory/$screenshot.png').writeAsBytes(
          png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
        );
      }
      final ByteData data =
          (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  });
  return result!;
}

int _leftEdge(Uint8List pixels) {
  // 第 18 行远离 y=36 的基线，静音或只剩基线不能冒充非零包络。
  for (int x = 0; x < 400; x++) {
    if (pixels[(18 * 400 + x) * 4 + 3] > 0) return x;
  }
  return 400;
}

void _expectFullEnvelope(Uint8List pixels) {
  for (final int x in <int>[24, 200, 376]) {
    expect(pixels[(18 * 400 + x) * 4 + 3], greaterThan(0),
        reason: '画布 x=$x 必须保留真实非零包络，不能只在右边残留一小段');
  }
}

void _expectBufferedEnvelope(Uint8List pixels) {
  _expectFullEnvelope(pixels);
  // 400 点覆盖 7980ms；100ms 显示缓冲对应左侧 (20+100)/8000*400=6px。
  expect(_leftEdge(pixels), inInclusiveRange(5, 7),
      reason: '恢复应对齐真实样本并保留一批显示缓冲，而非追赶后台墙钟');
}

Future<int> _collectInBackground(
  WidgetTester tester,
  ValueNotifier<List<AmplitudePoint>> samples,
  int latestMs,
  int durationMs,
) async {
  for (int elapsed = 0; elapsed < durationMs; elapsed += 100) {
    latestMs += 100;
    samples.value = _window(latestMs);
    // 测试 pump 会强制处理已调度的帧；只推进时钟，模拟后台没有绘制回调。
    (tester.binding as AutomatedTestWidgetsFlutterBinding)
        .elapseBlocking(const Duration(milliseconds: 100));
    await tester.idle();
  }
  expect(tester.binding.transientCallbackCount, 0);
  return latestMs;
}

Future<int> _expectContinuedSampling(
  WidgetTester tester,
  ValueNotifier<List<AmplitudePoint>> samples,
  int latestMs,
) async {
  for (int batch = 0; batch < 5; batch++) {
    latestMs += 100;
    samples.value = _window(latestMs);
    await tester.pump(const Duration(milliseconds: 100));
    _expectFullEnvelope(await _pixels(tester));
  }
  return latestMs;
}

void main() {
  for (final List<int> hiddenDurations in <List<int>>[
    <int>[500],
    <int>[12000],
    <int>[500, 12000, 2500],
  ]) {
    testWidgets('后台持续采样 ${hiddenDurations.join('/')}ms，恢复先回调后更新仍铺满波形',
        (WidgetTester tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(() => tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      int latestMs = 8000;
      final ValueNotifier<List<AmplitudePoint>> samples =
          ValueNotifier<List<AmplitudePoint>>(_window(latestMs));
      addTearDown(samples.dispose);
      await _mount(tester, samples);
      await tester.pump(const Duration(milliseconds: 20));
      final bool saveEvidence = hiddenDurations.length == 1 &&
          hiddenDurations.single == 12000;
      _expectFullEnvelope(await _pixels(tester,
          screenshot: saveEvidence ? 'before-background' : null));

      for (final int durationMs in hiddenDurations) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        final Uint8List before = await _pixels(tester);
        latestMs = await _collectInBackground(
            tester, samples, latestMs, durationMs);
        expect(await _pixels(tester), orderedEquals(before),
            reason: '后台只收集真实采样，不强制绘制或推进可视波形');

        // 必须在新样本进入 widget 之前恢复，防止只在生命周期回调里对齐旧数据。
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        _expectBufferedEnvelope(await _pixels(tester,
            screenshot: saveEvidence ? 'after-12s-background' : null));
        latestMs = await _expectContinuedSampling(tester, samples, latestMs);
        _expectFullEnvelope(await _pixels(tester,
            screenshot: saveEvidence ? 'after-resume-500ms' : null));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.binding.transientCallbackCount, 0);
    });
  }

  testWidgets('inactive 已收到滑窗新样本，resumed 当帧恢复完整包络',
      (WidgetTester tester) async {
    final ValueNotifier<List<AmplitudePoint>> samples =
        ValueNotifier<List<AmplitudePoint>>(_window(8000));
    addTearDown(samples.dispose);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await _mount(tester, samples);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    samples.value = _window(20000);
    await tester.pump(const Duration(seconds: 12));
    expect(tester.binding.transientCallbackCount, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    _expectBufferedEnvelope(await _pixels(tester));
    await _expectContinuedSampling(tester, samples, 20000);
  });

  testWidgets('录音暂停后跨后台和 TickerMode 切换仍逐像素冻结',
      (WidgetTester tester) async {
    final ValueNotifier<List<AmplitudePoint>> samples =
        ValueNotifier<List<AmplitudePoint>>(_window(8000));
    addTearDown(samples.dispose);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await _mount(tester, samples);
    await tester.pump(const Duration(milliseconds: 20));
    await _mount(tester, samples, frozen: true);
    await tester.pumpAndSettle();
    final Uint8List frozen = await _pixels(tester);
    _expectFullEnvelope(frozen);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 12));
    expect(await _pixels(tester), orderedEquals(frozen));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(await _pixels(tester), orderedEquals(frozen));
    await _mount(tester, samples, frozen: true, tickerEnabled: false);
    await tester.pump(const Duration(seconds: 12));
    await _mount(tester, samples, frozen: true);
    expect(await _pixels(tester), orderedEquals(frozen));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('TickerMode 关闭时真实滑窗继续更新，开启后完整显示并继续采样',
      (WidgetTester tester) async {
    final ValueNotifier<List<AmplitudePoint>> samples =
        ValueNotifier<List<AmplitudePoint>>(_window(8000));
    addTearDown(samples.dispose);
    await _mount(tester, samples);
    await _mount(tester, samples, tickerEnabled: false);
    final Uint8List before = await _pixels(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(await _pixels(tester), orderedEquals(before));
    samples.value = _window(20000);
    await tester.pump(const Duration(seconds: 12));
    expect(tester.binding.transientCallbackCount, 0);
    await _mount(tester, samples);
    _expectBufferedEnvelope(await _pixels(tester));
    await _expectContinuedSampling(tester, samples, 20000);
  });

  testWidgets('减少动态效果时后台持续采样，恢复直接显示真实数据且不持续调度',
      (WidgetTester tester) async {
    final ValueNotifier<List<AmplitudePoint>> samples =
        ValueNotifier<List<AmplitudePoint>>(_window(8000));
    addTearDown(samples.dispose);
    addTearDown(() => tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await _mount(tester, samples, reduceMotion: true);
    final Uint8List before = await _pixels(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await _collectInBackground(tester, samples, 8000, 12000);
    expect(await _pixels(tester), orderedEquals(before));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    final Uint8List resumed = await _pixels(tester);
    _expectFullEnvelope(resumed);
    expect(_leftEdge(resumed), inInclusiveRange(0, 2));
    expect(tester.binding.transientCallbackCount, 0);
    await _expectContinuedSampling(tester, samples, 20000);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
