/// 全窗口调试日志浮层：从底部向上打印、最底最新，点击与语义全部放行。
///
/// 浮层本身铺满窗口并套 [IgnorePointer] 与 [ExcludeSemantics]，但只让每条日志的
/// 文字拥有半透明主题底色，不把整窗涂黑；其他区域完全透明，既保证可读也不阻挡
/// 任何下层页面按钮。日志默认关闭且有限内存，不存在时立即释放子树。
library;

import 'package:flutter/material.dart';

import 'debug_log.dart';

/// 把 [child]（通常是 Navigator）铺满窗口，并在其上方自底部向上叠加日志。
class DebugLogOverlay extends StatelessWidget {
  const DebugLogOverlay({super.key, required this.child, this.log});

  final Widget child;

  /// 默认使用全局 [DebugLog.instance]；测试可注入独立实例。
  final DebugLog? log;

  DebugLog get _log => log ?? DebugLog.instance;

  @override
  Widget build(BuildContext context) => Stack(
        fit: StackFit.expand,
        children: <Widget>[
          child,
          Positioned.fill(
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: SafeArea(child: _DebugLogPanel(log: _log)),
              ),
            ),
          ),
        ],
      );
}

class _DebugLogPanel extends StatelessWidget {
  const _DebugLogPanel({required this.log});

  final DebugLog log;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: log,
      builder: (BuildContext context, Widget? _) {
        if (!log.enabled) return const SizedBox.shrink();
        final List<DebugLogEntry> entries = log.recentEntries(limit: log.length);
        if (entries.isEmpty) return const SizedBox.shrink();
        final ColorScheme colors = Theme.of(context).colorScheme;
        final TextTheme text = Theme.of(context).textTheme;
        final TextStyle style = (text.bodySmall ?? const TextStyle()).copyWith(
          color: colors.onSurface,
          fontFamily: 'monospace',
          decoration: TextDecoration.none,
        );
        // reverse + 最新在前：首条贴底，后续旧日志向上铺满可视高度；不裁剪、
        // 不给整窗加底色，每条文字自己带半透明 surface 背景以便阅读。
        return ListView.builder(
          key: const Key('debug-log-overlay'),
          reverse: true,
          padding: EdgeInsets.zero,
          itemCount: entries.length,
          itemBuilder: (BuildContext context, int index) {
            final DebugLogEntry entry = entries[entries.length - 1 - index];
            return Container(
              width: double.infinity,
              color: colors.surface.withValues(alpha: 0.78),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
              child: Text(
                entry.displayText,
                key: Key('debug-log-entry-${entry.sequence}'),
                style: style,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            );
          },
        );
      },
    );
  }
}
