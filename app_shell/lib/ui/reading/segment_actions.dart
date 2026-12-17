/// 段级动作入口：更多抽屉、原始证据与 GAP 详情；只把用户意图转交控制器。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import 'segment_edit_dialog.dart';
import 'segment_labels.dart';
import 'segment_menu.dart';

String segmentCopyLabel(contract.SegmentView segment) =>
    segment.isGap ? 'GAP 缺口（…）' : semanticLayerLabel(segment.visibleLayer);

/// “更多”抽屉里各动作的真实可见性；L0 不展示展开与原始证据。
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

Future<void> showAppSegmentActions(
  BuildContext context, {
  required contract.SegmentView segment,
  required contract.EchoAppController controller,
  bool showCommonActions = true,
}) async {
  final bool recordingActive =
      controller.recording.state == SessionState.recording;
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
  } else if (result.text case final String text) {
    await controller.editL1(segment.segment.id, text);
  }
}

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

Future<void> _simpleDialog(
  BuildContext context,
  String title,
  Widget content,
) {
  return showEchoDialog<void>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: Text(title),
      content: content,
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

Future<void> showEvidenceDialog(
  BuildContext context, {
  required contract.SegmentView segment,
}) {
  return _simpleDialog(
    context,
    '原始 L0（不可变）',
    SingleChildScrollView(child: SelectableText(segment.l0Text)),
  );
}

Future<void> showGapDetailsDialog(
  BuildContext context, {
  required contract.SegmentView segment,
}) {
  final TranscriptSegment raw = segment.segment;
  final GapReason? reason = raw.gapReason;
  return _simpleDialog(
    context,
    '缺口详情',
    Column(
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
  );
}
