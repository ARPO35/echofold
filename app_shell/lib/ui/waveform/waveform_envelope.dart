/// 录音与回放共用的双边连续振幅包络几何与固定渐隐绘制。
/// 映射：`x = anchor + (capturedEndMs - positionMs) * pixelsPerMs`；
/// 路径只按采样时间建一次几何，滚动/搓碟时仅平移画布。
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../../app/app_contract.dart';

/// 构造围绕中线、上下镜像的平滑振幅包络。
/// maxGapMs > 0 时相邻样本间隔超过它即断开子路径；minTickPx > 0 时孤立片段画成竖条。
Path buildAmplitudeEnvelope(
  List<AmplitudePoint> points, {
  required double pixelsPerMs,
  required double height,
  int? originMs,
  int startIndex = 0,
  int? endIndex,
  int maxGapMs = 0,
  double minTickPx = 0,
}) {
  final Path path = Path();
  final int total = points.length;
  final int end = (endIndex ?? total).clamp(0, total);
  final int start = startIndex.clamp(0, end);
  if (end - start < 1 ||
      !pixelsPerMs.isFinite ||
      pixelsPerMs <= 0 ||
      !height.isFinite ||
      height <= 0) {
    return path;
  }

  final int origin = originMs ?? points[start].capturedEndMs;
  final double halfHeight = height / 2;
  // 每个节点依次保存 x、上边界 y、出/入段控制点 y；按需复用，不逐点分配。
  final Float64List nodes = Float64List((end - start) * 4);
  int count = 0;
  int? lastTimeMs;

  void flushRun() {
    if (count >= 2) {
      _emitEnvelopeRun(path, nodes, count, height);
    } else if (count == 1 && minTickPx > 0) {
      _emitTick(path, nodes, halfHeight, minTickPx);
    }
    count = 0;
  }

  for (int i = start; i < end; i++) {
    final AmplitudePoint point = points[i];
    final int timeMs = point.capturedEndMs;
    if (maxGapMs > 0 && lastTimeMs != null && timeMs - lastTimeMs > maxGapMs) {
      flushRun();
    }
    lastTimeMs = timeMs;
    final double x = (timeMs - origin) * pixelsPerMs;
    if (!x.isFinite) return path;
    final double level = _amplitudeLevel(point);
    // 相同时刻覆盖节点，避免除以零。
    if (count > 0 && x == nodes[(count - 1) * 4]) count--;
    final int index = count * 4;
    nodes[index] = x;
    nodes[index + 1] = halfHeight - level * halfHeight;
    count++;
  }
  flushRun();
  return path;
}

/// 固定 -60..0 dBFS 的归一化振幅（0..1）；非有限或负值静音化。
double _amplitudeLevel(AmplitudePoint point) {
  final double magnitude = math.max(
    _finiteMagnitude(point.rms),
    _finiteMagnitude(point.peak) * 0.6,
  );
  final double db = magnitude <= 0
      ? -60
      : 20 * math.log(magnitude) / math.ln10;
  return ((db + 60) / 60).clamp(0.0, 1.0);
}

/// 固定水平渐隐的包络/基线画笔；每帧仅平移路径并裁切成固定画布渐隐。
final class WaveformEnvelopePainter {
  WaveformEnvelopePainter({
    required this.color,
    required Size size,
    this.baselineColor,
    this.baselineAlpha = 0.16,
    List<double> fadeStops = const <double>[0, 0.2, 0.8, 1],
  }) : baseline = Paint()..strokeWidth = 1,
       envelope = Paint()..style = PaintingStyle.fill {
    if (size.width.isFinite &&
        size.width > 0 &&
        size.height.isFinite &&
        size.height > 0) {
      envelope.shader = Gradient.linear(
        Offset.zero,
        Offset(size.width, 0),
        <Color>[
          color.withValues(alpha: 0),
          color,
          color,
          color.withValues(alpha: 0),
        ],
        fadeStops,
      );
    }
  }

  final Color color;
  final Color? baselineColor;
  final double baselineAlpha;
  final Paint baseline;
  final Paint envelope;

  /// 绘制 [path]；屏幕坐标由 `anchorX + (originMs - positionMs) * pixelsPerMs` 平移得到。
  void paint(
    Canvas canvas,
    Size size, {
    required Path path,
    required double originMs,
    required double anchorX,
    required double positionMs,
    required double pixelsPerMs,
    double opacity = 1,
  }) {
    final double mid = size.height / 2;
    baseline.color = (baselineColor ?? color).withValues(
      alpha: baselineAlpha * opacity,
    );
    canvas.drawLine(Offset(0, mid), Offset(size.width, mid), baseline);
    if (!pixelsPerMs.isFinite || pixelsPerMs <= 0) return;
    final double translation = anchorX + (originMs - positionMs) * pixelsPerMs;
    if (!translation.isFinite) return;
    // 先按平移后的坐标裁切路径，再恢复画布坐标填充，使渐变固定在画布两侧。
    canvas.save();
    canvas.translate(translation, 0);
    canvas.clipPath(path);
    canvas.translate(-translation, 0);
    envelope.color = color.withValues(alpha: opacity);
    canvas.drawRect(Offset.zero & size, envelope);
    canvas.restore();
  }
}

void _emitEnvelopeRun(Path path, Float64List nodes, int count, double height) {
  // 相邻割线异号时切线归零；否则取较小斜率，保持 C1 连续和单调。
  double startSlope = _slope(nodes, 0, count);
  for (int i = 0; i < count - 1; i++) {
    final int index = i * 4;
    final double startY = nodes[index + 1];
    final double endY = nodes[index + 5];
    final double third = (nodes[index + 4] - nodes[index]) / 3;
    final double endSlope = _slope(nodes, i + 1, count);
    final double low = math.min(startY, endY);
    final double high = math.max(startY, endY);
    // 限制控制点，利用 Bézier 凸包性质保证每段不超过端点范围。
    nodes[index + 2] = (startY + startSlope * third).clamp(low, high);
    nodes[index + 3] = (endY - endSlope * third).clamp(low, high);
    startSlope = endSlope;
  }

  path.moveTo(nodes[0], nodes[1]);
  for (int i = 0; i < count - 1; i++) {
    final int index = i * 4;
    final double third = (nodes[index + 4] - nodes[index]) / 3;
    path.cubicTo(
      nodes[index] + third,
      nodes[index + 2],
      nodes[index + 4] - third,
      nodes[index + 3],
      nodes[index + 4],
      nodes[index + 5],
    );
  }
  final int last = (count - 1) * 4;
  path.lineTo(nodes[last], height - nodes[last + 1]);
  for (int i = count - 2; i >= 0; i--) {
    final int index = i * 4;
    final double third = (nodes[index + 4] - nodes[index]) / 3;
    // 复用上边界控制点，以逆序镜像，保证两侧完全对称。
    path.cubicTo(
      nodes[index + 4] - third,
      height - nodes[index + 3],
      nodes[index] + third,
      height - nodes[index + 2],
      nodes[index],
      height - nodes[index + 1],
    );
  }
  path.close();
}

void _emitTick(Path path, Float64List nodes, double halfHeight, double width) {
  final double x = nodes[0];
  final double amplitude = halfHeight - nodes[1];
  final double halfWidth = width / 2;
  path.addRect(
    Rect.fromLTRB(
      x - halfWidth,
      halfHeight - amplitude,
      x + halfWidth,
      halfHeight + amplitude,
    ),
  );
}

double _slope(Float64List nodes, int index, int count) {
  final int offset = index * 4;
  if (index == 0) {
    return (nodes[5] - nodes[1]) / (nodes[4] - nodes[0]);
  }
  final double before =
      (nodes[offset + 1] - nodes[offset - 3]) /
      (nodes[offset] - nodes[offset - 4]);
  if (index == count - 1) return before;
  final double after =
      (nodes[offset + 5] - nodes[offset + 1]) /
      (nodes[offset + 4] - nodes[offset]);
  if (before == 0 || after == 0 || before.sign != after.sign) return 0;
  return before.sign * math.min(before.abs(), after.abs());
}

double _finiteMagnitude(double value) =>
    value.isFinite && value > 0 ? value : 0;
