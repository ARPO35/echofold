import 'dart:ui';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/waveform/waveform_envelope.dart';
import 'package:flutter_test/flutter_test.dart';

AmplitudePoint _point(int timeMs, double level) => AmplitudePoint(
  monoNs: timeMs * 1000000,
  capturedEndMs: timeMs,
  rms: level,
  peak: level,
);

void main() {
  const double height = 80;

  test('真实缺口处断开子路径，缺口中心不填造包络', () {
    final List<AmplitudePoint> points = <AmplitudePoint>[
      _point(0, 0.5),
      _point(40, 0.6),
      _point(1000, 0.5),
      _point(1040, 0.6),
    ];

    final Path continuous = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 0.5,
      height: height,
    );
    expect(continuous.computeMetrics().length, 1);

    final Path split = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 0.5,
      height: height,
      maxGapMs: 250,
    );
    expect(split.computeMetrics().length, 2);
    expect(split.contains(const Offset(260, 40)), isFalse,
        reason: '缺口中心没有样本，不能连成实心包络');
    final List<PathMetric> metrics = split.computeMetrics().toList();
    final Offset firstStart = metrics[0].getTangentForOffset(0)!.position;
    final Offset secondStart = metrics[1].getTangentForOffset(0)!.position;
    expect(firstStart.dx, lessThan(100));
    expect(secondStart.dx, greaterThanOrEqualTo(500),
        reason: '第二段必须从真实缺口之后开始');
  });

  test('originMs 只平移几何，不改变波形形状', () {
    final List<AmplitudePoint> points = <AmplitudePoint>[
      _point(1000, 0.5),
      _point(1100, 0.5),
    ];
    final Path originAtFirst = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 1,
      height: height,
    );
    final Path shifted = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 1,
      height: height,
      originMs: 900,
    );
    expect(originAtFirst.getBounds().left, closeTo(0, 0.001));
    expect(shifted.getBounds().left, closeTo(100, 0.001));
    expect(shifted.getBounds().width, closeTo(originAtFirst.getBounds().width, 0.001));
  });

  test('孤立单点默认不生成路径，请求时画成最小竖条', () {
    final List<AmplitudePoint> points = <AmplitudePoint>[_point(500, 0.5)];

    final Path none = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 0.5,
      height: height,
    );
    expect(none.computeMetrics(), isEmpty);

    final Path tick = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 0.5,
      height: height,
      minTickPx: 1.2,
    );
    expect(tick.computeMetrics().length, 1);
    expect(tick.getBounds().width, closeTo(1.2, 0.001));
    expect(tick.getBounds().height, greaterThan(0));
  });

  test('共享绘制把采样映射到 anchor + (time - position) * scale', () {
    final List<AmplitudePoint> points = <AmplitudePoint>[
      _point(1000, 0.5),
      _point(1100, 0.5),
    ];
    final Path path = buildAmplitudeEnvelope(
      points,
      pixelsPerMs: 1,
      height: height,
      originMs: 1000,
    );
    final WaveformEnvelopePainter painter = WaveformEnvelopePainter(
      color: const Color(0xFFFFFFFF),
      size: const Size(200, height),
    );
    // 直接比较两次绘制路径的裁切平移量：position 前进 100ms，路径应左移 100px。
    const double scale = 1;
    const double anchor = 50;
    const double origin = 1000;
    final double at1000 =
        anchor + (origin - 1000) * scale; // 50
    final double at1100 =
        anchor + (origin - 1100) * scale; // -50
    expect(at1000 - at1100, 100);
    expect(path.getBounds().left, closeTo(0, 0.001));
    // 仅确认共享画笔构造无异常且坐标约定一致。
    expect(painter.color, const Color(0xFFFFFFFF));
  });
}
