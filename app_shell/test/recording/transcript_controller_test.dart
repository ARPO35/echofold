import 'dart:async';
import 'package:echofold_app/app/app_contract.dart';

import 'package:drift/drift.dart' show QueryRow, Variable;
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _partial(String session, int seq, String text) => <String, Object?>{
      'eventId': '$session:0:partial:$seq',
      'kind': 'partial',
      'sessionId': session,
      'generation': 0,
      'seq': seq,
      'text': text,
      'startMs': 0,
      'endMs': 480,
      'modelId': 'model',
      'modelVersion': '1',
    };

Map<String, Object?> _final(String session, int seq, String text) => <String, Object?>{
      'eventId': '$session:0:final:$seq',
      'kind': 'final',
      'sessionId': session,
      'generation': 0,
      'seq': seq,
      'finalId': 'final-$session-$seq',
      'text': text,
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 1000000000,
      'captureEndedMonoNs': 2000000000,
      'capturedStartMs': 0,
      'capturedEndMs': 1000,
      'chunkIds': <String>['chunk-$seq'],
      'modelId': 'model',
      'modelVersion': '1',
    };

Map<String, Object?> _health(String session, int seq, int lag) => <String, Object?>{
      'eventId': '$session:0:health:$seq',
      'kind': 'health',
      'sessionId': session,
      'generation': 0,
      'seq': seq,
      'rtf': 0.5,
      'oldestUnprocessedAgeMs': lag,
      'threadCount': 1,
      'memoryBytes': 0,
      'skipCount': 0,
      'queue': <String, Object?>{
        'capacity': 16,
        'depth': 0,
        'highWatermark': 0,
        'oldestEnqueuedMonoNs': null,
        'newestEnqueuedMonoNs': 0,
        'rejectedCount': 0,
        'blocked': false,
      },
      'errorCode': null,
      'errorMessage': null,
    };

void main() {
  test('partial 被替换，final 固化且清除 partial，health 更新落后', () async {
    final StreamController<Object?> source = StreamController<Object?>();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
    final TranscriptController transcript = TranscriptController(bridge: bridge)
      ..setSession('s1');

    source.add(_partial('s1', 1, '真实临时文字'));
    await Future<void>.delayed(Duration.zero);
    expect(transcript.transcript.livePartialText, '真实临时文字');

    source.add(_partial('s1', 2, '更新临时文字'));
    source.add(_final('s1', 3, '真实最终文字'));
    source.add(_health('s1', 4, 16000));
    await Future<void>.delayed(Duration.zero);
    expect(transcript.transcript.livePartialText, isNull);
    expect(transcript.transcript.segments.single.visibleText, '真实最终文字');
    expect(transcript.transcript.asrLagMs, 16000);

    transcript.dispose();
    await bridge.dispose();
    await source.close();
  });

  test('会话切换清空已有文字并忽略旧会话事件', () async {
    final StreamController<Object?> source = StreamController<Object?>();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
    final TranscriptController transcript = TranscriptController(bridge: bridge)
      ..setSession('s1');
    source.add(_final('s1', 1, '旧会话文字'));
    await Future<void>.delayed(Duration.zero);

    transcript.setSession('s2');
    source.add(_final('s1', 2, '迟到旧文字'));
    source.add(_partial('s2', 1, '新会话临时文字'));
    await Future<void>.delayed(Duration.zero);

    expect(transcript.transcript.sessionId, 's2');
    expect(transcript.transcript.segments, isEmpty);
    expect(transcript.transcript.livePartialText, '新会话临时文字');
    expect(transcript.transcript.asrLagMs, 0);

    transcript.dispose();
    await bridge.dispose();
    await source.close();
  });

  test('无匹配会话事件时保持空 transcript，不制造文字或 GAP', () async {
    final StreamController<Object?> source = StreamController<Object?>();
    final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
    final TranscriptController transcript = TranscriptController(bridge: bridge)
      ..setSession('s1');
    source.add(_partial('other', 1, '不应出现'));
    await Future<void>.delayed(Duration.zero);

    expect(transcript.transcript.segments, isEmpty);
    expect(transcript.transcript.livePartialText, isNull);

    transcript.dispose();
    await bridge.dispose();
    await source.close();
  });

  test('GAP保留区间且换会话重置高世代门控', () async {
    final source = StreamController<Object?>();
    final bridge = AsrEventBridge(eventStream: source.stream);
    final controller = TranscriptController(bridge: bridge)..setSession('s1');
    source.add(<String, Object?>{
      'eventId': 's1:4:gap:1', 'kind': 'gap', 'sessionId': 's1',
      'generation': 4, 'seq': 1, 'segmentId': 'gap-1',
      'finalizedAtUtcMs': 1000, 'captureStartedMonoNs': 1,
      'captureEndedMonoNs': 2, 'capturedStartMs': 0, 'capturedEndMs': 480,
      'gapReason': 'ASR_OVERLOAD', 'chunkIds': <String>['chunk'],
      'modelId': 'model', 'modelVersion': '1', 'lagMs': 16000,
    });
    await Future<void>.delayed(Duration.zero);
    expect(controller.transcript.segments.single.visibleText, '...');
    expect(controller.transcript.segments.single.segment.capturedEndMs, 480);
    controller.setSession('s2');
    source.add(_partial('s2', 1, '新会话'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.transcript.segments, isEmpty);
    expect(controller.transcript.livePartialText, '新会话');
    controller.dispose();
    await source.close();
  });

  test('健康事件先到时不丢弃迟到最终证据', () async {
    final source = StreamController<Object?>();
    final bridge = AsrEventBridge(eventStream: source.stream);
    final controller = TranscriptController(bridge: bridge)..setSession('s1');
    source.add(_health('s1', 3, 0));
    source.add(_final('s1', 2, '迟到但已提交的文字'));
    source.add(_final('s1', 2, '迟到但已提交的文字'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.transcript.segments.single.visibleText, '迟到但已提交的文字');
    controller.dispose();
    await source.close();
  });

  group('持久投影', () {
    late EchoDatabase database;
    late TranscriptStore store;
    late SemanticStore semantic;

    setUp(() {
      database = EchoDatabase.inMemory();
      store = TranscriptStore(database);
      semantic = SemanticStore(database);
    });

    tearDown(() => database.close());

    Future<void> pumpEvents() => Future<void>.delayed(Duration.zero);

    test('人工校订、重识别后重新选择会话仍保留人工 L1 与原始证据', () async {
      final StreamController<Object?> source = StreamController<Object?>();
      final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
      final TranscriptController controller = TranscriptController(
        bridge: bridge,
        store: store,
        recognize: (Map<String, Object?> request) async => <String, Object?>{
          'text': '重识别文字。',
          'modelId': 'model',
          'modelVersion': '1',
          'capturedStartMs': 0,
          'capturedEndMs': 1000,
          'createdAtUtcMs': 5000,
        },
      )..setSession('s1');
      addTearDown(controller.dispose);
      addTearDown(bridge.dispose);
      addTearDown(source.close);

      source.add(_final('s1', 1, '原始文字。'));
      await pumpEvents();
      await controller.settled;
      expect(controller.transcript.segments.single.visibleText, '原始文字。');

      await semantic.editUserText('final-s1-1', '人工校订。');
      await controller.settled;
      expect(controller.transcript.segments.single.visibleLayer, SemanticLayer.l1);
      expect(controller.transcript.segments.single.visibleText, '人工校订。');

      await controller.rerecognizeSegment('final-s1-1');
      SegmentView view = controller.transcript.segments.single;
      expect(view.l0Text, '原始文字。');
      expect(view.l1Text, '人工校订。');
      expect(view.visibleLayer, SemanticLayer.l1);
      expect(view.visibleText, '人工校订。');

      controller.setSession('s2');
      controller.setSession('s1');
      await controller.settled;
      view = controller.transcript.segments.single;
      expect(view.l0Text, '原始文字。');
      expect(view.l1Text, '人工校订。');
      expect(view.visibleLayer, SemanticLayer.l1);
      expect(view.visibleText, '人工校订。');

      final List<QueryRow> versions = await database.customSelect(
        'SELECT id, text FROM versions WHERE segment_id = ? ORDER BY rowid',
        variables: <Variable<Object>>[Variable<String>('final-s1-1')],
      ).get();
      expect(versions.first.read<String>('id'), 'final-s1-1:l0');
      expect(versions.map((QueryRow row) => row.read<String>('text')),
          containsAll(<String>['原始文字。', '人工校订。', '重识别文字。']),
          reason: '原证据、人工版本与重识别版本都必须保留');
      expect(await store.nextEventSeq('s1'), 2, reason: '续录序号仍从已存事件尾部继续');
      expect((await store.events('s1')).single, isA<AsrFinal>(),
          reason: '事件日志尾部仍保留原始 FINAL');
    });

    test('已有持久证据时可续录打开并在 settled 后直接读到', () async {
      await store.append(AsrEvent.fromJson(_final('s1', 5, '持久旧证据')));
      expect(await store.nextEventSeq('s1'), 6);

      final StreamController<Object?> source = StreamController<Object?>();
      final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
      final TranscriptController controller = TranscriptController(
        bridge: bridge,
        store: store,
      )..setSession('s1');
      addTearDown(controller.dispose);
      addTearDown(bridge.dispose);
      addTearDown(source.close);

      await controller.settled;
      expect(controller.transcript.segments.single.segment.id, 'final-s1-5');
      expect(controller.transcript.segments.single.visibleText, '持久旧证据');
      expect(controller.transcript.segments.single.l0Text, '持久旧证据');
      expect(await store.nextEventSeq('s1'), 6);
    });

    test('新证据在 settled 收起时已经写入且可读', () async {
      final StreamController<Object?> source = StreamController<Object?>();
      final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
      final TranscriptController controller = TranscriptController(
        bridge: bridge,
        store: store,
      )..setSession('s1');
      addTearDown(controller.dispose);
      addTearDown(bridge.dispose);
      addTearDown(source.close);

      source.add(_final('s1', 1, '刚刚提交。'));
      await pumpEvents();
      await controller.settled;
      expect(controller.transcript.segments.single.visibleText, '刚刚提交。');
      expect((await store.events('s1')).single, isA<AsrFinal>());
    });

    test('写失败留下 TRANSCRIPT_STORAGE，Health 健康事件不清除', () async {
      final StreamController<Object?> source = StreamController<Object?>();
      final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
      final TranscriptController controller = TranscriptController(
        bridge: bridge,
        store: store,
      )..setSession('s1');
      addTearDown(controller.dispose);
      addTearDown(bridge.dispose);
      addTearDown(source.close);
      await controller.settled;

      await database.customStatement('DROP TABLE transcript_events');
      source.add(_final('s1', 1, '无法写入。'));
      await pumpEvents();
      await controller.settled;
      expect(controller.persistenceFailure?.code, 'TRANSCRIPT_STORAGE');
      expect(controller.transcript.failure?.code, 'TRANSCRIPT_STORAGE');

      source.add(_health('s1', 2, 0));
      await pumpEvents();
      expect(controller.persistenceFailure?.code, 'TRANSCRIPT_STORAGE',
          reason: 'Health 不得清除持久写失败');
      expect(controller.transcript.failure?.code, 'TRANSCRIPT_STORAGE');
    });

    test('投影读回失败留下 TRANSCRIPT_PROJECTION，Health 不清除', () async {
      final StreamController<Object?> source = StreamController<Object?>();
      final AsrEventBridge bridge = AsrEventBridge(eventStream: source.stream);
      final TranscriptController controller = TranscriptController(
        bridge: bridge,
        store: store,
      )..setSession('s1');
      addTearDown(controller.dispose);
      addTearDown(bridge.dispose);
      addTearDown(source.close);
      await store.append(AsrEvent.fromJson(_final('s1', 1, '已有证据。')));
      await controller.settled;

      // 直接写入非法段类型，让投影在解析时失败，模拟读回故障。
      await database.customStatement(
        'INSERT INTO segments (id, session_id, ordinal, kind, source_final_ids, '
        "captured_start_ms, captured_end_ms, chunk_ids, gap_reason) "
        "VALUES ('bad', 's1', 9, 'BOGUS', '[]', 0, 0, '[]', NULL)",
      );
      database.notifySemanticChange();
      await controller.settled;
      expect(controller.persistenceFailure?.code, 'TRANSCRIPT_PROJECTION');
      expect(controller.transcript.failure?.code, 'TRANSCRIPT_PROJECTION');

      source.add(_health('s1', 2, 0));
      await pumpEvents();
      expect(controller.persistenceFailure?.code, 'TRANSCRIPT_PROJECTION',
          reason: 'Health 不得清除投影读回失败');
      expect(controller.transcript.failure?.code, 'TRANSCRIPT_PROJECTION');
    });
  });
}
