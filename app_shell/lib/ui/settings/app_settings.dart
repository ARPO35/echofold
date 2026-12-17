/// 界面偏好与性能采样入口：非敏感设置写入 `settings` 表，缺值回退默认。
///
/// 与既有 `llm.settings.v1` 完全独立，旧数据没有 `ui.settings.v1` 行时按默认值启动；
/// 新增字段逐项容错，损坏项只回退自身默认。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../data/echo_database.dart';
import '../../playback/scratch_audio.dart' show ScratchConfig;
import '../diagnostics/debug_log.dart';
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
  static const int maxDragInertiaMs = 300;
  static const int maxTapeStopMs = 600;
  static const int minPerformanceWindowMs = 1000;
  static const int maxPerformanceWindowMs = 10000;
  static const int defaultPerformanceWindowMs = 3000;

  final EchoDatabase? _database;
  final FrameTimingMonitor performance;
  final ValueNotifier<ScratchConfig> _scratch =
      ValueNotifier<ScratchConfig>(const ScratchConfig());

  bool _performanceEnabled = false;
  Set<PerformanceMetric> _performanceMetrics = <PerformanceMetric>{...defaultPerformanceMetrics};
  int _performanceWindowMs = defaultPerformanceWindowMs;
  bool _performanceRefresh60Hz = false;
  bool _debugLogEnabled = false;
  Set<DebugLogCategory> _debugLogCategories = <DebugLogCategory>{...DebugLogCategory.values};
  Map<DebugLogCategory, DebugLogLevel> _debugLogLevels = <DebugLogCategory, DebugLogLevel>{
    for (final DebugLogCategory category in DebugLogCategory.values) category: DebugLogLevel.info,
  };
  bool _disposed = false;
  Future<void>? _loadFuture;

  /// 当前回放搓碟参数；默认拖动惯性 100 ms、TapeStop 180 ms。
  ScratchConfig get scratchConfig => _scratch.value;

  /// 供播放集成监听；启动加载与设置页调节都经同一 [ValueListenable] 发布。
  ValueListenable<ScratchConfig> get scratchConfigListenable => _scratch;

  bool get performanceEnabled => _performanceEnabled;

  Set<PerformanceMetric> get performanceMetrics =>
      Set<PerformanceMetric>.unmodifiable(_performanceMetrics);

  /// 性能折线图滑动时间窗口时长（毫秒），范围 1–10 秒，默认 3 秒。
  int get performanceWindowMs => _performanceWindowMs;

  /// 性能折线图 60Hz 连续重绘开关，默认关闭。
  bool get performanceRefresh60Hz => _performanceRefresh60Hz;

  /// 调试日志总开关；日常默认关闭。
  bool get debugLogEnabled => _debugLogEnabled;

  /// 当前选中的日志分类；未选中的分类不记录。
  Set<DebugLogCategory> get debugLogCategories =>
      Set<DebugLogCategory>.unmodifiable(_debugLogCategories);

  /// 分类阈值；未选中的分类仍返回其上次选择，便于重新勾选时保持等级。
  DebugLogLevel debugLogLevel(DebugLogCategory category) =>
      _debugLogLevels[category] ?? DebugLogLevel.info;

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
    performance.configure(enabled: _performanceEnabled, metrics: _performanceMetrics);
    _applyDebugLogConfig();
    // 设置行读取本身是数据边界；放在配置生效之后，让“持久化开启”在冷启动也可见。
    DebugLog.instance.write(DebugLogCategory.data, DebugLogLevel.info, 'settings.loaded');
    notifyListeners();
  }

  /// 设置拖动惯性；限制在 0–300 ms，0 表示松手即停。
  Future<void> setScratchDragInertiaMs(int value) async {
    await load();
    final int next = value.clamp(0, maxDragInertiaMs);
    if (_disposed || _scratch.value.dragInertiaMs == next) return;
    _scratch.value = _scratch.value.copyWith(dragInertiaMs: next);
    notifyListeners();
    await _persist();
  }

  /// 设置 TapeStop 时长；限制在 0–600 ms，与拖动惯性互相独立。
  Future<void> setScratchTapeStopMs(int value) async {
    await load();
    final int next = value.clamp(0, maxTapeStopMs);
    if (_disposed || _scratch.value.tapeStopMs == next) return;
    _scratch.value = _scratch.value.copyWith(tapeStopMs: next);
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
    final Set<PerformanceMetric> next = _toggled(_performanceMetrics, metric, enabled);
    if (setEquals(_performanceMetrics, next)) return;
    _performanceMetrics = next;
    performance.setMetricEnabled(metric, enabled);
    notifyListeners();
    await _persist();
  }

  /// 设置性能折线图窗口时长；限制在 1–10 秒。
  Future<void> setPerformanceWindowMs(int value) async {
    await load();
    final int next = value.clamp(minPerformanceWindowMs, maxPerformanceWindowMs);
    if (_disposed || _performanceWindowMs == next) return;
    _performanceWindowMs = next;
    performance.setWindow(Duration(milliseconds: next));
    notifyListeners();
    await _persist();
  }

  /// 开关 60Hz 连续重绘；默认关闭，关闭时立即取消刷新定时器。
  Future<void> setPerformanceRefresh60Hz(bool value) async {
    await load();
    if (_disposed || _performanceRefresh60Hz == value) return;
    _performanceRefresh60Hz = value;
    performance.setRefresh60Hz(value);
    notifyListeners();
    await _persist();
  }

  Future<void> setDebugLogEnabled(bool value) async {
    await load();
    if (_disposed || _debugLogEnabled == value) return;
    _debugLogEnabled = value;
    _applyDebugLogConfig();
    notifyListeners();
    await _persist();
  }

  Future<void> setDebugLogCategory(DebugLogCategory category, bool enabled) async {
    await load();
    if (_disposed) return;
    final Set<DebugLogCategory> next = _toggled(_debugLogCategories, category, enabled);
    if (setEquals(_debugLogCategories, next)) return;
    _debugLogCategories = next;
    _applyDebugLogConfig();
    notifyListeners();
    await _persist();
  }

  Future<void> setDebugLogLevel(DebugLogCategory category, DebugLogLevel level) async {
    await load();
    if (_disposed || debugLogLevel(category) == level) return;
    _debugLogLevels = <DebugLogCategory, DebugLogLevel>{..._debugLogLevels, category: level};
    _applyDebugLogConfig();
    notifyListeners();
    await _persist();
  }

  static Set<T> _toggled<T>(Set<T> current, T value, bool enabled) {
    final Set<T> next = <T>{...current};
    if (enabled) {
      next.add(value);
    } else {
      next.remove(value);
    }
    return next;
  }

  /// 只把已选分类及其阈值交给日志总线；总开关负责日常静默。
  void _applyDebugLogConfig() {
    DebugLog.instance.configure(
      enabled: _debugLogEnabled,
      thresholds: <DebugLogCategory, DebugLogLevel>{
        for (final DebugLogCategory category in _debugLogCategories)
          category: debugLogLevel(category),
      },
    );
  }

  void _applyStored(_StoredUiSettings stored) {
    _scratch.value = stored.scratchConfig;
    _performanceEnabled = stored.performanceEnabled;
    _performanceMetrics = stored.performanceMetrics;
    _performanceWindowMs = stored.performanceWindowMs;
    _performanceRefresh60Hz = stored.performanceRefresh60Hz;
    performance
      ..setWindow(Duration(milliseconds: _performanceWindowMs))
      ..setRefresh60Hz(_performanceRefresh60Hz);
    _debugLogEnabled = stored.debugLogEnabled;
    _debugLogCategories = stored.debugLogCategories;
    _debugLogLevels = stored.debugLogLevels;
  }

  Future<void> _persist() async {
    final EchoDatabase? database = _database;
    if (database == null || _disposed) return;
    try {
      await database.into(database.settings).insertOnConflictUpdate(
            SettingRow(
              settingKey: storageKey,
              settingValue: jsonEncode(<String, Object?>{
                'scratch': <String, Object?>{
                  'dragInertiaMs': _scratch.value.dragInertiaMs,
                  'tapeStopMs': _scratch.value.tapeStopMs,
                },
                'performance': <String, Object?>{
                  'enabled': _performanceEnabled,
                  'metrics': <String>[
                    for (final PerformanceMetric metric in _performanceMetrics) metric.name,
                  ],
                  'windowMs': _performanceWindowMs,
                  'refresh60Hz': _performanceRefresh60Hz,
                },
                'logging': <String, Object?>{
                  'enabled': _debugLogEnabled,
                  'categories': <String>[
                    for (final DebugLogCategory category in _debugLogCategories)
                      category.wireName,
                  ],
                  'levels': <String, String>{
                    for (final DebugLogCategory category in DebugLogCategory.values)
                      category.wireName: debugLogLevel(category).wireName,
                  },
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
    _scratch.dispose();
    super.dispose();
  }
}

/// 性能叠图：总开关关闭后不参与布局；开启时在页面右上角显示半透明图。
///
/// 悬浮层始终 [IgnorePointer] 点击穿透，退出开始即屏蔽语义；淡出结束释放
/// [FrameTimingChart]。减少动态效果时立即切换。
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
        final Widget child = enabled
            ? FrameTimingChart(key: _chartKey, monitor: settings.performance)
            : const SizedBox.shrink(key: _hiddenKey);
        // 减少动态效果：直接换子节点，不保留任何过渡帧。
        final Widget content = motion.reduceMotion
            ? child
            : AnimatedSwitcher(
                duration: motion.fade,
                reverseDuration: motion.fade,
                switchInCurve: motion.fadeCurve,
                switchOutCurve: motion.fadeCurve,
                // 默认 Stack 会裁剪位移出的部分，这里不裁剪以免淡出时削顶。
                layoutBuilder: (Widget? currentChild, List<Widget> previousChildren) => Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.center,
                  children: <Widget>[
                    ...previousChildren,
                    if (currentChild case final Widget child) child,
                  ],
                ),
                transitionBuilder: (Widget child, Animation<double> animation) => FadeTransition(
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
    required this.scratchConfig,
    required this.performanceEnabled,
    required this.performanceMetrics,
    required this.performanceWindowMs,
    required this.performanceRefresh60Hz,
    required this.debugLogEnabled,
    required this.debugLogCategories,
    required this.debugLogLevels,
  });

  final ScratchConfig scratchConfig;
  final bool performanceEnabled;
  final Set<PerformanceMetric> performanceMetrics;
  final int performanceWindowMs;
  final bool performanceRefresh60Hz;
  final bool debugLogEnabled;
  final Set<DebugLogCategory> debugLogCategories;
  final Map<DebugLogCategory, DebugLogLevel> debugLogLevels;

  static _StoredUiSettings decode(String? raw) {
    final _StoredUiSettings defaults = _StoredUiSettings(
      scratchConfig: const ScratchConfig(),
      performanceEnabled: false,
      performanceMetrics: defaultPerformanceMetrics,
      performanceWindowMs: AppSettings.defaultPerformanceWindowMs,
      performanceRefresh60Hz: false,
      debugLogEnabled: false,
      debugLogCategories: <DebugLogCategory>{...DebugLogCategory.values},
      debugLogLevels: <DebugLogCategory, DebugLogLevel>{
        for (final DebugLogCategory category in DebugLogCategory.values)
          category: DebugLogLevel.info,
      },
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

    bool performanceEnabled = defaults.performanceEnabled;
    Set<PerformanceMetric> performanceMetrics = defaults.performanceMetrics;
    int performanceWindowMs = defaults.performanceWindowMs;
    bool performanceRefresh60Hz = defaults.performanceRefresh60Hz;
    final Object? performance = map['performance'];
    if (performance is Map<String, dynamic>) {
      final Object? enabled = performance['enabled'];
      if (enabled is bool) performanceEnabled = enabled;
      performanceMetrics = _decodeEnumSet(
        raw: performance['metrics'],
        values: PerformanceMetric.values,
        id: (PerformanceMetric metric) => metric.name,
        fallback: defaults.performanceMetrics,
      );
      performanceWindowMs = _clampInt(
        performance['windowMs'],
        AppSettings.minPerformanceWindowMs,
        AppSettings.maxPerformanceWindowMs,
        defaults.performanceWindowMs,
      );
      final Object? refresh60Hz = performance['refresh60Hz'];
      if (refresh60Hz is bool) performanceRefresh60Hz = refresh60Hz;
    }

    final Object? rawLogging = map['logging'];
    final Map<String, dynamic>? logging = rawLogging is Map<String, dynamic> ? rawLogging : null;
    final Object? logEnabled = logging?['enabled'];
    final Set<DebugLogCategory> categories = _decodeEnumSet(
      raw: logging?['categories'],
      values: DebugLogCategory.values,
      id: (DebugLogCategory category) => category.wireName,
      fallback: defaults.debugLogCategories,
    );
    final Map<DebugLogCategory, DebugLogLevel> levels =
        <DebugLogCategory, DebugLogLevel>{...defaults.debugLogLevels};
    final Object? rawLevels = logging?['levels'];
    if (rawLevels is Map<String, dynamic>) {
      for (final DebugLogCategory category in DebugLogCategory.values) {
        final Object? name = rawLevels[category.wireName];
        if (name is! String) continue;
        for (final DebugLogLevel level in DebugLogLevel.values) {
          if (level.wireName == name) levels[category] = level;
        }
      }
    }
    return _StoredUiSettings(
      scratchConfig: _decodeScratch(map, defaults),
      performanceEnabled: performanceEnabled,
      performanceMetrics: performanceMetrics,
      performanceWindowMs: performanceWindowMs,
      performanceRefresh60Hz: performanceRefresh60Hz,
      debugLogEnabled: logEnabled is bool ? logEnabled : defaults.debugLogEnabled,
      debugLogCategories: categories,
      debugLogLevels: levels,
    );
  }

  /// 枚举集合解码：显式空数组表示“全部关闭”；非空却全是未知项才回退默认。
  static Set<T> _decodeEnumSet<T>({
    required Object? raw,
    required List<T> values,
    required String Function(T value) id,
    required Set<T> fallback,
  }) {
    if (raw is! List<dynamic>) return fallback;
    final Map<String, T> byId = <String, T>{for (final T value in values) id(value): value};
    final Set<T> parsed = <T>{
      for (final Object? name in raw)
        if (name is String && byId[name] != null) byId[name]!,
    };
    return raw.isEmpty || parsed.isNotEmpty ? parsed : fallback;
  }

  /// 新结构优先；没有 `scratch` 时用旧 `scrubEasing` 迁移：false → 惯性 0 ms，
  /// TapeStop 保持独立默认 180 ms。
  static ScratchConfig _decodeScratch(Map<String, dynamic> map, _StoredUiSettings defaults) {
    final int defaultDrag = defaults.scratchConfig.dragInertiaMs;
    final int defaultTape = defaults.scratchConfig.tapeStopMs;
    final Object? scratch = map['scratch'];
    if (scratch is Map<String, dynamic>) {
      return ScratchConfig(
        dragInertiaMs: _clampInt(scratch['dragInertiaMs'], 0, AppSettings.maxDragInertiaMs, defaultDrag),
        tapeStopMs: _clampInt(scratch['tapeStopMs'], 0, AppSettings.maxTapeStopMs, defaultTape),
      );
    }
    final Object? legacy = map['scrubEasing'];
    if (legacy is bool) {
      return defaults.scratchConfig.copyWith(dragInertiaMs: legacy ? defaultDrag : 0);
    }
    return defaults.scratchConfig;
  }

  static int _clampInt(Object? value, int min, int max, int fallback) {
    if (value is! num || value.isNaN) return fallback;
    final int rounded = value.round();
    if (rounded < min) return min;
    if (rounded > max) return max;
    return rounded;
  }
}
