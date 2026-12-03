/// 阅读层、缺口原因与段菜单头部的小字标签。
library;

import 'package:flutter/widgets.dart' show StringCharacters;

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';

/// 语义层简称（用于段标签与复制提示）。
String semanticLayerLabel(SemanticLayer layer) => switch (layer) {
      SemanticLayer.l0 => 'L0 原始识别',
      SemanticLayer.l1 => 'L1 校订',
      SemanticLayer.l2 => 'L2 要点',
      SemanticLayer.l3 => 'L3 摘要',
    };

/// 段菜单头部用的等级缩写，例如 `L0`、`L1`。
String shortLayerLabel(SemanticLayer layer) => 'L${layer.level}';

/// 缺口原因的中文说明；首版只有 ASR 排队过载。
String gapReasonLabel(GapReason reason) => switch (reason) {
      GapReason.asrOverload => '识别排队过载',
    };

/// 段的音频区间标签。
String segmentRangeLabel(TranscriptSegment segment) =>
    '${formatDuration(segment.capturedStartMs)}–${formatDuration(segment.capturedEndMs)}';

/// 段菜单头部的绝对采音区间，形如 `3:54 - 4:01`。
String segmentHeaderRangeLabel(TranscriptSegment segment) =>
    '${formatDuration(segment.capturedStartMs)} - '
    '${formatDuration(segment.capturedEndMs)}';

/// 用户可见字数：按字素簇计数，并去掉首尾空白后再数。
///
/// 与攒批阈值使用的 UTF-16 长度不同，这里只关心用户实际看到的字素数量。
int segmentVisibleCharCount(String text) => text.trim().characters.length;

/// 段菜单头部显示的处理状态；没有可说的状态时返回 null。
///
/// 状态跟随“下一层”的真实处理进度：
/// - L1 正在跑：`正在 L1`；L1 失败：`L1错误`；
/// - 后续折叠层正在跑：`处理中`；折叠层失败：`L2错误` / `L3错误`；
/// - 已可折叠但尚未提交：`等待折叠队列`。
/// 手动重识别进行/失败优先于自动分层状态。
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
  if (next >= SemanticLayer.l2.level) {
    return '等待折叠队列';
  }
  return null;
}

/// 段菜单顶部的一行小字：等级、状态、字数与绝对采音区间。
///
/// 形如 `L0  L1错误  23字  3:54 - 4:01`；没有状态时省略该段。
String segmentMenuHeaderLabel(contract.SegmentView segment) {
  final String level =
      segment.isGap ? 'GAP' : shortLayerLabel(segment.visibleLayer);
  final String? status = segmentStatusLabel(segment);
  final int count = segmentVisibleCharCount(segment.visibleText);
  return <String>[
    level,
    if (status case final String value) value,
    '$count字',
    segmentHeaderRangeLabel(segment.segment),
  ].join('  ');
}

/// 下一层待处理等级：第一个还没有有效文字的生成层；全部就绪时为 null。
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