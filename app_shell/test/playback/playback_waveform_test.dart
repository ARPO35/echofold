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
  bool active = true,
  bool scratchAvailable = true,
  bool reduceMotion = true,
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
              active: active,
              scratchAvailable: scratchAvailable,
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

void main() {
  group('WaveformDragTracker', () {
    test('向右拖动为时间轴后退的负位移', () {
      final WaveformDragTracker tracker = WaveformDragTracker(windowMs: 12000);
      tracker.start(0);
      // 400px 视口跨 12000ms = 30ms/px；右移 120px 后退 3600ms。
      expect(tracker.update(120, 400), -3600);
      expect(tracker.cumulativeMs, -3600);
    });

    test('向左拖动为正向位移', () {
      final WaveformDragTracker tracker = WaveformDragTracker(windowMs: 12000);
      tracker.start(0);
      expect(tracker.update(-120, 400), 3600);
    });

    test('连续微移按累计取整不产生漂移', () {
      final WaveformDragTracker tracker = WaveformDragTracker(windowMs: 11000);
      tracker.start(200);
      final List<int> deltas = <int>[];
      // 先越过触摸阈值，再用 20 次 1px 累计，总位移 40px。
      deltas.add(tracker.update(220, 400));
      for (int step = 1; step <= 20; step++) {
        deltas.add(tracker.update((220 + step).toDouble(), 400));
      }
      // 400px 视口跨 11000ms：右移 40px 后退 40*11000/400 = 1100ms。
      expect(
        deltas.fold<int>(0, (int a, int b) => a + b),
        -1100,
        reason: '累计取整之差必须精确等于总位移，不得逐事件累积舍入误差',
      );
      expect(tracker.cumulativeMs, -1100);
    });

    test('宽度非法时不产生位移', () {
      final WaveformDragTracker tracker = WaveformDragTracker(windowMs: 12000);
      tracker.start(0);
      expect(tracker.update(50, 0), 0);
      expect(tracker.cumulativeMs, 0);
    });
  });

  testWidgets('减少动态效果下仍可渲染语义波形', (WidgetTester tester) async {
    await _mount(tester, reduceMotion: true);
    expect(find.bySemanticsLabel('录音播放波形'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('无有声能力时仍渲染同一波形，只改提示能力', (WidgetTester tester) async {
    await _mount(tester, scratchAvailable: false);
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

  testWidgets('位置推进到新窗口后仍按播放点渲染波形', (WidgetTester tester) async {
    final List<AmplitudePoint> points = <AmplitudePoint>[
      for (int ms = 0; ms <= 60000; ms += 100)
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
      positionMs: 2000,
    );
    final ({int left, int right, int center, int total}) before =
        await _wavePixels(tester, key);
    expect(before.total, greaterThan(0));

    // 推进到缓存窗口之外：必须重新构建包络，否则会画出空白。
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
              key: key,
              child: SizedBox(
                width: 400,
                height: 96,
                child: PlaybackWaveform(
                  amplitudes: points,
                  positionMs: 50000,
                  active: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    final ({int left, int right, int center, int total}) after =
        await _wavePixels(tester, key);
    expect(after.total, greaterThan(0), reason: '越过缓存窗口后仍必须画出波形');
    expect(after.left, greaterThan(0));
    expect(after.right, greaterThan(0));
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
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(
      tester,
      key,
    );
    expect(pixels.total, greaterThan(0), reason: '极轻单点也要有可见列');
  });

  testWidgets('未激活时不画播放头但仍渲染波形', (WidgetTester tester) async {
    final GlobalKey key = await _mountPixels(
      tester,
      points: _points(),
      positionMs: 3000,
      active: false,
    );
    final ({int left, int right, int center, int total}) pixels =
        await _wavePixels(tester, key);
    expect(pixels.total, greaterThan(0));
  });
}
