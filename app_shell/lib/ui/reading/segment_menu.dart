/// 段菜单；常用动作在胶囊，“更多”复用本抽屉且只列其余功能。
library;

import 'package:flutter/material.dart';

import '../motion/echo_motion.dart';

enum SegmentMenuAction {
  edit,
  play,
  copy,
  expand,
  collapse,
  retryProcessing,
  rerecognize,
  evidence,
}

AnimationStyle? segmentMenuSheetAnimationStyle(EchoMotion motion) =>
    motion.reduceMotion ? AnimationStyle.noAnimation : null;

final class _MenuEntry {
  const _MenuEntry(this.name, this.icon, this.title, this.subtitle, this.action);

  final String name;
  final IconData icon;
  final String title;
  final String? subtitle;
  final SegmentMenuAction action;
}

Future<SegmentMenuAction?> showSegmentMenu(
  BuildContext context, {
  required bool isGap,
  required String copyLabel,
  required bool recordingActive,
  required String headerLabel,
  bool showCommonActions = true,
  bool canExpand = false,
  bool canCollapse = false,
  bool canRetryProcessing = false,
  bool showEvidence = true,
}) {
  final EchoMotion motion = EchoMotion.of(context);
  final List<_MenuEntry> entries = <_MenuEntry>[
    if (showCommonActions && !isGap)
      const _MenuEntry(
        'edit',
        Icons.edit_outlined,
        '编辑文字',
        '保存为 L1 校订，不修改 L0 证据',
        SegmentMenuAction.edit,
      ),
    if (showCommonActions)
      _MenuEntry(
        'play',
        Icons.play_arrow_outlined,
        '播放录音',
        recordingActive ? '录音中只提示手动暂停，不会自动暂停' : '按该段实际音频区间回听',
        SegmentMenuAction.play,
      ),
    if (showCommonActions)
      _MenuEntry(
        'copy',
        Icons.copy_outlined,
        '复制当前文字',
        copyLabel,
        SegmentMenuAction.copy,
      ),
    if (!isGap && canExpand)
      const _MenuEntry(
        'expand',
        Icons.unfold_more,
        '展开',
        null,
        SegmentMenuAction.expand,
      ),
    if (!isGap && canCollapse)
      const _MenuEntry(
        'collapse',
        Icons.unfold_less,
        '收起',
        null,
        SegmentMenuAction.collapse,
      ),
    if (canRetryProcessing)
      const _MenuEntry(
        'retry-processing',
        Icons.refresh,
        '重试处理',
        null,
        SegmentMenuAction.retryProcessing,
      ),
    const _MenuEntry(
      'rerecognize',
      Icons.autorenew,
      '重新识别',
      '使用本会话固定的本地模型，可离线运行',
      SegmentMenuAction.rerecognize,
    ),
    if (showEvidence)
      const _MenuEntry(
        'evidence',
        Icons.article_outlined,
        '查看原始证据',
        '不可变 L0 识别文字',
        SegmentMenuAction.evidence,
      ),
  ];
  return showModalBottomSheet<SegmentMenuAction>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    sheetAnimationStyle: segmentMenuSheetAnimationStyle(motion),
    builder: (BuildContext context) {
      final ThemeData theme = Theme.of(context);
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    headerLabel,
                    key: const ValueKey<String>('segment-menu-header'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              for (final _MenuEntry entry in entries)
                ListTile(
                  key: ValueKey<String>('segment-menu-${entry.name}'),
                  leading: Icon(entry.icon),
                  title: Text(entry.title),
                  subtitle: entry.subtitle == null
                      ? null
                      : Text(entry.subtitle!),
                  onTap: () => Navigator.of(context).pop(entry.action),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    },
  );
}
