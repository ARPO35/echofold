/// 连续排版的分流规则。
///
/// 同一流内相邻段的 [contract.SegmentView.visibleText] 直接拼接，不补空格也不加
/// 换行；说话人身份、可见层级、折叠状态、未恢复 GAP 与原文显式断行都会开始新的
/// 流。Partial 不进入流，作为可替换尾部单独渲染。
library;

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';

/// 一段连续正文流。
final class TranscriptFlow {
  TranscriptFlow({
    required this.id,
    required this.segments,
    required this.text,
    required this.starts,
    required this.visibleLayer,
    required this.isGapMarker,
  });

  /// 首段 ID；同时用于组件键与调试标签。
  final String id;
  final List<contract.SegmentView> segments;

  /// 段文字直接拼接，不含任何分隔符。
  final String text;

  /// 段 ID → 在 [text] 中的 UTF-16 起点。
  final Map<String, int> starts;
  final SemanticLayer visibleLayer;
  final bool isGapMarker;

  contract.SegmentView get first => segments.first;

  /// 命中文字偏移所属的段；偏移落在段内则返回该段，越界取最近的段。
  String segmentIdAt(int offset) {
    String id = segments.first.segment.id;
    for (final contract.SegmentView segment in segments) {
      if (starts[segment.segment.id]! > offset) {
        break;
      }
      id = segment.segment.id;
    }
    return id;
  }
}

/// 未恢复识别的 GAP 段：单独居中一行，不并入正文。
bool isGapMarker(contract.SegmentView segment) =>
    segment.isGap && segment.visibleText == TranscriptSegment.gapDisplayText;

/// 说话人身份签名；身份或人工标签变化都会断流。
String speakerSignatureOf(contract.SegmentView segment) {
  final List<String> ids = segment.speakerIds.toList()..sort();
  final List<String> labels = segment.speakerLabels.toList()..sort();
  return '${ids.join(',')}|${labels.join(',')}';
}

/// 单个流的排版上限（UTF-16 单元）。
///
/// 只用于把无界长段落拆成可虚拟化的块；达到上限时从下一段开始新流，不会插入
/// 任何可见分隔或改动原文。
const int transcriptFlowMaxUnits = 2000;

/// 把段分组成连续排版流；空的正文段不占排版位置。
List<TranscriptFlow> groupTranscriptFlows(List<contract.SegmentView> segments) {
  final List<TranscriptFlow> flows = <TranscriptFlow>[];
  final List<contract.SegmentView> current = <contract.SegmentView>[];
  final StringBuffer buffer = StringBuffer();
  final Map<String, int> starts = <String, int>{};
  String previousSignature = '';

  void flush() {
    if (current.isEmpty) {
      return;
    }
    flows.add(TranscriptFlow(
      id: current.first.segment.id,
      segments: List<contract.SegmentView>.unmodifiable(current),
      text: buffer.toString(),
      starts: Map<String, int>.unmodifiable(Map<String, int>.of(starts)),
      visibleLayer: current.first.visibleLayer,
      isGapMarker: isGapMarker(current.first),
    ));
    current.clear();
    buffer.clear();
    starts.clear();
  }

  for (final contract.SegmentView segment in segments) {
    if (segment.visibleText.isEmpty) {
      continue;
    }
    // 每段只算一次签名，避免相邻比较重复排序。
    final String signature = speakerSignatureOf(segment);
    if (current.isNotEmpty &&
        (_startsNewFlow(
              current.last,
              segment,
              previousSignature: previousSignature,
              nextSignature: signature,
            ) ||
            buffer.length + segment.visibleText.length > transcriptFlowMaxUnits)) {
      flush();
    }
    previousSignature = signature;
    starts[segment.segment.id] = buffer.length;
    buffer.write(segment.visibleText);
    current.add(segment);
    if (isGapMarker(segment)) {
      flush();
    }
  }
  flush();
  return List<TranscriptFlow>.unmodifiable(flows);
}

bool _startsNewFlow(
  contract.SegmentView previous,
  contract.SegmentView next, {
  required String previousSignature,
  required String nextSignature,
}) {
  if (isGapMarker(previous) || isGapMarker(next)) {
    return true;
  }
  if (previous.visibleLayer != next.visibleLayer) {
    return true;
  }
  if (previous.isFolded || next.isFolded) {
    return true;
  }
  if (previous.manualExpanded || next.manualExpanded) {
    return true;
  }
  if (previousSignature != nextSignature) {
    return true;
  }
  return previous.visibleText.contains('\n');
}