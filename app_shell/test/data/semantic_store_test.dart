import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart' show NativeDatabase;
import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_projection.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/domain/semantic_processing.dart';
import 'package:echofold_app/export/session_export_loader.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只统计 SELECT 次数，用于确认规划快照只加载一次投影。
final class _SelectCounter extends QueryInterceptor {
  int selects = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    selects++;
    return super.runSelect(executor, statement, args);
  }
}

/// 分层语义存储：待批来源、队列、整批提交、依赖失效与标题首展。
void main() {
  late EchoDatabase database;
  late TranscriptStore transcript;
  late SemanticStore store;

  setUp(() {
    database = EchoDatabase.inMemory();
    transcript = TranscriptStore(database);
    store = SemanticStore(database);
  });

  tearDown(() => database.close());

  AsrFinal finalEvent({
    int seq = 1,
    String? finalId,
    String text = '第一段。',
    int start = 0,
    int end = 1000,
    int finalizedAt = 1000,
  }) =>
      AsrFinal(
        sessionId: 's',
        generation: 0,
        seq: seq,
        finalId: finalId ?? 's-final-$seq',
        text: text,
        finalizedAtUtcMs: finalizedAt,
        captureStartedMonoNs: start * 1000000,
        captureEndedMonoNs: end * 1000000,
        capturedStartMs: start,
        capturedEndMs: end,
        chunkIds: <String>['s-chunk'],
        modelId: 'm',
        modelVersion: '1',
      );

  AsrGap gapEvent({int seq = 9, int start = 2000, int end = 3000}) => AsrGap(
        sessionId: 's',
        generation: 0,
        seq: seq,
        segmentId: 's:gap:1',
        finalizedAtUtcMs: 5000,
        captureStartedMonoNs: start * 1000000,
        captureEndedMonoNs: end * 1000000,
        capturedStartMs: start,
        capturedEndMs: end,
        gapReason: 'ASR_OVERLOAD',
        chunkIds: <String>['s-chunk'],
        modelId: 'm',
        modelVersion: '1',
        lagMs: 16000,
      );

  SemanticBatch batchFor(
    ProcessingStage layer,
    List<SemanticInput> inputs, {
    String key = 'key-1',
    bool userInitiated = false,
    List<SourceVersionRef> identityDependencies = const <SourceVersionRef>[],
  }) =>
      SemanticBatch(
        sessionId: 's',
        layer: layer,
        inputs: inputs,
        model: 'model-1',
        promptVersion: 'prompt-1',
        idempotencyKey: key,
        userInitiated: userInitiated,
        endpointIdentity: 'https://api.example.com/v1',
        identityDependencies: identityDependencies,
      );

  /// 入队、领取并提交一层；返回提交结果。
  Future<bool> process(
    ProcessingStage layer,
    List<SemanticOutput> Function(List<SemanticInput> inputs) build, {
    String key = 'key-1',
    bool userInitiated = false,
    List<SourceVersionRef> identityDependencies = const <SourceVersionRef>[],
  }) async {
    final List<SemanticInput> inputs = await store.pending('s', layer);
    final SemanticBatch batch = batchFor(
      layer,
      inputs,
      key: key,
      userInitiated: userInitiated,
      identityDependencies: identityDependencies,
    );
    expect(await store.enqueue(batch), isTrue);
    final SemanticBatch claimed = (await store.claimNext())!;
    return store.commit(claimed, build(inputs));
  }

  test('pending L1 按 ordinal 返回有效 L0，未重识别的 GAP 不计字数', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '第一段。'));
    await transcript.append(gapEvent(seq: 2));
    await transcript.append(finalEvent(seq: 3, finalId: 'f2', text: '第二段。', start: 3000, end: 4000));

    final List<SemanticInput> initial = await store.pending('s', ProcessingStage.l1);
    expect(initial.map((SemanticInput input) => input.segmentId).toList(), <String>['f1', 'f2']);
    expect(initial.map((SemanticInput input) => input.text).toList(), <String>['第一段。', '第二段。']);
    expect(initial.first.source.versionId, 'f1:l0');
    expect(initial.first.source.sourceKind, SourceKind.finalSource);
    expect(initial.first.capturedEndMs, 1000);
    expect(initial.first.readyAtUtcMs, 1000);

    // 成功重识别的 GAP 用新文字获得资格，原 GAP 证据不变。
    await transcript.saveRecognition(
      segmentId: 's:gap:1',
      text: '缺口识别文字',
      modelId: 'm',
      modelVersion: '1',
      start: 2000,
      end: 3000,
      createdAt: 6000,
    );
    final List<SemanticInput> afterGap = await store.pending('s', ProcessingStage.l1);
    expect(afterGap.map((SemanticInput input) => input.segmentId).toList(), <String>['f1', 's:gap:1', 'f2']);
    expect(afterGap[1].text, '缺口识别文字');
    expect(afterGap[1].source.sourceKind, SourceKind.gap);
  });

  test('人工 L1 接管后不再生成 AI L1，撤销后重新可处理', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));

    await store.editUserText('f1', '人工改写。');
    expect(await store.pending('s', ProcessingStage.l1), isEmpty);
    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l1);
    expect(views.single.visibleText, '人工改写。');

    await store.deleteUserText('f1');
    final List<SemanticInput> restored = await store.pending('s', ProcessingStage.l1);
    expect(restored.single.segmentId, 'f1');
    expect(restored.single.text, '第一段。');
    // USER 历史只追加不删除。
    final QueryRow userVersions = await database.customSelect(
      "SELECT COUNT(*) AS n FROM versions WHERE segment_id = 'f1' AND kind = 'USER'",
    ).getSingle();
    expect(userVersions.read<int>('n'), 1);
  });

  test('enqueue 幂等，按会话活动任务容量 32 拒绝', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final SemanticInput input = (await store.pending('s', ProcessingStage.l1)).single;

    final SemanticBatch first = batchFor(ProcessingStage.l1, <SemanticInput>[input], key: 'k0');
    expect(await store.enqueue(first), isTrue);
    expect(await store.enqueue(first), isTrue, reason: '同一 idempotencyKey 幂等');
    QueryRow count = await database.customSelect('SELECT COUNT(*) AS n FROM jobs').getSingle();
    expect(count.read<int>('n'), 1);

    for (int index = 1; index < 32; index++) {
      expect(
        await store.enqueue(batchFor(ProcessingStage.l1, <SemanticInput>[input], key: 'k$index')),
        isTrue,
      );
    }
    expect(
      await store.enqueue(batchFor(ProcessingStage.l1, <SemanticInput>[input], key: 'k32')),
      isFalse,
      reason: '同会话 32 个排队/运行任务后拒绝',
    );
    count = await database.customSelect('SELECT COUNT(*) AS n FROM jobs').getSingle();
    expect(count.read<int>('n'), 32);
  });

  test('claimNext 按就绪时间领取并重建批的持久字段', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final SemanticInput input = (await store.pending('s', ProcessingStage.l1)).single;

    final SemanticInput late = SemanticInput(
      segmentId: input.segmentId,
      source: input.source,
      text: input.text,
      readyAtUtcMs: 9000,
      capturedEndMs: input.capturedEndMs,
    );
    final SourceVersionRef speaker = SourceVersionRef(
      sourceId: 's:NAME:spk-1',
      versionId: 'speaker-edit:1',
      sourceKind: SourceKind.speaker,
    );
    await store.enqueue(batchFor(ProcessingStage.l1, <SemanticInput>[late], key: 'kLate'));
    await store.enqueue(batchFor(
      ProcessingStage.l1,
      <SemanticInput>[input],
      key: 'kEarly',
      userInitiated: true,
      identityDependencies: <SourceVersionRef>[speaker],
    ));

    final SemanticBatch early = (await store.claimNext())!;
    expect(early.idempotencyKey, 'kEarly');
    expect(early.userInitiated, isTrue);
    expect(early.endpointIdentity, 'https://api.example.com/v1');
    expect(early.identityDependencies.single, speaker);
    expect(early.sourceSet.ordered.length, 2);
    expect((await store.claimNext())!.idempotencyKey, 'kLate');
    expect(await store.claimNext(), isNull);

    final QueryRow row = await database.customSelect(
      "SELECT captured_through_ms, inputs FROM jobs WHERE id = 'kEarly'",
    ).getSingle();
    expect(row.read<int>('captured_through_ms'), 1000);
    final List<Object?> persisted = jsonDecode(row.read<String>('inputs')) as List;
    expect(persisted.single, containsPair('segmentId', 'f1'));
  });

  test('L1→L2→L3 提交逐层折叠，产物来源即规范来源集', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '第一段。'));

    expect(
      await process(
        ProcessingStage.l1,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(segmentId: inputs.single.segmentId, text: '校订后的第一段。'),
        ],
        key: 'kL1',
      ),
      isTrue,
    );
    List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l1);
    expect(views.single.visibleText, '校订后的第一段。');
    expect(views.single.isFolded, isFalse);
    expect(await store.pending('s', ProcessingStage.l1), isEmpty);

    final List<SemanticInput> l2Inputs = await store.pending('s', ProcessingStage.l2);
    expect(l2Inputs.single.text, '校订后的第一段。');
    expect(l2Inputs.single.source.sourceKind, SourceKind.ai);
    expect(
      await process(
        ProcessingStage.l2,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(
            segmentId: inputs.single.segmentId,
            text: '第一段',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 3)],
          ),
        ],
        key: 'kL2',
      ),
      isTrue,
    );
    views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l2);
    expect(views.single.isFolded, isTrue);
    expect(views.single.l2Text, '第一段');

    final QueryRow artifact = await database.customSelect(
      "SELECT source_versions, citations FROM artifacts WHERE segment_id = 'f1' AND layer = 2",
    ).getSingle();
    expect(
      artifact.read<String>('source_versions'),
      '[{"sourceId":"f1","versionId":"art:kL1:f1","sourceKind":"AI"}]',
      reason: 'L2 来源必须指向有效 L1 产物',
    );
    expect(
      jsonDecode(artifact.read<String>('citations')),
      <Object?>[
        <String, Object?>{
          'sourceId': 'f1',
          'versionId': 'art:kL1:f1',
          'startChar': 0,
          'endChar': 3,
        },
      ],
      reason: '引用必须按输入来源解析为持久化 ArtifactCitation',
    );
    final exported = await SessionExportLoader(database).load('s');
    final List<SemanticArtifact> exportedL2 = <SemanticArtifact>[
      for (final SemanticArtifact item in exported.artifactsOf('f1'))
        if (item.layer == SemanticLayer.l2) item,
    ];
    expect(exportedL2, hasLength(1));
    final ArtifactCitation citation = exportedL2.single.citations.single;
    expect(citation.sourceId, 'f1');
    expect(citation.versionId, 'art:kL1:f1');
    expect(citation.startChar, 0);
    expect(citation.endChar, 3);

    expect(
      await process(
        ProcessingStage.l3,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(
            segmentId: inputs.single.segmentId,
            text: '段',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 2)],
          ),
        ],
        key: 'kL3',
      ),
      isTrue,
    );
    views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l3);
    expect(views.single.l3Text, '段');
  });

  test('来源在请求期间变化时整批丢弃且不写产物', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    await store.enqueue(batchFor(ProcessingStage.l1, inputs, key: 'stale'));
    final SemanticBatch claimed = (await store.claimNext())!;

    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 9000,
    );

    final bool accepted = await store.commit(
      claimed,
      <SemanticOutput>[SemanticOutput(segmentId: 'f1', text: '旧结果')],
    );
    expect(accepted, isFalse, reason: '逐项来源不一致必须整批丢弃');
    final QueryRow artifacts = await database.customSelect(
      'SELECT COUNT(*) AS n FROM artifacts',
    ).getSingle();
    expect(artifacts.read<int>('n'), 0);
    final QueryRow job = await database.customSelect(
      "SELECT state, error_category FROM jobs WHERE id = 'stale'",
    ).getSingle();
    expect(job.read<String>('state'), 'SUPERSEDED');
    expect(job.read<String>('error_category'), 'SOURCE_CHANGED');
  });

  test('批内任一来源变化则整批零提交，无关产物仍有效', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '第一段。'));
    await transcript.append(finalEvent(seq: 2, finalId: 'f2', text: '第二段。', start: 1000, end: 2000));
    await process(
      ProcessingStage.l1,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(segmentId: inputs[0].segmentId, text: '甲。'),
        SemanticOutput(segmentId: inputs[1].segmentId, text: '乙。'),
      ],
      key: 'l1',
    );
    final List<SemanticInput> l2Inputs = await store.pending('s', ProcessingStage.l2);
    expect(l2Inputs.length, 2);
    await store.enqueue(batchFor(ProcessingStage.l2, l2Inputs, key: 'l2-batch'));
    final SemanticBatch claimed = (await store.claimNext())!;

    // 只改 B 的来源；A 的 L1 产物必须不受影响，但整批 L2 不得提交任何产物。
    await store.editUserText('f2', '人工改写。');
    final bool accepted = await store.commit(
      claimed,
      <SemanticOutput>[
        SemanticOutput(
          segmentId: 'f1',
          text: '甲',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
        SemanticOutput(
          segmentId: 'f2',
          text: '乙',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 1, start: 0, end: 1)],
        ),
      ],
    );
    expect(accepted, isFalse);
    final QueryRow l2 = await database.customSelect(
      'SELECT COUNT(*) AS n FROM artifacts WHERE layer = 2',
    ).getSingle();
    expect(l2.read<int>('n'), 0, reason: '整批零提交，不得只写 A');
    final QueryRow f1L1 = await database.customSelect(
      "SELECT state FROM artifacts WHERE segment_id = 'f1' AND layer = 1",
    ).getSingle();
    expect(f1L1.read<String>('state'), 'READY', reason: 'A 的无关产物仍有效');
    final QueryRow job = await database.customSelect(
      "SELECT state FROM jobs WHERE id = 'l2-batch'",
    ).getSingle();
    expect(job.read<String>('state'), anyOf('SUPERSEDED', 'CANCELLED'));
  });

  test('非法输出整批丢弃：越界引用、空引用与跨段引用', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await transcript.append(finalEvent(seq: 2, finalId: 'f2', text: '第二段。', start: 1000, end: 2000));

    Future<bool> commitWith(List<SemanticOutput> outputs, String key) async {
      final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
      await store.enqueue(batchFor(ProcessingStage.l1, inputs, key: key));
      final SemanticBatch claimed = (await store.claimNext())!;
      return store.commit(claimed, outputs);
    }

    final List<SemanticOutput> base = <SemanticOutput>[
      SemanticOutput(segmentId: 'f1', text: '甲'),
      SemanticOutput(segmentId: 'f2', text: '乙'),
    ];

    // L1 允许空引用；先把两层推到 L2 以测试引用规则。
    expect(await commitWith(base, 'bad-1'), isTrue);
    expect(
      await process(
        ProcessingStage.l2,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(segmentId: inputs[0].segmentId, text: '甲'),
          SemanticOutput(
            segmentId: inputs[1].segmentId,
            text: '乙',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
          ),
        ],
        key: 'bad-2',
      ),
      isFalse,
      reason: '非标题输出不得引用其他来源',
    );
    expect(
      await process(
        ProcessingStage.l2,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(segmentId: inputs[0].segmentId, text: '甲'),
          SemanticOutput(
            segmentId: inputs[1].segmentId,
            text: '乙',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 1, start: 0, end: 99)],
          ),
        ],
        key: 'bad-3',
      ),
      isFalse,
      reason: '引用不得越出目标来源正文',
    );
    expect(
      await process(
        ProcessingStage.l2,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(segmentId: inputs[1].segmentId, text: '乙'),
          SemanticOutput(segmentId: inputs[0].segmentId, text: '甲'),
        ],
        key: 'bad-4',
      ),
      isFalse,
      reason: '每源恰好一个输出且顺序不变',
    );
    final QueryRow l2 = await database.customSelect(
      'SELECT COUNT(*) AS n FROM artifacts WHERE layer = 2',
    ).getSingle();
    expect(l2.read<int>('n'), 0);
    final QueryRow cancelled = await database.customSelect(
      "SELECT COUNT(*) AS n FROM jobs WHERE state = 'CANCELLED'",
    ).getSingle();
    expect(cancelled.read<int>('n'), 3);
  });

  test('终态失败阻塞重复安排，显式重试重新可领取', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    final SemanticBatch batch = batchFor(ProcessingStage.l1, inputs, key: 'fail-1');
    await store.enqueue(batch);
    final SemanticBatch claimed = (await store.claimNext())!;
    await store.fail(claimed, 'HTTP_401');

    expect(await store.pending('s', ProcessingStage.l1), isEmpty);
    expect(await store.claimNext(), isNull);
    final QueryRow failed = await database.customSelect(
      "SELECT state, error_category, attempts FROM jobs WHERE id = 'fail-1'",
    ).getSingle();
    expect(failed.read<String>('state'), 'FAILED');
    expect(failed.read<String>('error_category'), 'HTTP_401');

    await store.retryFailed('s', 'f1');
    final QueryRow retried = await database.customSelect(
      "SELECT state, error_category, attempts FROM jobs WHERE id = 'fail-1'",
    ).getSingle();
    expect(retried.read<String>('state'), 'QUEUED');
    expect(retried.readNullable<String>('error_category'), isNull);
    expect(retried.read<int>('attempts'), 1);
    expect((await store.claimNext())!.idempotencyKey, 'fail-1');
  });

  test('分组 L1 任务的多个输入各自被阻塞，失败后仍不重复安排', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '第一段。'));
    await transcript.append(finalEvent(seq: 2, finalId: 'f2', text: '第二段。', start: 1000, end: 2000));
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    expect(inputs.map((SemanticInput input) => input.segmentId).toList(), <String>['f1', 'f2']);

    // 真机分组批：一个任务覆盖两个输入，来源集顺序为 f1、f2。
    await store.enqueue(batchFor(ProcessingStage.l1, inputs, key: 'grouped'));
    expect(
      await store.pending('s', ProcessingStage.l1),
      isEmpty,
      reason: '排队中的分组任务必须阻塞组内每个输入',
    );

    final SemanticBatch claimed = (await store.claimNext())!;
    expect(claimed.idempotencyKey, 'grouped');
    expect(
      await store.pending('s', ProcessingStage.l1),
      isEmpty,
      reason: '运行中的分组任务仍须阻塞组内每个输入',
    );

    await store.fail(claimed, 'HTTP_503');
    expect(
      await store.pending('s', ProcessingStage.l1),
      isEmpty,
      reason: '终态失败等待显式重试，不得重新排空',
    );
  });

  test('recoverJobs 把未提交的 RUNNING 还原为 QUEUED', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    await store.enqueue(batchFor(ProcessingStage.l1, inputs, key: 'recover-1'));
    expect((await store.claimNext())!.idempotencyKey, 'recover-1');

    await store.recoverJobs();
    final SemanticBatch recovered = (await store.claimNext())!;
    expect(recovered.idempotencyKey, 'recover-1');
  });

  test('人工编辑沿来源依赖递归失效 L2/L3/标题，只影响相关产物', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await transcript.append(finalEvent(seq: 2, finalId: 'f2', text: '第二段。', start: 1000, end: 2000));
    await process(
      ProcessingStage.l1,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(segmentId: 'f1', text: '甲。'),
        SemanticOutput(segmentId: 'f2', text: '乙。'),
      ],
      key: 'l1',
    );
    await process(
      ProcessingStage.l2,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(
          segmentId: inputs[0].segmentId,
          text: '甲',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
        SemanticOutput(
          segmentId: inputs[1].segmentId,
          text: '乙',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 1, start: 0, end: 1)],
        ),
      ],
      key: 'l2',
    );
    await process(
      ProcessingStage.title,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(
          segmentId: 's',
          text: '会话标题',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
      ],
      key: 'title',
    );
    expect((await store.pending('s', ProcessingStage.title)), isEmpty);

    await store.editUserText('f1', '人工改写的甲。');

    final QueryRow stale = await database.customSelect(
      "SELECT COUNT(*) AS n FROM artifacts WHERE state = 'STALE' AND segment_id = 'f1'",
    ).getSingle();
    expect(stale.read<int>('n'), 1, reason: '只失效 f1 的 L2');
    final QueryRow alive = await database.customSelect(
      "SELECT state FROM artifacts WHERE segment_id = 'f2' AND layer = 2",
    ).getSingle();
    expect(alive.read<String>('state'), 'READY');
    final QueryRow title = await database.customSelect(
      'SELECT latest_title, latest_version_id FROM titles',
    ).getSingle();
    expect(title.readNullable<String>('latest_title'), isNull, reason: 'L1 集变化后旧标题不再有效');
    expect(title.readNullable<String>('latest_version_id'), isNull);

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views[0].visibleLayer, SemanticLayer.l1);
    expect(views[0].visibleText, '人工改写的甲。');
    expect(views[1].visibleLayer, SemanticLayer.l2, reason: '无关段保持折叠');
  });

  test('空白编辑拒绝且不写版本', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await expectLater(store.editUserText('f1', '   '), throwsArgumentError);
    final QueryRow versions = await database.customSelect(
      "SELECT COUNT(*) AS n FROM versions WHERE segment_id = 'f1'",
    ).getSingle();
    expect(versions.read<int>('n'), 1);
  });

  test('标题批覆盖后不再待批，更新只替换内容', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await transcript.append(finalEvent(seq: 2, finalId: 'f2', text: '第二段。', start: 1000, end: 2000));
    await process(
      ProcessingStage.l1,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(segmentId: inputs[0].segmentId, text: '甲。'),
        SemanticOutput(segmentId: inputs[1].segmentId, text: '乙。'),
      ],
      key: 'l1',
    );

    final List<SemanticInput> titleInputs = await store.pending('s', ProcessingStage.title);
    expect(titleInputs.map((SemanticInput input) => input.segmentId).toList(), <String>['f1', 'f2']);
    expect(
      await process(
        ProcessingStage.title,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(
            segmentId: 's',
            text: '会话标题',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 1, start: 0, end: 1)],
          ),
        ],
        key: 'title',
      ),
      isTrue,
    );
    expect(await store.pending('s', ProcessingStage.title), isEmpty);

    QueryRow row = await database.customSelect(
      'SELECT latest_title, latest_version_id FROM titles',
    ).getSingle();
    expect(row.read<String>('latest_title'), '会话标题');
    final QueryRow titleArtifact = await database.customSelect(
      "SELECT citations FROM artifacts WHERE id = 'art:title'",
    ).getSingle();
    expect(
      jsonDecode(titleArtifact.read<String>('citations')),
      <Object?>[
        <String, Object?>{
          'sourceId': 'f2',
          'versionId': 'art:l1:f2',
          'startChar': 0,
          'endChar': 1,
        },
      ],
      reason: '标题引用同样按输入来源解析',
    );
    final exported = await SessionExportLoader(database).load('s');
    final ArtifactCitation titleCitation =
        exported.titleArtifact!.citations.single;
    expect(titleCitation.sourceId, 'f2');
    expect(titleCitation.versionId, 'art:l1:f2');
    expect(titleCitation.startChar, 0);
    expect(titleCitation.endChar, 1);

    // 新标题只更新内容。
    await transcript.append(finalEvent(seq: 3, finalId: 'f3', text: '第三段。', start: 2000, end: 3000));
    await process(
      ProcessingStage.l1,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(segmentId: 'f3', text: '丙。'),
      ],
      key: 'l1-b',
    );
    expect((await store.pending('s', ProcessingStage.title)).length, 3);
    expect(
      await process(
        ProcessingStage.title,
        (List<SemanticInput> inputs) => <SemanticOutput>[
          SemanticOutput(
            segmentId: 's',
            text: '更新的标题',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 2, start: 0, end: 1)],
          ),
        ],
        key: 'title-2',
      ),
      isTrue,
    );
    row = await database.customSelect(
      'SELECT latest_title FROM titles',
    ).getSingle();
    expect(row.read<String>('latest_title'), '更新的标题');
  });

  test('说话人身份版本参与任务来源，变化即作废排队任务', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await transcript.editSpeaker('s', 'spk-1', 'NAME', '张三');
    final SourceVersionRef speaker = (await transcript.speakerSource('s', 'spk-1', 'NAME'))!;
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    await store.enqueue(batchFor(
      ProcessingStage.l1,
      inputs,
      key: 'speaker-task',
      identityDependencies: <SourceVersionRef>[speaker],
    ));

    await transcript.editSpeaker('s', 'spk-1', 'NAME', '李四');
    expect(await store.claimNext(), isNull, reason: '身份版本变化后旧任务不得继续');
    final QueryRow job = await database.customSelect(
      "SELECT state FROM jobs WHERE id = 'speaker-task'",
    ).getSingle();
    expect(job.read<String>('state'), 'SUPERSEDED');
  });

  test('changes 只在提交后通知，schedulableSessions 跟随待处理输入', () async {
    final Completer<void> signal = Completer<void>();
    final StreamSubscription<void> subscription =
        store.changes.listen((_) => signal.complete());
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    await signal.future;
    await subscription.cancel();

    expect(await store.schedulableSessions(), <String>['s']);
    await process(
      ProcessingStage.l1,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(segmentId: 'f1', text: '甲。'),
      ],
      key: 'l1',
    );
    expect(await store.schedulableSessions(), <String>['s'], reason: 'L2 仍待处理');
    await process(
      ProcessingStage.l2,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(
          segmentId: 'f1',
          text: '甲',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
      ],
      key: 'l2',
    );
    await process(
      ProcessingStage.l3,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(
          segmentId: 'f1',
          text: '甲',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
      ],
      key: 'l3',
    );
    await process(
      ProcessingStage.title,
      (List<SemanticInput> inputs) => <SemanticOutput>[
        SemanticOutput(
          segmentId: 's',
          text: '标题',
          citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
        ),
      ],
      key: 'title',
    );
    expect(await store.schedulableSessions(), isEmpty);
  });

  test('规划快照只加载一次投影，各层待批与标题资格共享', () async {
    final _SelectCounter counter = _SelectCounter();
    final EchoDatabase counted =
        EchoDatabase(NativeDatabase.memory().interceptWith(counter));
    try {
      final TranscriptStore countedTranscript = TranscriptStore(counted);
      await countedTranscript.append(finalEvent(seq: 1, finalId: 'f1'));
      final SemanticStore countedStore = SemanticStore(counted);

      int before = counter.selects;
      final SemanticSnapshot snapshot = await countedStore.projection.load('s');
      final int projectionSelects = counter.selects - before;
      expect(projectionSelects, greaterThan(0));

      before = counter.selects;
      final SemanticPlanSnapshot plan = await countedStore.planSnapshot('s');
      expect(
        counter.selects - before,
        projectionSelects,
        reason: '规划快照应与单次投影读取等价，不能逐层重读',
      );
      expect(plan.snapshot.chains.single.segment.id, 'f1');

      before = counter.selects;
      expect(plan.pending(ProcessingStage.l1), isNotEmpty);
      expect(plan.pending(ProcessingStage.l2), isEmpty);
      expect(plan.pending(ProcessingStage.l3), isEmpty);
      expect(plan.pending(ProcessingStage.title), isEmpty);
      expect(counter.selects, before, reason: '同快照内各层待批不得再次查库');
      expect(snapshot.chains.single.l0Text, '第一段。');

      before = counter.selects;
      final List<String> sessions = await countedStore.schedulableSessions();
      final int listingSelects = counter.selects - before;
      expect(sessions, <String>['s']);

      before = counter.selects;
      final List<String> visited = <String>[];
      await countedStore.forEachSchedulablePlan(
        (SemanticPlanSnapshot item) async {
          visited.add(item.sessionId);
          for (final ProcessingStage stage in ProcessingStage.values) {
            item.pending(stage);
          }
        },
      );
      expect(visited, sessions);
      expect(
        counter.selects - before,
        listingSelects,
        reason: '规划扫描不得比仅取会话列表多读投影',
      );
    } finally {
      await counted.close();
    }
  });

  test('规划快照按轮读取：来源变化后旧快照保留旧来源、新快照给出新来源', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final SemanticPlanSnapshot first = await store.planSnapshot('s');
    expect(first.pending(ProcessingStage.l1).single.source.versionId, 'f1:l0');

    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 9000,
    );

    expect(
      first.pending(ProcessingStage.l1).single.source.versionId,
      'f1:l0',
      reason: '旧快照只读，不因新写入自行变化',
    );
    final SemanticPlanSnapshot second = await store.planSnapshot('s');
    expect(second.pending(ProcessingStage.l1).single.source.versionId, 'f1:r1');
    expect(second.pending(ProcessingStage.l1).single.text, '重新识别。');
  });
}
