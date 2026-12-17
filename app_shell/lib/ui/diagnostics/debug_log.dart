/// 进程内结构化调试日志。
///
/// 默认关闭；只有在设置页显式开启并选中分类后，`write` 才会真正记录。日志只承载
/// 状态与分类等低敏信息，调用方禁止写入正文、文件路径、凭据或会话标识。内存固定
/// 有界（默认 200 条），单条消息也会截断，避免长时间运行后无限增长。
library;

import 'dart:collection';

import 'package:flutter/foundation.dart';

/// 日志分类；与功能边界一一对应，设置页可独立勾选。
enum DebugLogCategory {
  playback('播放'),
  recording('录音'),
  asr('语音识别'),
  data('数据'),
  app('应用');

  const DebugLogCategory(this.label);

  /// 设置页展示名。
  final String label;

  /// 持久化用的稳定标识。
  String get wireName => name;
}

/// 日志等级；数值越大越严重。阈值语义为“记录 `level >= threshold`”。
enum DebugLogLevel {
  debug('调试'),
  info('信息'),
  warning('警告'),
  error('错误');

  const DebugLogLevel(this.label);

  /// 设置页展示名。
  final String label;

  /// 持久化用的稳定标识。
  String get wireName => name;
}

/// 一条已记录日志；[sequence] 单调递增，供界面稳定排序与去重。
@immutable
final class DebugLogEntry {
  const DebugLogEntry({
    required this.sequence,
    required this.at,
    required this.category,
    required this.level,
    required this.message,
  });

  final int sequence;
  final DateTime at;
  final DebugLogCategory category;
  final DebugLogLevel level;
  final String message;

  /// 单行可读文本；不含任何调用方之外的推断字段。
  String get displayText {
    final String hh = at.hour.toString().padLeft(2, '0');
    final String mm = at.minute.toString().padLeft(2, '0');
    final String ss = at.second.toString().padLeft(2, '0');
    final String marker = switch (level) {
      DebugLogLevel.debug => '·',
      DebugLogLevel.info => 'i',
      DebugLogLevel.warning => '!',
      DebugLogLevel.error => 'E',
    };
    return '$hh:$mm:$ss $marker ${category.label} $message';
  }
}

/// 日志总线。
///
/// 单例 [instance] 供生产代码直接写入；测试可构造独立实例并注入总开关与阈值，
/// 避免依赖上一条用例的全局状态。
final class DebugLog extends ChangeNotifier {
  DebugLog({int capacity = 200})
      : assert(capacity > 0),
        _capacity = capacity;

  /// 生产共用的全局实例。
  static final DebugLog instance = DebugLog();

  /// 单条消息最大长度；超出截断，防止异常堆栈等一次性撑大内存。
  static const int maxMessageLength = 240;

  final int _capacity;
  final ListQueue<DebugLogEntry> _entries = ListQueue<DebugLogEntry>();
  final Map<DebugLogCategory, DebugLogLevel> _thresholds = <DebugLogCategory, DebugLogLevel>{};
  bool _enabled = false;
  int _sequence = 0;

  /// 总开关；关闭时 [write] 立即返回，不做任何字符串处理。
  bool get enabled => _enabled;

  /// 当前启用的分类及其等级阈值（不可变快照）。
  Map<DebugLogCategory, DebugLogLevel> get thresholds =>
      Map<DebugLogCategory, DebugLogLevel>.unmodifiable(_thresholds);

  /// 是否记录该分类；未出现在阈值表中的分类视为未选中。
  bool isCategoryEnabled(DebugLogCategory category) =>
      _enabled && _thresholds.containsKey(category);

  /// 当前保留的日志条数。
  int get length => _entries.length;

  /// 按从旧到新排序的留存日志；[limit] 只取最近若干条，仍保持旧→新。
  List<DebugLogEntry> recentEntries({int limit = 100}) {
    if (limit <= 0 || _entries.isEmpty) return const <DebugLogEntry>[];
    final int start = _entries.length > limit ? _entries.length - limit : 0;
    return List<DebugLogEntry>.unmodifiable(_entries.skip(start));
  }

  /// 设置总开关与分类阈值；[thresholds] 的键即被选中的分类。
  void configure({
    required bool enabled,
    Map<DebugLogCategory, DebugLogLevel> thresholds = const <DebugLogCategory, DebugLogLevel>{},
  }) {
    final bool changed = _enabled != enabled || !mapEquals(_thresholds, thresholds);
    _enabled = enabled;
    _thresholds
      ..clear()
      ..addAll(thresholds);
    if (changed) notifyListeners();
  }

  /// 写入一条日志；关闭、未选中分类或低于阈值时静默丢弃。
  void write(DebugLogCategory category, DebugLogLevel level, String message) {
    if (!_enabled) return;
    final DebugLogLevel? threshold = _thresholds[category];
    if (threshold == null || level.index < threshold.index) return;
    final String text = message.length > maxMessageLength
        ? '${message.substring(0, maxMessageLength)}…'
        : message;
    _entries.addLast(DebugLogEntry(
      sequence: ++_sequence,
      at: DateTime.now(),
      category: category,
      level: level,
      message: text,
    ));
    while (_entries.length > _capacity) {
      _entries.removeFirst();
    }
    notifyListeners();
  }

  /// 清空留存日志；不改变总开关与阈值。
  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    notifyListeners();
  }
}
