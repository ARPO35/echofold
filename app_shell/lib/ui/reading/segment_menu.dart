/// 段菜单。
///
/// 常用胶囊只放复制/编辑/播放；“更多”才用本下方抽屉，且只列其余功能。GAP 段
/// 没有“编辑”。顶部一行小字显示等级、处理状态、字数和绝对采音区间；原始证据
/// 与展开类入口只在段已位于 L0 之上时出现，避免没有意义的操作。内容可滚动，
/// 短屏或大字号下不会溢出。复用 Material 底部抽屉的既有过渡，系统减少动态效果
/// 时直接显示。
library;

import 'package:flutter/material.dart';

import '../motion/echo_motion.dart';

/// 段菜单可执行的动作。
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

/// 底部抽屉沿用 Material 既有过渡；系统减少动态效果时直接显示。
AnimationStyle? segmentMenuSheetAnimationStyle(EchoMotion motion) =>
    motion.reduceMotion ? AnimationStyle.noAnimation : null;

/// 打开段菜单；取消时返回空。
///
/// [headerLabel] 是顶部小字（等级/状态/字数/时间）。
/// [showCommonActions] 为 false 时只列“其他功能”，供胶囊“更多”复用。
/// [showEvidence] 为 false 时不列“原始证据”（段本身即 L0 时无意义）。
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
  return showModalBottomSheet<SegmentMenuAction>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    sheetAnimationStyle: segmentMenuSheetAnimationStyle(motion),
    builder: (BuildContext context) {
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SegmentMenuHeader(label: headerLabel),
              if (showCommonActions && !isGap)
                ListTile(
                  key: const ValueKey<String>('segment-menu-edit'),
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('编辑文字'),
                  subtitle: const Text('保存为 L1 校订，不修改 L0 证据'),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.edit),
                ),
              if (showCommonActions)
                ListTile(
                  key: const ValueKey<String>('segment-menu-play'),
                  leading: const Icon(Icons.play_arrow_outlined),
                  title: const Text('播放录音'),
                  subtitle: Text(
                    recordingActive ? '录音中只提示手动暂停，不会自动暂停' : '按该段实际音频区间回听',
                  ),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.play),
                ),
              if (showCommonActions)
                ListTile(
                  key: const ValueKey<String>('segment-menu-copy'),
                  leading: const Icon(Icons.copy_outlined),
                  title: const Text('复制当前文字'),
                  subtitle: Text(copyLabel),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.copy),
                ),
              if (!isGap && canExpand)
                ListTile(
                  key: const ValueKey<String>('segment-menu-expand'),
                  leading: const Icon(Icons.unfold_more),
                  title: const Text('展开'),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.expand),
                ),
              if (!isGap && canCollapse)
                ListTile(
                  key: const ValueKey<String>('segment-menu-collapse'),
                  leading: const Icon(Icons.unfold_less),
                  title: const Text('收起'),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.collapse),
                ),
              if (canRetryProcessing)
                ListTile(
                  key: const ValueKey<String>('segment-menu-retry-processing'),
                  leading: const Icon(Icons.refresh),
                  title: const Text('重试处理'),
                  onTap: () =>
                      Navigator.of(context)
                          .pop(SegmentMenuAction.retryProcessing),
                ),
              ListTile(
                key: const ValueKey<String>('segment-menu-rerecognize'),
                leading: const Icon(Icons.autorenew),
                title: const Text('重新识别'),
                subtitle: const Text('使用本会话固定的本地模型，可离线运行'),
                onTap: () =>
                    Navigator.of(context).pop(SegmentMenuAction.rerecognize),
              ),
              if (showEvidence)
                ListTile(
                  key: const ValueKey<String>('segment-menu-evidence'),
                  leading: const Icon(Icons.article_outlined),
                  title: const Text('查看原始证据'),
                  subtitle: const Text('不可变 L0 识别文字'),
                  onTap: () =>
                      Navigator.of(context).pop(SegmentMenuAction.evidence),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    },
  );
}

/// 段菜单顶部的一行小字：等级 / 状态 / 字数 / 时间。
class SegmentMenuHeader extends StatelessWidget {
  const SegmentMenuHeader({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          label,
          key: const ValueKey<String>('segment-menu-header'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
