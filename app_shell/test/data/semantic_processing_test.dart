import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/domain/semantic_processing.dart';
import 'package:flutter_test/flutter_test.dart';

/// 分层处理合同：层号映射、规范来源顺序与严格 JSON 校验。
void main() {
  SourceVersionRef ref(String id, String version, SourceKind kind) =>
      SourceVersionRef(sourceId: id, versionId: version, sourceKind: kind);

  SemanticInput input(String segmentId, String version, String text) => SemanticInput(
        segmentId: segmentId,
        source: ref(segmentId, version, SourceKind.finalSource),
        text: text,
        readyAtUtcMs: 1000,
        capturedEndMs: 2000,
      );

  SemanticBatch batch({
    List<SemanticInput>? inputs,
    List<SourceVersionRef> identityDependencies = const <SourceVersionRef>[],
    ProcessingStage layer = ProcessingStage.l1,
  }) =>
      SemanticBatch(
        sessionId: 's',
        layer: layer,
        inputs: inputs ?? <SemanticInput>[input('a', 'a:l0', '甲。'), input('b', 'b:l0', '乙。')],
        model: 'model-1',
        promptVersion: 'prompt-1',
        idempotencyKey: 'key-1',
        userInitiated: true,
        endpointIdentity: 'https://api.example.com/v1',
        identityDependencies: identityDependencies,
      );

  test('处理层映射：1..4，标题不是阅读层', () {
    expect(ProcessingStage.l1.persistedLayer, 1);
    expect(ProcessingStage.l2.persistedLayer, 2);
    expect(ProcessingStage.l3.persistedLayer, 3);
    expect(ProcessingStage.title.persistedLayer, 4);
    expect(ProcessingStage.l1.readingLayer, SemanticLayer.l1);
    expect(ProcessingStage.l2.readingLayer, SemanticLayer.l2);
    expect(ProcessingStage.l3.readingLayer, SemanticLayer.l3);
    expect(ProcessingStage.title.readingLayer, isNull);
    expect(ProcessingStage.fromPersistedLayer(4), ProcessingStage.title);
    expect(ProcessingStage.fromPersistedLayer(9), isNull);
  });

  test('规范来源集保留输入顺序与身份依赖顺序', () {
    final SemanticBatch value = batch(
      identityDependencies: <SourceVersionRef>[
        ref('s:NAME:spk-1', 'speaker-edit:1', SourceKind.speaker),
      ],
    );
    expect(
      value.sourceSet.ordered.map((SourceVersionRef ref) => ref.sourceId).toList(),
      <String>['a', 'b', 's:NAME:spk-1'],
    );
    expect(value.sourceSetHash, value.sourceSet.hash);
    expect(value.sourceSet.ordered.last.sourceKind, SourceKind.speaker);
  });

  test('重复 sourceId 抛错而不是悄悄去重', () {
    expect(
      () => SemanticBatch(
        sessionId: 's',
        layer: ProcessingStage.l1,
        inputs: <SemanticInput>[input('a', 'a:l0', '甲。'), input('a', 'a:l0', '乙。')],
        model: 'm',
        promptVersion: 'p',
        idempotencyKey: 'k',
        userInitiated: false,
        endpointIdentity: 'https://api.example.com',
      ),
      throwsArgumentError,
    );
    expect(
      () => batch(
        identityDependencies: <SourceVersionRef>[
          ref('a', 'a:l0', SourceKind.finalSource),
        ],
      ),
      throwsArgumentError,
    );
  });

  test('批与输出 JSON 往返保持顺序与引用', () {
    final SemanticBatch original = batch();
    final SemanticBatch restored = SemanticBatch.fromJson(
      Map<String, Object?>.from(original.toJson()),
    );
    expect(restored.sessionId, original.sessionId);
    expect(restored.layer, original.layer);
    expect(restored.userInitiated, isTrue);
    expect(restored.endpointIdentity, original.endpointIdentity);
    expect(restored.sourceSetHash, original.sourceSetHash);
    expect(restored.inputs, original.inputs);

    final SemanticOutput output = SemanticOutput(
      segmentId: 'a',
      text: '甲。',
      citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
    );
    final SemanticOutput copy = SemanticOutput.fromJson(
      Map<String, Object?>.from(output.toJson()),
    );
    expect(copy.segmentId, output.segmentId);
    expect(copy.text, output.text);
    expect(copy.citations, output.citations);
  });

  test('空 ID、空白正文、负范围与倒序范围一律拒绝', () {
    expect(
      () => SemanticInput(
        segmentId: '',
        source: ref('a', 'a:l0', SourceKind.finalSource),
        text: '甲。',
        readyAtUtcMs: 0,
        capturedEndMs: 0,
      ),
      throwsArgumentError,
    );
    expect(
      () => SemanticInput(
        segmentId: 'a',
        source: ref('a', 'a:l0', SourceKind.finalSource),
        text: '   ',
        readyAtUtcMs: 0,
        capturedEndMs: 0,
      ),
      throwsArgumentError,
    );
    expect(
      () => SemanticInput.fromJson(<String, Object?>{
        'segmentId': 'a',
        'source': ref('a', 'a:l0', SourceKind.finalSource).toJson(),
        'text': '甲。',
        'readyAtUtcMs': -1,
        'capturedEndMs': 0,
      }),
      throwsFormatException,
    );
    expect(
      () => SemanticCitation.fromJson(<String, Object?>{'sourceIndex': 0, 'start': 3, 'end': 2}),
      throwsFormatException,
    );
    expect(
      () => SemanticCitation.fromJson(<String, Object?>{'sourceIndex': 0, 'start': -1, 'end': 2}),
      throwsFormatException,
    );
    expect(
      () => SemanticOutput(segmentId: 'a', text: '  '),
      throwsArgumentError,
    );
    expect(
      () => SemanticBatch.fromJson(<String, Object?>{
        'sessionId': 's',
        'layer': 7,
        'inputs': <Object?>[input('a', 'a:l0', '甲。').toJson()],
        'model': 'm',
        'promptVersion': 'p',
        'idempotencyKey': 'k',
        'userInitiated': false,
        'endpointIdentity': 'x',
        'identityDependencies': <Object?>[],
      }),
      throwsFormatException,
    );
  });

  test('输入来源必须与段 ID 同源', () {
    expect(
      () => SemanticInput(
        segmentId: 'a',
        source: ref('b', 'b:l0', SourceKind.finalSource),
        text: '甲。',
        readyAtUtcMs: 0,
        capturedEndMs: 0,
      ),
      throwsArgumentError,
    );
  });
}