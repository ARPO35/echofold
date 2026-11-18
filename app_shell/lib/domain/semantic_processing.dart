/// 分层语义处理的持久化合同。
///
/// 这些类型只描述“调度器交给模型提供者的一次请求”及其产物，不含 HTTP、密钥或提示词正文；
/// 数据库里的 `jobs.layer` / `artifacts.layer` 用 [ProcessingStage.persistedLayer] 映射，
/// 阅读层只使用 [ProcessingStage.readingLayer]（标题不是阅读层）。
library;

import 'models.dart';

/// 一次处理任务所属的层；标题不扩充阅读层。
enum ProcessingStage {
  l1(1),
  l2(2),
  l3(3),
  title(4);

  const ProcessingStage(this.persistedLayer);

  /// 持久化层号：1/2/3/4，与 `jobs.layer`、`artifacts.layer` 一致。
  final int persistedLayer;

  /// 阅读层；标题返回 `null`。
  SemanticLayer? get readingLayer => switch (this) {
        ProcessingStage.l1 => SemanticLayer.l1,
        ProcessingStage.l2 => SemanticLayer.l2,
        ProcessingStage.l3 => SemanticLayer.l3,
        ProcessingStage.title => null,
      };

  /// 由持久化层号还原；未知层号返回 `null`。
  static ProcessingStage? fromPersistedLayer(int layer) {
    for (final ProcessingStage stage in values) {
      if (stage.persistedLayer == layer) return stage;
    }
    return null;
  }
}

/// 一个已提交、可进入某层请求的语义输入。
///
/// [source] 是进入该层时锁定的有效来源版本；[readyAtUtcMs] 是进入该层的提交时刻，
/// 用于 UTC 估算等待时长；[capturedEndMs] 是原生成功确认的实际采集结束 offset，
/// 只用于 `flush` 水位判断，不投递给模型。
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
    if (text.trim().isEmpty) {
      throw ArgumentError('SemanticInput.text 不能为空白');
    }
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
    if (value is! Map) {
      throw const FormatException('SemanticInput 必须是对象');
    }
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

/// 半开 UTF-16 范围引用：`[start, end)` 落在某个输入来源的正文内。
final class SemanticCitation {
  const SemanticCitation({
    required this.sourceIndex,
    required this.start,
    required this.end,
  }) : assert(sourceIndex >= 0, 'sourceIndex 不能为负数'),
       assert(start >= 0, 'start 不能为负数'),
       assert(end >= start, 'end 不能早于 start');

  /// 输入在批内的下标；引用因此可以跨输入。
  final int sourceIndex;
  final int start;
  final int end;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceIndex': sourceIndex,
        'start': start,
        'end': end,
      };

  static SemanticCitation fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('SemanticCitation 必须是对象');
    }
    final Object? sourceIndex = value['sourceIndex'];
    final Object? start = value['start'];
    final Object? end = value['end'];
    if (sourceIndex is! int || sourceIndex < 0) {
      throw const FormatException('SemanticCitation.sourceIndex 必须是非负整数');
    }
    if (start is! int || start < 0) {
      throw const FormatException('SemanticCitation.start 必须是非负整数');
    }
    if (end is! int || end < start) {
      throw const FormatException('SemanticCitation.end 不能早于 start');
    }
    return SemanticCitation(sourceIndex: sourceIndex, start: start, end: end);
  }

  @override
  bool operator ==(Object other) =>
      other is SemanticCitation &&
      other.sourceIndex == sourceIndex &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(sourceIndex, start, end);
}

/// 一次批请求；[idempotencyKey] 唯一，重放同一键得到同一任务。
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
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', '不能为空');
    }
    if (this.inputs.isEmpty) {
      throw ArgumentError.value(inputs, 'inputs', '批至少需要一个输入');
    }
    if (model.isEmpty) {
      throw ArgumentError.value(model, 'model', '不能为空');
    }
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

  /// 有序输入；顺序即语义顺序，禁止排序。
  final List<SemanticInput> inputs;
  final String model;
  final String promptVersion;
  final String idempotencyKey;
  final bool userInitiated;

  /// 规范 API 根；不含秘密。
  final String endpointIdentity;

  /// 说话人身份版本；只参与来源集与逐项校验，不投递声纹或标签正文。
  final List<SourceVersionRef> identityDependencies;

  /// 规范来源集：输入顺序在前，身份依赖在后，逐项保留。
  SourceSet get sourceSet => SourceSet(<SourceVersionRef>[
        ...inputs.map((SemanticInput input) => input.source),
        ...identityDependencies,
      ]);

  String get sourceSetHash => sourceSet.hash;

  Map<String, Object?> toJson() => <String, Object?>{
        'sessionId': sessionId,
        'layer': layer.persistedLayer,
        'inputs': inputs.map((SemanticInput input) => input.toJson()).toList(),
        'model': model,
        'promptVersion': promptVersion,
        'idempotencyKey': idempotencyKey,
        'userInitiated': userInitiated,
        'endpointIdentity': endpointIdentity,
        'identityDependencies':
            identityDependencies.map((SourceVersionRef ref) => ref.toJson()).toList(),
      };

  static SemanticBatch fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('SemanticBatch 必须是对象');
    }
    final Object? sessionId = value['sessionId'];
    final Object? layer = value['layer'];
    final Object? inputs = value['inputs'];
    final Object? model = value['model'];
    final Object? promptVersion = value['promptVersion'];
    final Object? idempotencyKey = value['idempotencyKey'];
    final Object? userInitiated = value['userInitiated'];
    final Object? endpointIdentity = value['endpointIdentity'];
    final Object? identityDependencies = value['identityDependencies'];
    if (sessionId is! String || sessionId.isEmpty) {
      throw const FormatException('SemanticBatch.sessionId 不能为空');
    }
    final ProcessingStage? stage =
        layer is int ? ProcessingStage.fromPersistedLayer(layer) : null;
    if (stage == null) {
      throw FormatException('未知的处理层：$layer');
    }
    if (inputs is! List || inputs.isEmpty) {
      throw const FormatException('SemanticBatch.inputs 必须是非空数组');
    }
    if (model is! String || model.isEmpty) {
      throw const FormatException('SemanticBatch.model 不能为空');
    }
    if (promptVersion is! String || promptVersion.isEmpty) {
      throw const FormatException('SemanticBatch.promptVersion 不能为空');
    }
    if (idempotencyKey is! String || idempotencyKey.isEmpty) {
      throw const FormatException('SemanticBatch.idempotencyKey 不能为空');
    }
    if (userInitiated is! bool) {
      throw const FormatException('SemanticBatch.userInitiated 必须是布尔值');
    }
    if (endpointIdentity is! String || endpointIdentity.isEmpty) {
      throw const FormatException('SemanticBatch.endpointIdentity 不能为空');
    }
    if (identityDependencies is! List) {
      throw const FormatException('SemanticBatch.identityDependencies 必须是数组');
    }
    return SemanticBatch(
      sessionId: sessionId,
      layer: stage,
      inputs: inputs.map(SemanticInput.fromJson).toList(growable: false),
      model: model,
      promptVersion: promptVersion,
      idempotencyKey: idempotencyKey,
      userInitiated: userInitiated,
      endpointIdentity: endpointIdentity,
      identityDependencies:
          identityDependencies.map(SourceVersionRef.fromJson).toList(growable: false),
    );
  }
}

/// 一个批输出；非标题层每段一个产物，标题为会话单产物。
final class SemanticOutput {
  SemanticOutput({
    required this.segmentId,
    required this.text,
    List<SemanticCitation> citations = const <SemanticCitation>[],
  })  : citations = List<SemanticCitation>.unmodifiable(citations) {
    if (segmentId.isEmpty) {
      throw ArgumentError.value(segmentId, 'segmentId', '不能为空');
    }
    if (text.trim().isEmpty) {
      throw ArgumentError('SemanticOutput.text 不能为空白');
    }
  }

  final String segmentId;
  final String text;
  final List<SemanticCitation> citations;

  Map<String, Object?> toJson() => <String, Object?>{
        'segmentId': segmentId,
        'text': text,
        'citations':
            citations.map((SemanticCitation citation) => citation.toJson()).toList(),
      };

  static SemanticOutput fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('SemanticOutput 必须是对象');
    }
    final Object? segmentId = value['segmentId'];
    final Object? text = value['text'];
    final Object? citations = value['citations'];
    if (segmentId is! String || segmentId.isEmpty) {
      throw const FormatException('SemanticOutput.segmentId 不能为空');
    }
    if (text is! String || text.trim().isEmpty) {
      throw const FormatException('SemanticOutput.text 不能为空白');
    }
    if (citations is! List) {
      throw const FormatException('SemanticOutput.citations 必须是数组');
    }
    return SemanticOutput(
      segmentId: segmentId,
      text: text,
      citations: citations.map(SemanticCitation.fromJson).toList(growable: false),
    );
  }
}