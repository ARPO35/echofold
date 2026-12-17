/// 连续排版的分流规则：流内段以单个空格拼接，层级/折叠/GAP/显式断行开新流。
library;

import '../../app/app_contract.dart' as contract;
import '../../domain/models.dart';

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

  /// 首段 ID，同时用于组件键与调试标签。
  final String id;
  final List<contract.SegmentView> segments;
  final String text;

  /// 段 ID → 在 [text] 中的 UTF-16 起点。
  final Map<String, int> starts;

  /// 段 ID → 失败标记码：0 处理失败、1 重新识别失败、2 重新识别中。
  final Map<String, int> failures;
  final SemanticLayer visibleLayer;
  final bool isGapMarker;

  bool get hasAnyFailure => failures.isNotEmpty;

  contract.SegmentView get first => segments.first;

  /// 命中文字偏移所属的段；越界取最近的段。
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

  /// 旧流文字中仍属于 [retainedIds] 的首段连续前缀；无共享前缀返回 null。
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

bool isGapMarker(contract.SegmentView segment) =>
    segment.isGap && segment.visibleText == TranscriptSegment.gapDisplayText;

/// 单个流的排版上限（UTF-16 单元）；超限从下一段开新流。
const int transcriptFlowMaxUnits = 2000;

List<TranscriptFlow> groupTranscriptFlows(
  List<contract.SegmentView> segments,
) {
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
      starts: Map<String, int>.unmodifiable(starts),
      failures: Map<String, int>.unmodifiable(failures),
      visibleLayer: current.first.visibleLayer,
      isGapMarker: isGapMarker(current.first),
    ));
    current.clear();
    buffer.clear();
    starts.clear();
    failures.clear();
  }

  for (final contract.SegmentView segment in segments) {
    final String text = segment.visibleText;
    if (text.isEmpty) {
      continue;
    }
    // 分隔空格计入长度上限，保证拆分后正文仍不超过上限。
    if (current.isNotEmpty &&
        (_startsNewFlow(current.last, segment) ||
            buffer.length + 1 + text.length > transcriptFlowMaxUnits)) {
      flush();
    }
    if (current.isNotEmpty) {
      buffer.write(' ');
    }
    starts[segment.segment.id] = buffer.length;
    buffer.write(text);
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

/// 同段取最大优先级：2 重新识别中、1 重新识别失败、0 处理失败。
int? _failureCode(contract.SegmentView segment) {
  if (segment.rerecognizing) {
    return 2;
  }
  if (segment.rerecognitionFailure != null) {
    return 1;
  }
  return segment.processingFailed ? 0 : null;
}

bool _startsNewFlow(
  contract.SegmentView previous,
  contract.SegmentView next,
) =>
    previous.isGap ||
    next.isGap ||
    previous.visibleLayer != next.visibleLayer ||
    previous.isFolded ||
    next.isFolded ||
    previous.manualExpanded ||
    next.manualExpanded ||
    previous.visibleText.contains('\n');
