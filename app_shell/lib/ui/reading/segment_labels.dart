/// 阅读层、缺口原因与段菜单头部的小字标签。
library;

import 'package:flutter/widgets.dart' show StringCharacters;

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';

String semanticLayerLabel(SemanticLayer layer) => switch (layer) {
      SemanticLayer.l0 => 'L0 原始识别',
      SemanticLayer.l1 => 'L1 校订',
      SemanticLayer.l2 => 'L2 要点',
      SemanticLayer.l3 => 'L3 摘要',
    };

String shortLayerLabel(SemanticLayer layer) => 'L${layer.level}';

String gapReasonLabel(GapReason reason) => switch (reason) {
      GapReason.asrOverload => '识别排队过载',
    };

String segmentRangeLabel(TranscriptSegment segment) =>
    '${formatDuration(segment.capturedStartMs)}–${formatDuration(segment.capturedEndMs)}';

String segmentHeaderRangeLabel(TranscriptSegment segment) =>
    '${formatDuration(segment.capturedStartMs)} - ${formatDuration(segment.capturedEndMs)}';

/// 用户可见字数：按字素簇计数并去掉首尾空白，与攒批用的 UTF-16 长度不同。
int segmentVisibleCharCount(String text) => text.trim().characters.length;

/// 段菜单头部状态；手动重识别优先于自动分层状态。
String? segmentStatusLabel(contract.SegmentView segment) {
  if (segment.rerecognizing) {
    return '正在重新识别';
  }
  if (segment.rerecognitionFailure != null) {
    return '重新识别失败';
  }
  if (segment.isGap) {
    return null;
  }
  final int? next = _nextStageLevel(segment);
  if (next == null) {
    return null;
  }
  if (segment.processingFailed) {
    return 'L$next错误';
  }
  if (segment.pendingProcessing) {
    return next == SemanticLayer.l1.level ? '正在 L1' : '处理中';
  }
  return next >= SemanticLayer.l2.level ? '等待折叠队列' : null;
}

String segmentMenuHeaderLabel(contract.SegmentView segment) {
  final String level =
      segment.isGap ? 'GAP' : shortLayerLabel(segment.visibleLayer);
  final String? status = segmentStatusLabel(segment);
  return <String>[
    level,
    ?status,
    '${segmentVisibleCharCount(segment.visibleText)}字',
    segmentHeaderRangeLabel(segment.segment),
  ].join('  ');
}

int? _nextStageLevel(contract.SegmentView segment) {
  if (segment.l1Text == null) {
    return SemanticLayer.l1.level;
  }
  if (segment.l2Text == null) {
    return SemanticLayer.l2.level;
  }
  if (segment.l3Text == null) {
    return SemanticLayer.l3.level;
  }
  return null;
}
