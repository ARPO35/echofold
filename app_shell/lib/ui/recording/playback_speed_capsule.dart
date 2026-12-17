import 'package:flutter/material.dart';

import '../floating_capsule_metrics.dart';
import '../motion/echo_motion.dart';

/// 底部播放倍速胶囊：4 个 48px 槽位共用一个滑动圆点标记，右末为退出按钮。
class PlaybackSpeedCapsule extends StatelessWidget {
  const PlaybackSpeedCapsule({
    super.key,
    required this.speed,
    required this.onSpeedSelected,
    required this.onExit,
    this.speeds = const <double>[1, 1.5, 2, 3],
  });

  final double speed;
  final ValueChanged<double> onSpeedSelected;
  final VoidCallback onExit;
  final List<double> speeds;

  static const double _slot = FloatingCapsuleMetrics.controlSize;
  static const double _marker = 40;

  int get _selectedIndex {
    final int index = speeds.indexWhere((double value) => (value - speed).abs() < 0.001);
    return index < 0 ? 0 : index;
  }

  static String _label(double value) =>
      value == value.roundToDouble() ? value.toStringAsFixed(0) : value.toString();

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final EchoMotion motion = EchoMotion.of(context);
    final bool dark = colors.brightness == Brightness.dark;
    final Color markerColor = dark ? colors.surfaceContainerLowest : colors.inverseSurface;
    final Color markerTextColor = dark ? colors.onSurface : colors.onInverseSurface;
    final int selected = _selectedIndex;

    return Material(
      color: colors.surfaceContainerHigh,
      elevation: 3,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: FloatingCapsuleMetrics.verticalPadding),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: speeds.length * _slot,
              height: _slot,
              child: Stack(
                children: <Widget>[
                  AnimatedPositionedDirectional(
                    start: selected * _slot + (_slot - _marker) / 2,
                    top: (_slot - _marker) / 2,
                    width: _marker,
                    height: _marker,
                    duration: motion.reduceMotion ? Duration.zero : motion.base,
                    curve: motion.geometryCurve,
                    child: Container(
                      key: const Key('playback-speed-marker'),
                      decoration: BoxDecoration(color: markerColor, shape: BoxShape.circle),
                    ),
                  ),
                  Row(
                    children: <Widget>[
                      for (int i = 0; i < speeds.length; i++)
                        Semantics(
                          key: Key('playback-speed-${_label(speeds[i])}'),
                          button: true,
                          selected: i == selected,
                          label: '${_label(speeds[i])}x',
                          onTap: () => onSpeedSelected(speeds[i]),
                          excludeSemantics: true,
                          child: InkResponse(
                            onTap: () => onSpeedSelected(speeds[i]),
                            radius: _slot / 2,
                            containedInkWell: true,
                            customBorder: const CircleBorder(),
                            child: SizedBox(
                              width: _slot,
                              height: _slot,
                              child: Center(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    '${_label(speeds[i])}x',
                                    style: TextStyle(
                                      color: i == selected ? markerTextColor : colors.onSurfaceVariant,
                                      fontWeight: i == selected ? FontWeight.w600 : FontWeight.w500,
                                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              key: const Key('playback-exit'),
              tooltip: '退出回放',
              icon: const Icon(Icons.close),
              color: colors.onSurfaceVariant,
              onPressed: onExit,
            ),
          ],
        ),
      ),
    );
  }
}
