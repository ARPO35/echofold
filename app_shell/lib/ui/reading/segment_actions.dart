/// 段级动作入口：更多抽屉、说话人改名/归属、GAP 详情。
///
/// 连续排版与单段卡片共用同一入口；只把用户意图转交控制器，不在界面里改数据。
/// 胶囊“更多”复用本文件但只列其他功能；长按已改由阅读区进入多选。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import 'segment_edit_dialog.dart';
import 'segment_labels.dart';
import 'segment_menu.dart';

/// 本地阅读器（[contract.LocalTranscriptActions]）的段动作。
enum LocalSegmentAction { rerecognize, viewEvidence }

/// 复制提示用的层名称。
String segmentCopyLabel(contract.SegmentView segment) =>
    segment.isGap ? 'GAP 缺口（…）' : semanticLayerLabel(segment.visibleLayer);

/// “更多”抽屉里各动作的真实可见性。
///
/// L0 是证据本身：没有更深的展开目标，“原始证据”也与可见文字相同，因此不列。
/// 其余等级按当前真实可操作项给出：折叠过才可展开、手动展开后才可收起、失败才
/// 可重试；重识别始终可用。
final class SegmentMenuVisibility {
  const SegmentMenuVisibility({
    required this.canExpand,
    required this.canCollapse,
    required this.canRetryProcessing,
    required this.showEvidence,
  });

  final bool canExpand;
  final bool canCollapse;
  final bool canRetryProcessing;
  final bool showEvidence;
}

SegmentMenuVisibility segmentMenuVisibility(contract.SegmentView segment) {
  final bool aboveBase =
      !segment.isGap && segment.visibleLayer != SemanticLayer.l0;
  return SegmentMenuVisibility(
    canExpand: aboveBase && segment.isFolded,
    canCollapse: aboveBase && segment.isLocked,
    canRetryProcessing: segment.processingFailed,
    showEvidence: aboveBase,
  );
}

/// 应用级段菜单：编辑、回听、复制与重新识别。
///
/// [showCommonActions] 为 false 时只列“其他功能”，供胶囊“更多”打开原抽屉。
Future<void> showAppSegmentActions(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.EchoAppController controller,
  bool showCommonActions = true,
}) async {
  final bool recordingActive =
      controller.recording.state == SessionState.recording;
  // L0 就是证据本身：展开类入口与“原始证据”没有意义，只保留真实的重识别、
  // 改名与失败重试等动作。
  final SegmentMenuVisibility visibility = segmentMenuVisibility(segment);
  final SegmentMenuAction? action = await showSegmentMenu(
    context,
    isGap: segment.isGap,
    copyLabel: segmentCopyLabel(segment),
    recordingActive: recordingActive,
    headerLabel: segmentMenuHeaderLabel(segment),
    showCommonActions: showCommonActions,
    canExpand: visibility.canExpand,
    canCollapse: visibility.canCollapse,
    canRetryProcessing: visibility.canRetryProcessing,
    showEvidence: visibility.showEvidence,
  );
  if (action == null || !context.mounted) {
    return;
  }
  switch (action) {
    case SegmentMenuAction.edit:
      await editSegmentText(context, segment: segment, controller: controller);
    case SegmentMenuAction.play:
      if (recordingActive) {
        await controller.requestPlaybackWhileRecording(segment.segment.id);
      } else {
        await controller.playSegment(segment.segment.id);
      }
    case SegmentMenuAction.copy:
      await copySegmentText(context, segment: segment, controller: controller);
    case SegmentMenuAction.expand:
      await controller.expandSegment(segment.segment.id);
    case SegmentMenuAction.collapse:
      await controller.collapseSegment(segment.segment.id);
    case SegmentMenuAction.retryProcessing:
      await controller.retryProcessing(segment.segment.id);
    case SegmentMenuAction.rerecognize:
      await controller.rerecognizeSegment(segment.segment.id);
    case SegmentMenuAction.evidence:
      await showEvidenceDialog(context, segment: segment);
  }
}

/// 胶囊“更多”：只打开抽屉里的其余功能，避免与常用操作重复。
Future<void> showMoreSegmentActions(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.EchoAppController controller,
}) {
  return showAppSegmentActions(
    context,
    segment: segment,
    controller: controller,
    showCommonActions: false,
  );
}

/// 编辑 L1 校订；保存/删除都交给控制器。
Future<void> editSegmentText(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.EchoAppController controller,
}) async {
  final SegmentEditResult? result = await showSegmentEditDialog(
    context,
    segment: segment,
  );
  if (result == null || !context.mounted) {
    return;
  }
  if (result.deleteUserVersion) {
    await controller.deleteUserL1(segment.segment.id);
    return;
  }
  final String? text = result.text;
  if (text != null) {
    await controller.editL1(segment.segment.id, text);
  }
}

/// 复制当前可见文字并记入控制器。
Future<void> copySegmentText(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.EchoAppController controller,
}) async {
  final String text = segment.isGap
      ? TranscriptSegment.gapDisplayText
      : segment.visibleText;
  await Clipboard.setData(ClipboardData(text: text));
  await controller.copySegment(segment.segment.id);
  if (!context.mounted) {
    return;
  }
  ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text('已复制${segmentCopyLabel(segment)}')));
}

/// 本地阅读器段菜单：重新识别与原始证据。
Future<void> showLocalSegmentActions(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.LocalTranscriptActions controller,
}) async {
  final bool showEvidence = segmentMenuVisibility(segment).showEvidence;
  final EchoMotion motion = EchoMotion.of(context);
  final LocalSegmentAction? action =
      await showModalBottomSheet<LocalSegmentAction>(
        context: context,
        useSafeArea: true,
        showDragHandle: true,
        sheetAnimationStyle: segmentMenuSheetAnimationStyle(motion),
        builder: (BuildContext context) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SegmentMenuHeader(label: segmentMenuHeaderLabel(segment)),
              ListTile(
                key: const ValueKey<String>('segment-menu-local-rerecognize'),
                leading: const Icon(Icons.autorenew),
                title: const Text('重新识别'),
                subtitle: const Text('使用本会话固定的本地模型，可离线运行'),
                enabled: !segment.rerecognizing,
                onTap: () =>
                    Navigator.of(context).pop(LocalSegmentAction.rerecognize),
              ),
              if (showEvidence)
                ListTile(
                  key: const ValueKey<String>('segment-menu-local-evidence'),
                  leading: const Icon(Icons.article_outlined),
                  title: const Text('查看原始证据'),
                  onTap: () =>
                      Navigator.of(context).pop(LocalSegmentAction.viewEvidence),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
  if (action == null || !context.mounted) {
    return;
  }
  switch (action) {
    case LocalSegmentAction.rerecognize:
      await controller.rerecognizeSegment(segment.segment.id);
    case LocalSegmentAction.viewEvidence:
      await showEvidenceDialog(context, segment: segment);
  }
}

/// 不可变 L0 证据。
Future<void> showEvidenceDialog(
  BuildContext context, {
  required contract.SegmentView segment,
}) {
  return showEchoDialog<void>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: const Text('原始 L0（不可变）'),
      content: SingleChildScrollView(child: SelectableText(segment.l0Text)),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

/// 说话人改名。
Future<void> showRenameSpeakerDialog(
  BuildContext context, {
  required contract.LocalTranscriptActions controller,
  required String speakerId,
}) async {
  final TextEditingController editor = TextEditingController(
    text: controller.speakers[speakerId],
  );
  final String? name = await showEchoDialog<String>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: const Text('说话人改名'),
      content: TextField(
        controller: editor,
        autofocus: true,
        decoration: const InputDecoration(labelText: '显示名称'),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (editor.text.trim().isNotEmpty) {
              Navigator.of(context).pop(editor.text.trim());
            }
          },
          child: const Text('保存'),
        ),
      ],
    ),
  );
  // 对话框退出动画仍可能访问 controller，延至下一帧释放。
  WidgetsBinding.instance.addPostFrameCallback(
    (Duration _) => editor.dispose(),
  );
  if (name != null) {
    await controller.renameSpeaker(speakerId, name);
  }
}

/// 人工纠正整段归属；只作用于段音频范围，不拆分逐词归属。
Future<void> showAssignSpeakerDialog(
  BuildContext context, {
  required contract.LocalTranscriptActions controller,
  required contract.SegmentView segment,
}) async {
  final String? selected = await showEchoDialog<String>(
    context: context,
    builder: (BuildContext context) => SimpleDialog(
      title: const Text('纠正本段归属'),
      children: <Widget>[
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text('作用于整段音频范围，不拆分逐词归属；人工纠正优先。'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.of(context).pop(''),
          child: const Text('待确认'),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.of(context).pop('__OVERLAP__'),
          child: const Text('重叠'),
        ),
        for (final MapEntry<String, String> entry
            in controller.speakers.entries)
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(entry.key),
            child: Text(entry.value),
          ),
      ],
    ),
  );
  if (selected == null || !context.mounted) {
    return;
  }
  await controller.assignSpeaker(
    segment.segment.id,
    selected.isEmpty ? null : selected,
  );
}

/// GAP 缺口详情。
Future<void> showGapDetailsDialog(
  BuildContext context, {
  required contract.SegmentView segment,
}) {
  final TranscriptSegment raw = segment.segment;
  final GapReason? reason = raw.gapReason;
  return showEchoDialog<void>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: const Text('缺口详情'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('区间：${segmentRangeLabel(raw)}'),
          const SizedBox(height: 4),
          Text('原因：${reason == null ? '未知' : gapReasonLabel(reason)}'),
          const SizedBox(height: 8),
          const Text('缺口对应的音频证据仍保留，可回听或逐段重新识别。'),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}
