/// 底部浮动胶囊共用几何（相对安全区底边的逻辑像素）。
library;

final class FloatingCapsuleMetrics {
  const FloatingCapsuleMetrics._();

  static const double bottomInset = 12;
  static const double controlSize = 48;
  static const double verticalPadding = 2;
  static const double height = controlSize + verticalPadding * 2;
  static const double stackGap = 8;

  static double speedCapsuleBottom({required bool commonCapsuleVisible}) =>
      bottomInset + (commonCapsuleVisible ? height + stackGap : 0);
}
