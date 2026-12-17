/// 分层语义处理的持久化合同。
library;

import 'models.dart';

/// 一次处理任务所属的层；标题不扩充阅读层。
enum ProcessingStage {
  l1(1), l2(2), l3(3), title(4);

  const ProcessingStage(this.persistedLayer);

  /// 与 `jobs.layer`、`artifacts.layer` 一致。
  final int persistedLayer;

  /// 阅读层；标题返回 `null`。
  SemanticLayer? get readingLayer => switch (this) {
        ProcessingStage.l1 => SemanticLayer.l1,
        ProcessingStage.l2 => SemanticLayer.l2,
        ProcessingStage.l3 => SemanticLayer.l3,
        ProcessingStage.title => null,
      };

  static ProcessingStage? fromPersistedLayer(int layer) {
    for (final ProcessingStage stage in values) {
      if (stage.persistedLayer == layer) return stage;
    }
    return null;
  }
}

/// 一个已提交、可进入某层请求的语义输入。
final class SemanticInput {
  SemanticInput({
    required this.segmentId,
    required this.source,
    required this.text,
    required this.readyAtUtcMs,
    required this.capturedEndMs,
  }) {
    if (segmentId.isEmpty) {
      throw ArgumentError.value(segmentId, 'segmentId', '不能为空');
    }
    if (text.trim().isEmpty) throw ArgumentError('SemanticInput.text 不能为空白');
    if (readyAtUtcMs < 0) {
      throw ArgumentError.value(readyAtUtcMs, 'readyAtUtcMs', '不能为负数');
    }
    if (capturedEndMs < 0) {
      throw ArgumentError.value(capturedEndMs, 'capturedEndMs', '不能为负数');
    }
    if (source.sourceId != segmentId) {
      throw ArgumentError(
        'SemanticInput.source.sourceId(${source.sourceId}) 必须等于 segmentId($segmentId)',
      );
    }
  }

  final String segmentId;
  final SourceVersionRef source;
  final String text;
  final int readyAtUtcMs;
  final int capturedEndMs;

  Map<String, Object?> toJson() => <String, Object?>{
        'segmentId': segmentId,
        'source': source.toJson(),
        'text': text,
        'readyAtUtcMs': readyAtUtcMs,
        'capturedEndMs': capturedEndMs,
      };

  static SemanticInput fromJson(Object? value) {
    if (value is! Map) throw const FormatException('SemanticInput 必须是对象');
    final Object? segmentId = value['segmentId'];
    final Object? text = value['text'];
    final Object? readyAtUtcMs = value['readyAtUtcMs'];
    final Object? capturedEndMs = value['capturedEndMs'];
    if (segmentId is! String || segmentId.isEmpty) {
      throw const FormatException('SemanticInput.segmentId 不能为空');
    }
    if (text is! String || text.trim().isEmpty) {
      throw const FormatException('SemanticInput.text 不能为空白');
    }
    if (readyAtUtcMs is! int || readyAtUtcMs < 0) {
      throw const FormatException('SemanticInput.readyAtUtcMs 必须是非负整数');
    }
    if (capturedEndMs is! int || capturedEndMs < 0) {
      throw const FormatException('SemanticInput.capturedEndMs 必须是非负整数');
    }
    return SemanticInput(
      segmentId: segmentId,
      source: SourceVersionRef.fromJson(value['source']),
      text: text,
      readyAtUtcMs: readyAtUtcMs,
      capturedEndMs: capturedEndMs,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SemanticInput &&
      other.segmentId == segmentId &&
      other.source == source &&
      other.text == text &&
      other.readyAtUtcMs == readyAtUtcMs &&
      other.capturedEndMs == capturedEndMs;

  @override
  int get hashCode => Object.hash(segmentId, source, text, readyAtUtcMs, capturedEndMs);
}

/// 半开 UTF-16 范围引用：`[start, end)`。
final class SemanticCitation {
  const SemanticCitation({
    required this.sourceIndex,
    required this.start,
    required this.end,
  })  : assert(sourceIndex >= 0, 'sourceIndex 不能为负数'),
        assert(start >= 0, 'start 不能为负数'),
        assert(end >= start, 'end 不能早于 start');

  final int sourceIndex;
  final int start;
  final int end;

  @override
  bool operator ==(Object other) =>
      other is SemanticCitation &&
      other.sourceIndex == sourceIndex &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(sourceIndex, start, end);
}

/// 一次批请求；[idempotencyKey] 唯一。
final class SemanticBatch {
  SemanticBatch({
    required this.sessionId,
    required this.layer,
    required List<SemanticInput> inputs,
    required this.model,
    required this.promptVersion,
    required this.idempotencyKey,
    required this.userInitiated,
    required this.endpointIdentity,
    List<SourceVersionRef> identityDependencies = const <SourceVersionRef>[],
  })  : inputs = List<SemanticInput>.unmodifiable(inputs),
        identityDependencies =
            List<SourceVersionRef>.unmodifiable(identityDependencies) {
    if (sessionId.isEmpty) throw ArgumentError.value(sessionId, 'sessionId', '不能为空');
    if (this.inputs.isEmpty) throw ArgumentError.value(inputs, 'inputs', '批至少需要一个输入');
    if (model.isEmpty) throw ArgumentError.value(model, 'model', '不能为空');
    if (promptVersion.isEmpty) {
      throw ArgumentError.value(promptVersion, 'promptVersion', '不能为空');
    }
    if (idempotencyKey.isEmpty) {
      throw ArgumentError.value(idempotencyKey, 'idempotencyKey', '不能为空');
    }
    if (endpointIdentity.isEmpty) {
      throw ArgumentError.value(endpointIdentity, 'endpointIdentity', '不能为空');
    }
    final Set<String> seen = <String>{};
    for (final SemanticInput input in this.inputs) {
      if (!seen.add(input.segmentId)) {
        throw ArgumentError('批内输入重复：${input.segmentId}');
      }
    }
    for (final SourceVersionRef dependency in this.identityDependencies) {
      if (!seen.add(dependency.sourceId)) {
        throw ArgumentError('批内来源重复：${dependency.sourceId}；数组顺序有语义，禁止去重');
      }
    }
  }

  final String sessionId;
  final ProcessingStage layer;
  final List<SemanticInput> inputs;
  final String model;
  final String promptVersion;
  final String idempotencyKey;
  final bool userInitiated;
  final String endpointIdentity;
  final List<SourceVersionRef> identityDependencies;

  /// 规范来源集：输入顺序在前，身份依赖在后。
  SourceSet get sourceSet => SourceSet(<SourceVersionRef>[
        ...inputs.map((SemanticInput input) => input.source),
        ...identityDependencies,
      ]);

  String get sourceSetHash => sourceSet.hash;
}

/// 一个批输出；非标题层每段一个产物，标题为会话单产物。
final class SemanticOutput {
  SemanticOutput({
    required this.segmentId,
    required this.text,
    List<SemanticCitation> citations = const <SemanticCitation>[],
  }) : citations = List<SemanticCitation>.unmodifiable(citations) {
    if (segmentId.isEmpty) {
      throw ArgumentError.value(segmentId, 'segmentId', '不能为空');
    }
    if (text.trim().isEmpty) throw ArgumentError('SemanticOutput.text 不能为空白');
  }

  final String segmentId;
  final String text;
  final List<SemanticCitation> citations;
}
