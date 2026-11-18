import 'dart:async';

import 'package:drift/drift.dart' show QueryRow;
import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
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
    expect(views.single.visibleText, '缺口识别文字');
    expect(views.single.pendingProcessing, isFalse);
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

  test('标题首次展示标记只由数据库 CAS 消费一次', () async {
    await transcript.append(finalEvent(seq: 1, finalId: 'f1'));
    expect(await commitL1('f1', '甲。'), isTrue);
    final List<SemanticInput> titleInputs = await store.pending('s', ProcessingStage.title);
    final SemanticBatch batch = SemanticBatch(
      sessionId: 's',
      layer: ProcessingStage.title,
      inputs: titleInputs,
      model: 'm',
      promptVersion: 'p',
      idempotencyKey: 'title-1',
      userInitiated: false,
      endpointIdentity: 'https://api.example.com',
    );
    await store.enqueue(batch);
    final SemanticBatch claimed = (await store.claimNext())!;
    expect(
      await store.commit(
        claimed,
        <SemanticOutput>[
          SemanticOutput(
            segmentId: 's',
            text: '标题',
            citations: const <SemanticCitation>[SemanticCitation(sourceIndex: 0, start: 0, end: 1)],
          ),
        ],
      ),
      isTrue,
    );

    final List<TitleRow> titles = await transcript.watchTitles().first;
    expect(titles.single.latestTitle, '标题');
    expect(titles.single.pendingFirstReveal, isTrue);
    await transcript.markTitleRevealed(sessionId: 's', versionId: titles.single.latestVersionId!);
    await transcript.markTitleRevealed(sessionId: 's', versionId: titles.single.latestVersionId!);
    final List<TitleRow> after = await transcript.watchTitles().first;
    expect(after.single.pendingFirstReveal, isFalse);
    expect(after.single.revealedAtUtc, isNotNull);
  });
}