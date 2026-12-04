import 'dart:async';

import 'package:drift/drift.dart' show QueryRow, Variable;
import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_projection.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/domain/semantic_processing.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:flutter_test/flutter_test.dart';

/// 阅读投影：有效层、GAP 证据、折叠态与处理中/失败标记。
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

  AsrFinal finalEvent({int seq = 1, String? finalId, String text = '第一段。', int start = 0, int end = 1000}) =>
      AsrFinal(
        sessionId: 's',
        generation: 0,
        seq: seq,
        finalId: finalId ?? 's-final-$seq',
        text: text,
        finalizedAtUtcMs: 1000,
        captureStartedMonoNs: start * 1000000,
        captureEndedMonoNs: end * 1000000,
        capturedStartMs: start,
        capturedEndMs: end,
        chunkIds: <String>['s-chunk'],
        modelId: 'm',
        modelVersion: '1',
      );

  AsrGap gapEvent() => AsrGap(
        sessionId: 's',
        generation: 0,
        seq: 2,
        segmentId: 's:gap:1',
        finalizedAtUtcMs: 5000,
        captureStartedMonoNs: 1000000,
        captureEndedMonoNs: 2000000,
        capturedStartMs: 1000,
        capturedEndMs: 2000,
        gapReason: 'ASR_OVERLOAD',
        chunkIds: <String>['s-chunk'],
        modelId: 'm',
        modelVersion: '1',
        lagMs: 16000,
      );

  Future<bool> commitL1(String segmentId, String text) async {
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    final SemanticBatch batch = SemanticBatch(
      sessionId: 's',
      layer: ProcessingStage.l1,
      inputs: inputs,
      model: 'm',
      promptVersion: 'p',
      idempotencyKey: 'l1-$segmentId',
      userInitiated: false,
      endpointIdentity: 'https://api.example.com',
    );
    await store.enqueue(batch);
    final SemanticBatch claimed = (await store.claimNext())!;
    return store.commit(
      claimed,
      <SemanticOutput>[
        for (final SemanticInput input in inputs)
          SemanticOutput(segmentId: input.segmentId, text: input.segmentId == segmentId ? text : input.text),
      ],
    );
  }

  test('GAP 保持字面证据，重识别后可见文字换成新内容', () async {
    await transcript.append(gapEvent());
    List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.isGap, isTrue);
    expect(views.single.l0Text, '...');
    expect(views.single.visibleText, '...');
    expect(views.single.visibleLayer, SemanticLayer.l0);

    await transcript.saveRecognition(
      segmentId: 's:gap:1',
      text: '缺口识别文字',
      modelId: 'm',
      modelVersion: '1',
      start: 1000,
      end: 2000,
      createdAt: 6000,
    );
    views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.l0Text, '...', reason: '原 GAP 证据不变');
    expect(views.single.effectiveL0Text, '缺口识别文字');
    expect(views.single.visibleText, '缺口识别文字');
    expect(views.single.visibleLayer, SemanticLayer.l0);
    expect(views.single.l1Text, isNull);
    expect(views.single.pendingProcessing, isFalse);
  });

  test('重识别保留原始 FINAL 证据并切换可见 L0', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '原始识别。'));

    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 500,
    );

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.l0Text, '原始识别。', reason: 'l0Text 是不可变原始证据');
    expect(views.single.effectiveL0Text, '重新识别。');
    expect(views.single.visibleText, '重新识别。');
    expect(views.single.visibleLayer, SemanticLayer.l0);
    expect(views.single.l1Text, isNull);

    final List<QueryRow> versions = await database.customSelect(
      'SELECT id, text FROM versions WHERE segment_id = ? ORDER BY rowid',
      variables: [Variable<String>('f1')],
    ).get();
    expect(versions.map((QueryRow row) => row.read<String>('id')), <String>['f1:l0', 'f1:r1']);
    expect(versions.map((QueryRow row) => row.read<String>('text')), <String>['原始识别。', '重新识别。']);
  });

  test('人工 L1 在重识别提交新 L0 后保持默认并优先展示', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '原始识别。'));
    expect(await commitL1('f1', '人工智能校订。'), isTrue);
    await store.editUserText('f1', '人工校订。');

    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 9000,
    );

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.l0Text, '原始识别。');
    expect(views.single.visibleLayer, SemanticLayer.l1);
    expect(views.single.visibleText, '人工校订。');
    expect(views.single.l1Text, '人工校订。');
    expect(views.single.l1Text, isNot('重新识别。'));

    final QueryRow segment = await database.customSelect(
      'SELECT default_version_id FROM segments WHERE id = ?',
      variables: [Variable<String>('f1')],
    ).getSingle();
    expect(segment.read<String>('default_version_id'), 'f1:u1',
        reason: '新 L0 不得覆盖人工默认指针');
    expect(await store.pending('s', ProcessingStage.l1), isEmpty);
  });

  test('删除人工 L1 后回退到最新重识别 L0', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '原始识别。'));
    await store.editUserText('f1', '人工校订。');
    // 墙钟倒拨：重识别时间戳早于原证据，仍按写入顺序成为最新 L0。
    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 500,
    );

    final QueryRow before = await database.customSelect(
      'SELECT default_version_id FROM segments WHERE id = ?',
      variables: [Variable<String>('f1')],
    ).getSingle();
    expect(before.read<String>('default_version_id'), 'f1:u1',
        reason: '新 L0 不覆盖人工默认指针');

    await store.deleteUserText('f1');

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.l0Text, '原始识别。');
    expect(views.single.l1Text, isNull);
    expect(views.single.visibleLayer, SemanticLayer.l0);
    expect(views.single.visibleText, '重新识别。',
        reason: '删除人工 L1 后应优先读最新有效 L0，而不是回退到旧默认版本');
  });

  test('重识别版本顺序不依赖墙钟，而是写入顺序', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1', text: '原始识别。'));
    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '第一次重识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 1000,
    );
    // 墙钟倒拨：后写入的版本时间戳更早，仍应是当前有效 L0。
    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '第二次重识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 1,
    );

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleText, '第二次重识别。');
    expect(views.single.l0Text, '原始识别。');
  });

  test('排队任务显示处理中，失败显示失败且不假装有结果', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final List<SemanticInput> inputs = await store.pending('s', ProcessingStage.l1);
    final SemanticBatch batch = SemanticBatch(
      sessionId: 's',
      layer: ProcessingStage.l1,
      inputs: inputs,
      model: 'm',
      promptVersion: 'p',
      idempotencyKey: 'pending-task',
      userInitiated: false,
      endpointIdentity: 'https://api.example.com',
    );
    await store.enqueue(batch);
    List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.pendingProcessing, isTrue);
    expect(views.single.processingFailed, isFalse);

    final SemanticBatch claimed = (await store.claimNext())!;
    await store.fail(claimed, 'TIMEOUT');
    views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.pendingProcessing, isFalse);
    expect(views.single.processingFailed, isTrue);
    expect(views.single.visibleLayer, SemanticLayer.l0, reason: '失败不得伪造结果');
    expect(views.single.l1Text, isNull);
  });

  test('人工 L1 优先于同段 AI 产物', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    expect(await commitL1('f1', '人工智能校订。'), isTrue);
    await store.editUserText('f1', '人工校订。');

    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l1);
    expect(views.single.visibleText, '人工校订。');
    expect(views.single.l1Text, '人工校订。');
  });

  test('重识别后旧 L1 产物失效并重新待处理', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    expect(await commitL1('f1', '人工智能校订。'), isTrue);
    expect(await store.pending('s', ProcessingStage.l1), isEmpty);

    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '重新识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: 9000,
    );
    final QueryRow artifact = await database.customSelect(
      "SELECT state FROM artifacts WHERE layer = 1",
    ).getSingle();
    expect(artifact.read<String>('state'), 'STALE', reason: '重识别必须沿来源依赖失效产物');
    final List<SemanticInput> pending = await store.pending('s', ProcessingStage.l1);
    expect(pending.single.text, '重新识别。');
    final List<SegmentView> views = await transcript.watchSemanticSegments('s').first;
    expect(views.single.visibleLayer, SemanticLayer.l0);
    expect(views.single.visibleText, '重新识别。');
  });

  test('watchSemanticSegments 在后续提交后重新投影', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    final List<List<SegmentView>> frames = <List<SegmentView>>[];
    final Completer<void> ready = Completer<void>();
    final Completer<void> updated = Completer<void>();
    final StreamSubscription<List<SegmentView>> subscription =
        transcript.watchSemanticSegments('s').listen((List<SegmentView> frame) {
      frames.add(frame);
      if (frames.length == 1 && !ready.isCompleted) ready.complete();
      if (frames.length >= 2 && !updated.isCompleted) updated.complete();
    });
    await ready.future;
    expect(frames.last.single.l1Text, isNull);

    await commitL1('f1', '校订文字。');
    await updated.future;
    await subscription.cancel();
    expect(frames.last.single.visibleLayer, SemanticLayer.l1);
    expect(frames.last.single.visibleText, '校订文字。');
  });

  test('预建索引与全表扫描的段视图逐字段一致', () async {
    final SemanticProjection projection = SemanticProjection(database);
    Future<void> runStage(
      ProcessingStage stage,
      String key, {
      bool commit = true,
      bool fail = false,
    }) async {
      final List<SemanticInput> inputs = await store.pending('s', stage);
      expect(inputs, isNotEmpty, reason: '阶段 $key 应有待处理输入');
      await store.enqueue(SemanticBatch(
        sessionId: 's',
        layer: stage,
        inputs: inputs,
        model: 'm',
        promptVersion: 'p',
        idempotencyKey: key,
        userInitiated: false,
        endpointIdentity: 'https://api.example.com',
      ));
      final SemanticBatch claimed = (await store.claimNext())!;
      if (fail) {
        await store.fail(claimed, 'TIMEOUT');
      } else if (commit) {
        await store.commit(
          claimed,
          <SemanticOutput>[
            for (int index = 0; index < inputs.length; index++)
              SemanticOutput(
                segmentId: inputs[index].segmentId,
                text: '${stage.name}:${inputs[index].text}',
                citations: stage == ProcessingStage.l1
                    ? const <SemanticCitation>[]
                    : <SemanticCitation>[
                        SemanticCitation(sourceIndex: index, start: 0, end: 1),
                      ],
              ),
          ],
        );
      }
    }

    for (int index = 1; index <= 4; index++) {
      await transcript.append(
        finalEvent(seq: index, finalId: 'f$index', text: '第$index段。', start: index * 1000, end: index * 1000 + 900),
      );
    }
    await runStage(ProcessingStage.l1, 'l1-batch');
    await runStage(ProcessingStage.l2, 'l2-batch');

    // f1 重识别后 L1/L2 失效：新 L1 提交，L2 重新排队并停在处理中。
    await transcript.saveRecognition(
      segmentId: 'f1',
      text: '第一段重识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 900,
      createdAt: 2000,
    );
    await runStage(ProcessingStage.l1, 'l1-refix');
    await runStage(ProcessingStage.l2, 'l2-refix', commit: false);

    // f3 的 L1 任务失败，f4 的任务排队未领取。
    await transcript.saveRecognition(
      segmentId: 'f3',
      text: '第三段重识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 3000,
      end: 3900,
      createdAt: 3000,
    );
    await runStage(ProcessingStage.l1, 'l1-fail', fail: true);
    await transcript.saveRecognition(
      segmentId: 'f4',
      text: '第四段重识别。',
      modelId: 'm',
      modelVersion: '1',
      start: 4000,
      end: 4900,
      createdAt: 4000,
    );
    final List<SemanticInput> queued = await store.pending('s', ProcessingStage.l1);
    await store.enqueue(SemanticBatch(
      sessionId: 's',
      layer: ProcessingStage.l1,
      inputs: queued,
      model: 'm',
      promptVersion: 'p',
      idempotencyKey: 'l1-queued',
      userInitiated: false,
      endpointIdentity: 'https://api.example.com',
    ));

    final SemanticSnapshot snapshot = await projection.load('s');
    expect(snapshot.chains.length, 4);
    expect(snapshot.artifacts.length, greaterThan(snapshot.chains.length), reason: '同一段同层有多份产物');

    // 按规格定义在测试侧独立建索引：产物按段+层、任务按输入覆盖段，保持原序。
    final Map<String, Map<int, List<SemanticArtifactRecord>>> artifactsIndex =
        <String, Map<int, List<SemanticArtifactRecord>>>{};
    for (final SemanticArtifactRecord artifact in snapshot.artifacts) {
      final String? segmentId = artifact.segmentId;
      if (segmentId == null) continue;
      final Map<int, List<SemanticArtifactRecord>> byLayer =
          artifactsIndex[segmentId] ??= <int, List<SemanticArtifactRecord>>{};
      (byLayer[artifact.layer] ??= <SemanticArtifactRecord>[]).add(artifact);
    }
    final Map<String, List<SemanticJobRecord>> jobsIndex = <String, List<SemanticJobRecord>>{};
    for (final SemanticJobRecord job in snapshot.jobs) {
      final Set<String> covered = <String>{};
      for (final SemanticInput input in job.inputs) {
        if (!covered.add(input.segmentId)) continue;
        (jobsIndex[input.segmentId] ??= <SemanticJobRecord>[]).add(job);
      }
    }

    final List<SegmentView> plain = projection.segmentViews(snapshot);
    final List<SegmentView> indexed = projection.segmentViews(
      snapshot,
      artifactsIndex: artifactsIndex,
      jobsIndex: jobsIndex,
    );

    expect(indexed.length, plain.length);
    for (int index = 0; index < plain.length; index++) {
      final SegmentView left = indexed[index];
      final SegmentView right = plain[index];
      expect(left.segment.id, right.segment.id);
      expect(left.segment.ordinal, right.segment.ordinal);
      expect(left.l0Text, right.l0Text);
      expect(left.l1Text, right.l1Text);
      expect(left.l2Text, right.l2Text);
      expect(left.l3Text, right.l3Text);
      expect(left.visibleText, right.visibleText);
      expect(left.visibleLayer, right.visibleLayer);
      expect(left.isFolded, right.isFolded);
      expect(left.manualExpanded, right.manualExpanded);
      expect(left.pendingProcessing, right.pendingProcessing);
      expect(left.processingFailed, right.processingFailed);
    }

    // 样本确实覆盖处理中、失败与折叠态，回归才有意义。
    expect(plain.where((SegmentView view) => view.pendingProcessing), isNotEmpty);
    expect(plain.where((SegmentView view) => view.processingFailed), isNotEmpty);
    expect(plain.where((SegmentView view) => view.isFolded), isNotEmpty);
  });
}