/// 字素渐显状态。
///
/// 只保留在内存里，不写偏好或数据库。已显示数量按字素簇计算；未显示的字素
/// 仍以透明样式参与排版，因此渐显不改变最终几何尺寸，也不影响命中与滚动。
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// 一次同步的输入。
final class RevealInput {
  const RevealInput(
    this.key,
    this.text, {
    this.inheritPrefix = 0,
    this.animate = true,
  });

  /// 段 ID（Partial 使用固定保留键）。
  final String key;

  /// 当前目标文字。
  final String text;

  /// 此前已经显示过的共同前缀长度（字素数）；Partial 到 FINAL 的接续靠它。
  final int inheritPrefix;

  /// 本次新增字素是否逐个渐显；false 表示立即完整。
  final bool animate;
}

final class _RevealEntry {
  _RevealEntry({required this.text, required this.shown, required this.total});

  String text;
  int shown;
  int total;

  /// 仅在尚未显示完时保留，显示完成后释放。
  List<String>? graphemes;
}

/// 按文档顺序推进的字素渐显状态。
final class TranscriptReveal {
  TranscriptReveal({this.step = const Duration(milliseconds: 24)});

  /// 每个字素的渐显步长。
  final Duration step;

  final Map<String, _RevealEntry> _entries = <String, _RevealEntry>{};
  List<String> _order = const <String>[];

  bool isKnown(String key) => _entries.containsKey(key);

  bool isPending(String key) {
    final _RevealEntry? entry = _entries[key];
    return entry != null && entry.shown < entry.total;
  }

  bool get hasPending {
    for (final String key in _order) {
      if (isPending(key)) {
        return true;
      }
    }
    return false;
  }

  void reset() {
    _entries.clear();
    _order = const <String>[];
  }

  /// 同步目标文字；[inputs] 必须按文档顺序排列。
  void sync(List<RevealInput> inputs) {
    final Set<String> alive = <String>{};
    final List<String> order = <String>[];
    for (final RevealInput input in inputs) {
      alive.add(input.key);
      order.add(input.key);
      final List<String> next = input.text.characters.toList();
      final _RevealEntry? entry = _entries[input.key];
      if (entry == null) {
        final int shown = input.animate
            ? math.min(math.max(input.inheritPrefix, 0), next.length)
            : next.length;
        _entries[input.key] =
            _RevealEntry(text: input.text, shown: shown, total: next.length);
        if (shown < next.length) {
          _entries[input.key]!.graphemes = next;
        }
        continue;
      }
      if (entry.text == input.text) {
        continue;
      }
      final List<String> previous = entry.graphemes ?? entry.text.characters.toList();
      int common = 0;
      while (common < previous.length &&
          common < next.length &&
          previous[common] == next[common]) {
        common++;
      }
      entry.text = input.text;
      entry.total = next.length;
      entry.graphemes = null;
      entry.shown = math.min(entry.shown, common);
      if (entry.shown >= next.length) {
        continue;
      }
      if (input.animate) {
        entry.graphemes = next;
      } else {
        entry.shown = next.length;
      }
    }
    _entries.removeWhere((String key, _) => !alive.contains(key));
    _order = order;
  }

  /// 当前已显示的文字（完整字素前缀）。未登记的键返回空串。
  String shownText(String key) {
    final _RevealEntry? entry = _entries[key];
    if (entry == null) {
      return '';
    }
    if (entry.shown >= entry.total) {
      return entry.text;
    }
    final List<String> graphemes = entry.graphemes ??= entry.text.characters.toList();
    return graphemes.take(entry.shown).join();
  }

  /// 按文档顺序一次性揭示 [graphemes] 个字素；返回是否有变化。
  bool advance(int graphemes) {
    if (graphemes <= 0) {
      return false;
    }
    int remaining = graphemes;
    bool changed = false;
    for (final String key in _order) {
      if (remaining <= 0) {
        break;
      }
      final _RevealEntry? entry = _entries[key];
      if (entry == null || entry.shown >= entry.total) {
        continue;
      }
      final int take = math.min(remaining, entry.total - entry.shown);
      entry.shown += take;
      remaining -= take;
      changed = true;
      if (entry.shown >= entry.total) {
        entry.graphemes = null;
      }
    }
    return changed;
  }

  /// 立即显示全部内容；不补播。
  void revealAll() {
    for (final _RevealEntry entry in _entries.values) {
      entry.shown = entry.total;
      entry.graphemes = null;
    }
  }
}