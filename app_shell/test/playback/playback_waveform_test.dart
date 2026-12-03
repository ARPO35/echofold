import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/playback/playback_waveform.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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
  VoidCallback? onScratchStart,
  ValueChanged<int>? onScratchDeltaMs,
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
              onScratchStart: onScratchStart,
              onScratchDeltaMs: onScratchDeltaMs,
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

const Color _waveRed = Color(0xFFFF0000);
const Color _baselineBlue = Color(0xFF0000FF);
const Color _playheadGreen = Color(0xFF00FF00);

/// 用可区分颜色的主题挂载波形，便于从像素上判断绘制位置。
Future<GlobalKey> _mountPixels(
  WidgetTester tester, {
  required List<AmplitudePoint> points,
  required int positionMs,
  int durationMs = 6000,
  bool active = true,
}) async {
  final GlobalKey boundaryKey = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.grey,
        ).copyWith(
          onSurface: _waveRed,
          outlineVariant: _baselineBlue,
          primary: _playheadGreen,
        ),
      ),
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Center(
          child: RepaintBoundary(
            key: boundaryKey,
            child: SizedBox(
              width: 400,
              height: 96,
              child: PlaybackWaveform(
                amplitudes: points,
                positionMs: positionMs,
                durationMs: durationMs,
                active: active,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return boundaryKey;
}

/// 统计波形色像素在播放头左右两侧的分布。
Future<({int left, int right, int center, int total})> _wavePixels(
  WidgetTester tester,
  GlobalKey boundaryKey,
) async {
  final RenderRepaintBoundary boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(boundaryKey));
  late ui.Image image;
  await tester.runAsync(() async {
    image = await boundary.toImage();
  });
  final ByteData? raw = await tester.runAsync<ByteData?>(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  );
  expect(raw, isNotNull);
  final ByteData bytes = raw!;
  final int width = image.width;
  final int height = image.height;
  final int centerX = width ~/ 2;
  int left = 0;
  int right = 0;
  int center = 0;
  int total = 0;
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      final int index = (y * width + x) * 4;
      final int r = bytes.getUint8(index);
      final int g = bytes.getUint8(index + 1);
      final int b = bytes.getUint8(index + 2);
      final int a = bytes.getUint8(index + 3);
      if (a > 40 && r > 140 && g < 110 && b < 110) {
        total++;
        if (x < centerX - 12) {
          left++;
        } else if (x > centerX + 12) {
          right++;
        } else {
          center++;
        }
      }
    }
  }
  image.dispose();
  return (left: left, right: right, center: center, total: total);
}

/// 模拟控制器：把手势上报的位移即时累加回 [position]，让波形随手指真实移动。
Future<GlobalKey> _mountScratchHarness(
  WidgetTester tester, {
  required ValueNotifier<int> position,
  required List<AmplitudePoint> points,
  required List<int> deltas,
  int durationMs = 6000,
  int windowMs = PlaybackWaveform.defaultWindowMs,
}) async {
  final GlobalKey boundaryKey = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.grey).copyWith(
          onSurface: _waveRed,
          outlineVariant: _baselineBlue,
          primary: _playheadGreen,
        ),
      ),
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Center(
          child: RepaintBoundary(
            key: boundaryKey,
            child: SizedBox(
              width: 400,
              height: 96,
              child: ValueListenableBuilder<int>(
                valueListenable: position,
                builder: (BuildContext context, int positionMs, Widget? _) {
                  return PlaybackWaveform(
                    amplitudes: points,
                    positionMs: positionMs,
                    durationMs: durationMs,
                    windowMs: windowMs,
                    active: true,
                    onScratchStart: () {},
                    onScratchDeltaMs: (int delta) {
                      deltas.add(delta);
                      position.value = (position.value + delta)
                          .clamp(0, durationMs);
                    },
                    onScratchRate: (_) {},
                    onScratchEnd: () {},
                  );
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 400));
  return boundaryKey;
}

/// 波形色（红）像素的横向质心；用于比较包络整体位移。
Future<double> _redCentroidX(
  WidgetTester tester,
  GlobalKey boundaryKey,
) async {
  final RenderRepaintBoundary boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(boundaryKey));
  late ui.Image image;
  await tester.runAsync(() async {
    image = await boundary.toImage();
  });
  final ByteData? raw = await tester.runAsync<ByteData?>(
    () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
  );
  final ByteData bytes = raw!;
  final int width = image.width;
  final int height = image.height;
  double sum = 0;
  int count = 0;
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      final int index = (y * width + x) * 4;
      final int r = bytes.getUint8(index);
      final int g = bytes.getUint8(index + 1);
      final int b = bytes.getUint8(index + 2);
      final int a = bytes.getUint8(index + 3);
      if (a > 40 && r > 140 && g < 110 && b < 110) {
        sum += x;
        count++;
      }
    }
  }
  image.dispose();
  return count == 0 ? -1 : sum / count;
}

void main() {
  testWidgets('水平拖动默认有声搓碟且只走 scratch 回调', (WidgetTester tester) async {
    bool scratchStarted = false;
    bool scratchEnded = false;
    final List<double> rates = <double>[];
    await _mount(
      tester,
      positionMs: 3000,
      onScratchStart: () => scratchStarted = true,
      onScratchRate: rates.add,
      onScratchEnd: () => scratchEnded = true,
    );

    await tester.drag(find.byType(PlaybackWaveform), const Offset(120, 0));
    await tester.pump();

    expect(scratchStarted, isTrue);
    expect(rates, isNotEmpty);
    expect(rates.last, lessThan(0), reason: '向右拖动 = 内容右移、时间轴后退倒放');
    expect(scratchEnded, isTrue);
  });

  testWidgets('向左拖动搓碟为正向速率', (WidgetTester tester) async {
    final List<double> rates = <double>[];
    await _mount(tester, positionMs: 3000, onScratchRate: rates.add);
    await tester.drag(find.byType(PlaybackWaveform), const Offset(-120, 0));
    await tester.pump();
    expect(rates, isNotEmpty);
    expect(rates.last, greaterThan(0));
  });

  testWidgets('搓碟同时上报带符号真实位移', (WidgetTester tester) async {
    final List<int> deltas = <int>[];
    await _mount(tester, positionMs: 3000, onScratchDeltaMs: deltas.add);
    await tester.drag(find.byType(PlaybackWaveform), const Offset(120, 0));
    await tester.pump();
    expect(deltas, isNotEmpty);
    expect(deltas.last, lessThan(0), reason: '向右拖动 = 时间轴后退的负位移');

    deltas.clear();
    await tester.drag(find.byType(PlaybackWaveform), const Offset(-120, 0));
    await tester.pump();
    expect(deltas, isNotEmpty);
    expect(deltas.last, greaterThan(0));
  });

  testWidgets('手指停住不继续滑行，速率归零', (WidgetTester tester) async {
    final List<double> rates = <double>[];
    await _mount(tester, positionMs: 3000, onScratchRate: rates.add);
    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(find.byType(PlaybackWaveform)),
    );
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();
    expect(rates, isNotEmpty);
    expect(rates.last, lessThan(0));

    final int beforeHold = rates.length;
    await tester.pump(const Duration(milliseconds: 120));
    expect(rates.length, greaterThan(beforeHold));
    expect(rates.last, 0, reason: '停住后必须停止滑行');
    await gesture.up();
    await tester.pump();
  });

  testWidgets('无有声能力时仍走同一搓碟手势链并给出静默位移', (WidgetTester tester) async {
    bool scratchStarted = false;
    bool scratchEnded = false;
    final List<int> deltas = <int>[];
    await _mount(
      tester,
      positionMs: 3000,
      scratchEnabled: false,
      onScratchStart: () => scratchStarted = true,
      onScratchDeltaMs: deltas.add,
      onScratchEnd: () => scratchEnded = true,
    );

    await tester.drag(find.byType(PlaybackWaveform), const Offset(200, 0));
    await tester.pump();

    expect(scratchStarted, isTrue);
    expect(deltas, isNotEmpty);
    expect(deltas.last, lessThan(0), reason: '静默定位与有声搓碟同向：右拖后退');
    expect(scratchEnded, isTrue);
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

  testWidgets('播放头右侧的样本只绘制在右侧', (WidgetTester tester) async {
    final GlobalKey key = await _mountPixels(
      tester,
      points: const <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 5000, rms: 0.6, peak: 0.6),
      ],
      positionMs: 3000,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(
      tester,
      key,
    );
    expect(pixels.total, greaterThan(0), reason: '样本必须真实画出');
    expect(pixels.right, greaterThan(0), reason: '采样在播放头右侧');
    expect(pixels.left, 0, reason: '不能像旧变换那样镜像到播放头左侧');
  });

  testWidgets('播放头左侧的样本只绘制在左侧', (WidgetTester tester) async {
    final GlobalKey key = await _mountPixels(
      tester,
      points: const <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 1000, rms: 0.6, peak: 0.6),
      ],
      positionMs: 3000,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(
      tester,
      key,
    );
    expect(pixels.total, greaterThan(0));
    expect(pixels.left, greaterThan(0));
    expect(pixels.right, 0);
  });

  testWidgets('播放点越过很多秒后波形仍能渲染', (WidgetTester tester) async {
    final List<AmplitudePoint> points = <AmplitudePoint>[
      for (int ms = 0; ms <= 120000; ms += 100)
        AmplitudePoint(
          monoNs: 0,
          capturedEndMs: ms,
          rms: 0.5,
          peak: 0.8,
        ),
    ];
    final GlobalKey key = await _mountPixels(
      tester,
      points: points,
      positionMs: 90000,
      durationMs: 120000,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(
      tester,
      key,
    );
    expect(tester.takeException(), isNull);
    expect(pixels.total, greaterThan(0));
    expect(pixels.left, greaterThan(0));
    expect(pixels.right, greaterThan(0));
  });

  testWidgets('音频缺口处不填造波形', (WidgetTester tester) async {
    final GlobalKey key = await _mountPixels(
      tester,
      points: const <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 1000, rms: 0.6, peak: 0.6),
        AmplitudePoint(monoNs: 0, capturedEndMs: 5000, rms: 0.6, peak: 0.6),
      ],
      positionMs: 3000,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(tester, key);
    expect(pixels.left, greaterThan(0));
    expect(pixels.right, greaterThan(0));
    expect(pixels.center, 0, reason: '播放头附近没有样本，不能凭空填出波形');
  });

  testWidgets('短录音单点与极轻样本仍画出主振幅', (WidgetTester tester) async {
    final GlobalKey key = await _mountPixels(
      tester,
      points: const <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 3300, rms: 0.002, peak: 0.002),
      ],
      positionMs: 3000,
      durationMs: 6000,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(
      tester,
      key,
    );
    expect(pixels.total, greaterThan(0), reason: '极轻单点也要有可见列');
  });

  testWidgets('右移手指使包络等距右移且上报负位移', (WidgetTester tester) async {
    final ValueNotifier<int> position = ValueNotifier<int>(3000);
    addTearDown(position.dispose);
    final List<int> deltas = <int>[];
    final GlobalKey key = await _mountScratchHarness(
      tester,
      position: position,
      points: const <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 5000, rms: 0.6, peak: 0.6),
      ],
      deltas: deltas,
    );

    final double before = await _redCentroidX(tester, key);
    expect(before, greaterThan(0));
    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(find.byType(PlaybackWaveform)),
    );
    await gesture.moveBy(const Offset(48, 0));
    await tester.pump();
    final double after = await _redCentroidX(tester, key);
    await gesture.up();
    await tester.pump();

    expect(deltas, isNotEmpty);
    expect(
      deltas.fold<int>(0, (int a, int b) => a + b),
      lessThan(0),
      reason: '右移手指 = 时间轴后退的负位移',
    );
    expect(
      after - before,
      closeTo(48, 8),
      reason: '包络位移必须与手指同向等距',
    );
  });

  testWidgets('连续拖动按累计取整不产生漂移', (WidgetTester tester) async {
    final ValueNotifier<int> position = ValueNotifier<int>(5000);
    addTearDown(position.dispose);
    final List<int> deltas = <int>[];
    final GlobalKey key = await _mountScratchHarness(
      tester,
      position: position,
      points: const <AmplitudePoint>[],
      deltas: deltas,
      durationMs: 20000,
      windowMs: 11000,
    );
    expect(key, isNotNull);

    final TestGesture gesture = await tester.startGesture(
      tester.getCenter(find.byType(PlaybackWaveform)),
    );
    // 先越过触摸阈值，再用 20 次 1px 累计，总位移 40px。
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    for (int step = 0; step < 20; step++) {
      await gesture.moveBy(const Offset(1, 0));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();

    final int total = deltas.fold<int>(0, (int a, int b) => a + b);
    // scale = 400/11000 px/ms：右移 40px = 后退 40*11000/400 = 1100ms。
    expect(
      total,
      -1100,
      reason: '累计取整之差必须精确等于总位移，不得逐事件累积舍入误差',
    );
  });
}
