/// 底部浮动胶囊共用几何。
///
/// 阅读区选段（常用）胶囊、回到最新按钮与录音页播放倍速胶囊使用同一安全区
/// 底线、胶囊高度与叠放间距；倍速胶囊的底边据此在“常用胶囊可见 / 隐藏”之间
/// 连续升降，避免切页或回放开关时出现位置瞬移。
///
/// 数值均为相对安全区底边的逻辑像素。
library;

final class FloatingCapsuleMetrics {
  const FloatingCapsuleMetrics._();

  /// 最底层浮动件距安全区底边。
  static const double bottomInset = 12;

  /// 单个圆形 / 图标按钮的命中与布局边长。
  static const double controlSize = 48;

  /// 胶囊上下内边距；与 [controlSize] 相加得到 [height]。
  static const double verticalPadding = 2;

  /// 胶囊实际高度。
  static const double height = controlSize + verticalPadding * 2;

  /// 两层底部浮动胶囊之间的间距。
  static const double stackGap = 8;

  /// 播放倍速胶囊的底边内边距：常用胶囊可见时抬到其上方，隐藏时落回同一底线。
  static double speedCapsuleBottom({required bool commonCapsuleVisible}) =>
      bottomInset + (commonCapsuleVisible ? height + stackGap : 0);
}
