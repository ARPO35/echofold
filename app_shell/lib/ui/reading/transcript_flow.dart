/// 连续排版的分流规则。
///
/// 同一流内相邻正文段以单个空格分隔拼接，不加换行；可见层级、折叠状态、
/// 未恢复 GAP 与原文显式断行都会开始新的流。
/// Partial 不进入流，作为可替换尾部单独渲染。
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
    required this.failures,
  });

  /// 首段 ID；同时用于组件键与调试标签。
  final String id;
  final List<contract.SegmentView> segments;

  /// 段文字以单个空格分隔拼接。
  final String text;

  /// 段 ID → 在 [text] 中的 UTF-16 起点（分隔空格之后、正文首字符处）。
  final Map<String, int> starts;

  /// 段 ID → 失败标记码：0 处理失败、1 重新识别失败、2 重新识别中。
  final Map<String, int> failures;
  final SemanticLayer visibleLayer;
  final bool isGapMarker;

  bool get hasAnyFailure => failures.isNotEmpty;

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

  /// 旧流文字中仍属于 [retainedIds] 的首段连续前缀。
  ///
  /// 分流规则变化（折叠边界、层级切换、合并/拆分）时，原流的部分段可能移出
  /// 本流；过渡快照只能覆盖仍留在本流的连续前缀，否则会把已经独立成新流的
  /// 正文重复画一遍。没有共享前缀时返回 null。
  String? textForRetainedPrefix(Set<String> retainedIds) {
    int end = 0;
    for (final contract.SegmentView segment in segments) {
      if (!retainedIds.contains(segment.segment.id)) {
        break;
      }
      end = starts[segment.segment.id]! + segment.visibleText.length;
    }
    return end <= 0 ? null : text.substring(0, end);
  }
}

/// 未恢复识别的 GAP 段：单独居中一行，不并入正文。
bool isGapMarker(contract.SegmentView segment) =>
    segment.isGap && segment.visibleText == TranscriptSegment.gapDisplayText;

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
  final Map<String, int> failures = <String, int>{};

  void flush() {
    if (current.isEmpty) {
      return;
    }
    flows.add(TranscriptFlow(
      id: current.first.segment.id,
      segments: List<contract.SegmentView>.unmodifiable(current),
      text: buffer.toString(),
      starts: Map<String, int>.unmodifiable(Map<String, int>.of(starts)),
      failures: Map<String, int>.unmodifiable(Map<String, int>.of(failures)),
      visibleLayer: current.first.visibleLayer,
      isGapMarker: isGapMarker(current.first),
    ));
    current.clear();
    buffer.clear();
    starts.clear();
    failures.clear();
  }

  for (final contract.SegmentView segment in segments) {
    if (segment.visibleText.isEmpty) {
      continue;
    }
    // 分隔空格计入长度上限，保证拆分后正文长度仍不超过上限。
    if (current.isNotEmpty &&
        (_startsNewFlow(current.last, segment) ||
            buffer.length + 1 + segment.visibleText.length >
                transcriptFlowMaxUnits)) {
      flush();
    }
    if (current.isNotEmpty) {
      buffer.write(' ');
    }
    starts[segment.segment.id] = buffer.length;
    buffer.write(segment.visibleText);
    current.add(segment);
    final int? failure = _failureCode(segment);
    if (failure != null) {
      failures[segment.segment.id] = failure;
    }
    if (isGapMarker(segment)) {
      flush();
    }
  }
  flush();
  return List<TranscriptFlow>.unmodifiable(flows);
}

/// 段内失败标记码：0 处理失败、1 重新识别失败、2 重新识别中；同段取最大者。
int? _failureCode(contract.SegmentView segment) {
  if (segment.rerecognizing) {
    return 2;
  }
  if (segment.rerecognitionFailure != null) {
    return 1;
  }
  if (segment.processingFailed) {
    return 0;
  }
  return null;
}

bool _startsNewFlow(
  contract.SegmentView previous,
  contract.SegmentView next,
) {
  if (previous.isGap || next.isGap) {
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
  return previous.visibleText.contains('\n');
}