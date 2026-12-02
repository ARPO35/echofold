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
}
