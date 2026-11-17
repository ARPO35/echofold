import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:flutter_test/flutter_test.dart';

AsrFinal finalEvent({String session = 's', int seq = 1}) => AsrFinal(sessionId: session,
  generation: 0, seq: seq, finalId: '$session-final', text: '原始文字', finalizedAtUtcMs: 1,
  captureStartedMonoNs: 0, captureEndedMonoNs: 1000000000, capturedStartMs: 0,
  capturedEndMs: 1000, chunkIds: ['$session-chunk'], modelId: 'sensevoice', modelVersion: '1');
AsrSpeaker speaker({String session = 's', int seq = 2, int revision = 1,
  int start = 0, int end = 1000, String id = 'speaker-1'}) => AsrSpeaker(sessionId: session,
  generation: 0, seq: seq, capturedStartMs: start, capturedEndMs: end,
  status: 'CONFIRMED', speakerId: id, revision: revision, modelId: 'eres2net', modelVersion: '1');

Future<void> deliver(StreamController<Object?> source, TranscriptController controller, AsrEvent event) async {
  source.add(event.toJson());
  await Future<void>.delayed(Duration.zero);
  await controller.settled;
}

void main() {
  test('恢复中的旧姓名不能覆盖新人工选择', () async {
    final database = EchoDatabase.inMemory();
    final store = TranscriptStore(database);
    await store.append(finalEvent());
    await store.append(speaker());
    await store.editSpeaker('s', 'speaker-1', 'NAME', '旧姓名');
    final source = StreamController<Object?>();
    final controller = TranscriptController(bridge: AsrEventBridge(eventStream: source.stream), store: store)..setSession('s');
    source.add(speaker(seq: 9, revision: 9).toJson());
    await Future<void>.delayed(Duration.zero);
    await controller.renameSpeaker('speaker-1', '新姓名');
    await controller.settled;
    expect(controller.speakers['speaker-1'], '新姓名');
    controller.dispose();
    await source.close();
    await database.close();
  });

  test('speaker先到/乱序修订、多标签、人工优先、重建恢复和会话隔离', () async {
    final database = EchoDatabase.inMemory();
    final store = TranscriptStore(database);
    final source = StreamController<Object?>();
    var controller = TranscriptController(bridge: AsrEventBridge(eventStream: source.stream), store: store)..setSession('s');
    await controller.settled;
    await deliver(source, controller, speaker(seq: 5, start: 0, end: 500));
    await deliver(source, controller, speaker(seq: 4, revision: 2, start: 500, id: 'speaker-2'));
    await deliver(source, controller, finalEvent());
    expect(controller.transcript.segments.single.speakerIds.toSet(), {'speaker-1', 'speaker-2'});
    await controller.renameSpeaker('speaker-1', '老师');
    await controller.renameSpeaker('speaker-1', '讲者甲');
    await controller.assignSpeaker('s-final', 'speaker-1');
    await deliver(source, controller, speaker(seq: 7, revision: 9, id: 'speaker-2'));
    expect(controller.transcript.segments.single.speakerLabels, ['讲者甲']);
    controller.setSession('s'); // 暂停/继续不得清除同会话身份。
    expect(controller.transcript.segments.single.speakerManual, isTrue);
    controller.dispose();
    await source.close();
    final restoredSource = StreamController<Object?>();
    controller = TranscriptController(bridge: AsrEventBridge(eventStream: restoredSource.stream), store: store)..setSession('s');
    await controller.settled;
    expect(controller.transcript.segments.single.l0Text, '原始文字');
    expect(controller.transcript.segments.single.speakerLabels, ['讲者甲']);
    await controller.assignSpeaker('s-final', '__OVERLAP__');
    expect(controller.transcript.segments.single.speakerLabels, ['重叠']);
    final revisions = await store.edits('s');
    expect(revisions.last.readNullable<int>('parent_id'), isNotNull);
    expect(await store.speakerSource('s', 's-final', 'ASSIGN'), isNotNull);
    controller.setSession('new');
    await controller.settled;
    expect(controller.speakers, isEmpty);
    expect(controller.transcript.segments, isEmpty);
    controller.setSession('s');
    controller.setSession('new');
    await controller.settled;
    expect(controller.transcript.segments, isEmpty);
    controller.dispose();
    await restoredSource.close();
    await database.close();
  });

  test('重识别保存新版本，失败保留默认，L0不变', () async {
    final database = EchoDatabase.inMemory();
    final store = TranscriptStore(database);
    final source = StreamController<Object?>();
    var fail = false;
    final controller = TranscriptController(bridge: AsrEventBridge(eventStream: source.stream), store: store,
      recognize: (request) async {
        if (fail) throw StateError('缺失音频');
        return {'text': '新识别文字', 'modelId': 'sensevoice', 'modelVersion': '1',
          'createdAtUtcMs': 2, 'capturedStartMs': 0, 'capturedEndMs': 1000};
      })..setSession('s');
    await controller.settled;
    await deliver(source, controller, finalEvent());
    await controller.rerecognizeSegment('s-final');
    expect(controller.transcript.segments.single.visibleText, '新识别文字');
    expect(controller.transcript.segments.single.l0Text, '原始文字');
    fail = true;
    await controller.rerecognizeSegment('s-final');
    expect(controller.transcript.segments.single.visibleText, '新识别文字');
    expect(controller.transcript.segments.single.rerecognitionFailure, isNotNull);
    expect((await database.select(database.versions).get()).length, 2);
    controller.dispose();
    await source.close();
    await database.close();
  });

  test('v1迁移保留旧L0且可恢复没有事件日志的历史段', () async {
    final directory = await Directory.systemTemp.createTemp('echo-migration-');
    final file = File('${directory.path}/echo.sqlite');
    var database = EchoDatabase(NativeDatabase(file));
    await TranscriptStore(database).append(finalEvent());
    // 还原 v1 真实表集合与 user_version，再由生产迁移路径打开。
    await database.customStatement('DROP TABLE transcript_events');
    await database.customStatement('DROP TABLE speaker_edits');
    await database.customStatement('PRAGMA user_version = 1');
    await database.close();
    database = EchoDatabase(NativeDatabase(file));
    final controller = TranscriptController(bridge: AsrEventBridge(eventStream: const Stream.empty()),
      store: TranscriptStore(database))..setSession('s');
    await controller.settled;
    expect(controller.transcript.failure, isNull);
    expect(controller.transcript.segments.single.l0Text, '原始文字');
    expect((await database.select(database.finalSources).get()).single.text$, '原始文字');
    controller.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });
}
