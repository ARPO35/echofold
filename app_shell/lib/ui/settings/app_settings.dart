/// 界面偏好与性能采样入口：非敏感设置写入 `settings` 表，缺值回退默认。
///
/// 该存储与既有 `llm.settings.v1` 完全独立，旧数据没有 `ui.settings.v1` 行时
/// 不迁移、不覆盖，按默认值启动；新增字段逐项容错，损坏项只回退自身默认。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../data/echo_database.dart';
import '../diagnostics/frame_timing_monitor.dart';
import '../motion/echo_motion.dart';

/// 设置页与性能叠图共享的可持久化 UI 偏好。
final class AppSettings extends ChangeNotifier {
  AppSettings(EchoDatabase? database, {FrameTimingMonitor? performance})
      : _database = database,
        performance = performance ?? FrameTimingMonitor() {
    unawaited(load());
  }

  /// 非敏感 UI 偏好的唯一键；与 BYOK 的 `llm.settings.v1` 分离。
  static const String storageKey = 'ui.settings.v1';

  final EchoDatabase? _database;
  final FrameTimingMonitor performance;
  final ValueNotifier<bool> _scrubEasing = ValueNotifier<bool>(true);

  bool _performanceEnabled = false;
  Set<PerformanceMetric> _performanceMetrics = <PerformanceMetric>{
    ...defaultPerformanceMetrics,
  };
  bool _disposed = false;
  Future<void>? _loadFuture;

  /// 搓碟缓动开关；默认开启。播放模块只读运行时值，不另建持久层。
  bool get scrubEasing => _scrubEasing.value;

  /// 供播放集成监听；默认 true。
  ValueListenable<bool> get scrubEasingListenable => _scrubEasing;

  bool get performanceEnabled => _performanceEnabled;

  Set<PerformanceMetric> get performanceMetrics =>
      Set<PerformanceMetric>.unmodifiable(_performanceMetrics);

  Future<void> load() => _loadFuture ??= _loadOnce();

  Future<void> _loadOnce() async {
    if (_disposed) return;
    String? raw;
    final EchoDatabase? database = _database;
    if (database != null) {
      try {
        final SettingRow? row = await (database.select(database.settings)
              ..where((Settings table) => table.settingKey.equals(storageKey)))
            .getSingleOrNull();
        raw = row?.settingValue;
      } on Object {
        raw = null;
      }
    }
    if (_disposed) return;
    _applyStored(_StoredUiSettings.decode(raw));
    performance.configure(
      enabled: _performanceEnabled,
      metrics: _performanceMetrics,
    );
    notifyListeners();
  }

  Future<void> setScrubEasing(bool value) async {
    await load();
    if (_disposed || _scrubEasing.value == value) return;
    _scrubEasing.value = value;
    notifyListeners();
    await _persist();
  }

  Future<void> setPerformanceEnabled(bool value) async {
    await load();
    if (_disposed || _performanceEnabled == value) return;
    _performanceEnabled = value;
    performance.configure(enabled: value, metrics: _performanceMetrics);
    notifyListeners();
    await _persist();
  }

  Future<void> setPerformanceMetric(PerformanceMetric metric, bool enabled) async {
    await load();
    if (_disposed) return;
    final Set<PerformanceMetric> next = <PerformanceMetric>{..._performanceMetrics};
    if (enabled) {
      next.add(metric);
    } else {
      next.remove(metric);
    }
    if (setEquals(_performanceMetrics, next)) return;
    _performanceMetrics = next;
    performance.setMetricEnabled(metric, enabled);
    notifyListeners();
    await _persist();
  }

  void _applyStored(_StoredUiSettings stored) {
    _scrubEasing.value = stored.scrubEasing;
    _performanceEnabled = stored.performanceEnabled;
    _performanceMetrics = stored.performanceMetrics;
  }

  Future<void> _persist() async {
    final EchoDatabase? database = _database;
    if (database == null || _disposed) return;
    try {
      await database.into(database.settings).insertOnConflictUpdate(
            SettingRow(
              settingKey: storageKey,
              settingValue: jsonEncode(<String, Object?>{
                'scrubEasing': _scrubEasing.value,
                'performance': <String, Object?>{
                  'enabled': _performanceEnabled,
                  'metrics': <String>[
                    for (final PerformanceMetric metric in _performanceMetrics)
                      metric.name,
                  ],
                },
              }),
            ),
          );
    } on Object {
      // 偏好写入失败不阻断当前交互；下次成功保存会整体覆盖。
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    performance.dispose();
    _scrubEasing.dispose();
    super.dispose();
  }
}

/// 性能叠图：总开关关闭后不参与布局；开启时在页面右上角显示半透明图。
///
/// 直接放在页面 Stack 里。进、退都用 [AnimatedSwitcher] 做淡入淡出并附带小幅
/// 垂直位移，曲线与时长取 [EchoMotion]；减少动态效果时不做过渡、立即切换。
/// 悬浮层始终 [IgnorePointer] 点击穿透，退出开始即屏蔽语义；淡出结束由
/// [AnimatedSwitcher] 释放 [FrameTimingChart]，动画期间不残留可命中组件。
class PerformanceChartOverlay extends StatelessWidget {
  const PerformanceChartOverlay({
    super.key,
    required this.settings,
    this.top = 8,
    this.right = 12,
  });

  final AppSettings settings;
  final double top;
  final double right;

  static const Key _chartKey = ValueKey<String>('performance-chart');
  static const Key _hiddenKey = ValueKey<String>('performance-chart-hidden');

  @override
  Widget build(BuildContext context) {
    final EchoMotion motion = EchoMotion.of(context);
    return ListenableBuilder(
      listenable: settings,
      builder: (BuildContext context, Widget? _) {
        final bool enabled = settings.performanceEnabled;
        final Widget chart = FrameTimingChart(
          key: _chartKey,
          monitor: settings.performance,
        );
        final Widget child = enabled ? chart : const SizedBox.shrink(key: _hiddenKey);
        // 减少动态效果：直接换子节点，不保留任何过渡帧。
        final Widget content = motion.reduceMotion
            ? child
            : AnimatedSwitcher(
                duration: motion.fade,
                reverseDuration: motion.fade,
                switchInCurve: motion.fadeCurve,
                switchOutCurve: motion.fadeCurve,
                // 默认 Stack 会裁剪位移出的部分，这里不裁剪以免淡出时削顶。
                layoutBuilder: (Widget? currentChild, List<Widget> previousChildren) =>
                    Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.center,
                      children: <Widget>[
                        ...previousChildren,
                        if (currentChild case final Widget child) child,
                      ],
                    ),
                transitionBuilder:
                    (Widget child, Animation<double> animation) => FadeTransition(
                  opacity: animation,
                  child: AnimatedBuilder(
                    animation: animation,
                    builder: (BuildContext context, Widget? inner) => Transform.translate(
                      offset: Offset(0, -motion.titleShift * (1 - animation.value)),
                      child: inner,
                    ),
                    child: child,
                  ),
                ),
                child: child,
              );
        return Positioned(
          top: top,
          right: right,
          // 悬浮层始终让出点击，动画各阶段都不挡下层按钮。
          child: IgnorePointer(
            child: ExcludeSemantics(
              // 退出开始即屏蔽语义；不再等待淡出结束。
              excluding: !enabled,
              child: content,
            ),
          ),
        );
      },
    );
  }
}

/// `settings.value` 的 JSON 形态；缺值或非法类型回退默认，不抛异常。
final class _StoredUiSettings {
  const _StoredUiSettings({
    required this.scrubEasing,
    required this.performanceEnabled,
    required this.performanceMetrics,
  });

  final bool scrubEasing;
  final bool performanceEnabled;
  final Set<PerformanceMetric> performanceMetrics;

  static _StoredUiSettings decode(String? raw) {
    const _StoredUiSettings defaults = _StoredUiSettings(
      scrubEasing: true,
      performanceEnabled: false,
      performanceMetrics: defaultPerformanceMetrics,
    );
    if (raw == null || raw.trim().isEmpty) return defaults;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return defaults;
    }
    if (decoded is! Map<String, dynamic>) return defaults;
    final Map<String, dynamic> map = decoded;

    final bool scrubEasing =
        map['scrubEasing'] is bool ? map['scrubEasing'] as bool : defaults.scrubEasing;
    final Object? performance = map['performance'];
    if (performance is! Map<String, dynamic>) {
      return _StoredUiSettings(
        scrubEasing: scrubEasing,
        performanceEnabled: defaults.performanceEnabled,
        performanceMetrics: defaults.performanceMetrics,
      );
    }
    final bool enabled = performance['enabled'] is bool
        ? performance['enabled'] as bool
        : defaults.performanceEnabled;
    final Object? rawMetrics = performance['metrics'];
    Set<PerformanceMetric> metrics = <PerformanceMetric>{
      ...defaults.performanceMetrics,
    };
    if (rawMetrics is List<dynamic>) {
      final Set<PerformanceMetric> parsed = <PerformanceMetric>{};
      for (final Object? name in rawMetrics) {
        if (name is! String) continue;
        for (final PerformanceMetric metric in PerformanceMetric.values) {
          if (metric.name == name) parsed.add(metric);
        }
      }
      // 显式空数组表示“全部关闭”；非空却全是未知项才回退默认。
      if (rawMetrics.isEmpty || parsed.isNotEmpty) metrics = parsed;
    }
    return _StoredUiSettings(
      scrubEasing: scrubEasing,
      performanceEnabled: enabled,
      performanceMetrics: metrics,
    );
  }
}
