/// 段菜单。
///
/// 常用胶囊只放复制/编辑/播放；“更多”才用本下方抽屉，且只列其余功能（展开、
/// 收起、重新识别、原始证据）。GAP 段没有“编辑”。内容可滚动，短屏或大字号下
/// 不会溢出。
library;

import 'package:flutter/material.dart';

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

/// 打开段菜单；取消时返回空。
///
/// [showCommonActions] 为 false 时只列“其他功能”，供胶囊“更多”复用。
Future<SegmentMenuAction?> showSegmentMenu(
  BuildContext context, {
  required bool isGap,
  required String copyLabel,
  required bool recordingActive,
  bool showCommonActions = true,
  bool canExpand = false,
  bool canCollapse = false,
  bool canRetryProcessing = false,
}) {
  return showModalBottomSheet<SegmentMenuAction>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext context) {
      return SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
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
