import 'dart:async';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_harness.dart';
import 'fake_recording_platform.dart';

Future<void> _settle() async {
  for (int i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

AsrFinal _oldFinal({
  required String session,
  required int seq,
  String? id,
  int start = 0,
  int end = 1000,
  String text = '旧证据',
}) => AsrFinal(
  sessionId: session,
  generation: 0,
  seq: seq,
  finalId: id ?? '$session:final:$seq',
  text: text,
  finalizedAtUtcMs: 1,
  captureStartedMonoNs: 0,
  captureEndedMonoNs: 1000000000,
  capturedStartMs: start,
  capturedEndMs: end,
  chunkIds: <String>['$session-0'],
  modelId: 'sensevoice',
  modelVersion: '1',
);

void main() {
  late EchoDatabase database;
  late FakeRecordingPlatform platform;
  late RecordingController recording;
  late FakeSemanticProcessing processing;
  late FakeCatalogPort catalog;
  late LlmSettings settings;
  late RecordingAppController app;

  setUp(() async {
    database = EchoDatabase.inMemory();
    platform = FakeRecordingPlatform();
    recording = RecordingController(platform: platform);
    processing = FakeSemanticProcessing();
    catalog = FakeCatalogPort()
      ..catalog = <RecordingCatalogEntry>[
        catalogEntry(sessionId: 's1'),
        catalogEntry(sessionId: 's2'),
      ];
    settings = LlmSettings(database, InMemorySecretStore());
    app = buildTestAppController(
      database: database,
      recording: recording,
      processing: processing,
      catalog: catalog,
      settings: settings,
      ownsSettings: false,
      transcript: TranscriptController(
        bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
        store: TranscriptStore(database),
        onOverload: processing.setAsrOverloaded,
      ),
    );
    await app.initialize();
  });

  tearDown(() async {
    await app.disposeController();
    settings.dispose();
    recording.dispose();
    await platform.dispose();
    await database.close();
  });

  test('打开已保存录音进入同一 ID 的可续录暂停并沿用 ASR 尾部序号', () async {
    final TranscriptStore store = TranscriptStore(database);
    await store.append(_oldFinal(session: 's1', seq: 5, start: 0, end: 2000));
    platform.reopenedCapturedMs['s1'] = 60000;

    await app.openRecording('s1');
    await _settle();

    expect(platform.reopened, hasLength(1));
    expect(platform.reopened.single.sessionId, 's1');
    expect(platform.reopened.single.asrStartSeq, 6);
    expect(platform.starts, 0);
    expect(app.recording.sessionId, 's1');
    expect(app.recording.state, SessionState.paused);
    expect(app.recording.elapsedMs, 60000);
    expect(app.selectedSessionId, 's1');
    expect(app.transcript.segments.single.segment.id, 's1:final:5');
    expect(app.transcript.segments.single.visibleText, '旧证据');
    expect(app.notice, isNull);

    await app.toggleRecording();
    await _settle();
    expect(platform.commands, <String>['RESUME']);
    expect(app.recording.sessionId, 's1');
    expect(app.recording.state, SessionState.recording);
  });

  test('从活动录音打开别的会话先保存并等待最后 ASR 交付再切换', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 5000);
    await _settle();

    await app.openRecording('s2');
    await _settle();

    expect(platform.commands, <String>['STOP']);
    expect(platform.flushedAsr, <String>['session-1']);
    expect(platform.reopened.single.sessionId, 's2');
    expect(processing.flushes, hasLength(1));
    expect(processing.flushes.single.sessionId, 'session-1');
    expect(processing.flushes.single.throughCapturedMs, 5000);
    expect(app.recording.sessionId, 's2');
    expect(app.recording.state, SessionState.paused);
  });

  test('当前录音保存失败时打开别的会话不切换也不重开', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 5000);
    await _settle();
    platform.sealFails = true;

    await app.openRecording('s2');
    await _settle();

    expect(platform.commands, <String>['STOP']);
    expect(platform.reopened, isEmpty);
    expect(app.recording.sessionId, 'session-1');
    expect(app.recording.state, SessionState.failed);
    expect(app.notice, contains('保存当前录音失败'));
  });

  test('点击正在录制的自身先保存封存，再以同一 ID 打开为可续录暂停', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 3000);
    await _settle();

    await app.openRecording('session-1');
    await _settle();

    expect(platform.commands, <String>['STOP']);
    expect(platform.reopened.single.sessionId, 'session-1');
    expect(app.recording.sessionId, 'session-1');
    expect(app.recording.state, SessionState.paused);
  });

  test('已打开为暂停时点自己不重复保存或重开', () async {
    platform.reopenedCapturedMs['s1'] = 2000;
    await app.openRecording('s1');
    await _settle();

    await app.openRecording('s1');
    await _settle();

    expect(platform.commands, isEmpty);
    expect(platform.reopened, hasLength(1));
    expect(app.recording.sessionId, 's1');
    expect(app.recording.state, SessionState.paused);
  });

  test('第一段保存后同 ID 重开、续录第二段再打开仍保留两段与递增序号', () async {
    final TranscriptStore store = TranscriptStore(database);
    await store.append(_oldFinal(session: 'session-1', seq: 5, start: 0, end: 2000, text: '第一段旧证据'));
    platform.reopenedCapturedMs['session-1'] = 5000;

    // 第一段：开始、录制、从列表打开自己 -> 保存并同 ID 进入暂停。
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 5000);
    await _settle();
    await app.openRecording('session-1');
    await _settle();
    expect(platform.reopened.single.sessionId, 'session-1');
    expect(platform.reopened.single.asrStartSeq, 6);
    expect(app.recording.state, SessionState.paused);
    expect(app.recording.elapsedMs, 5000);

    // 第二段：续录并追加一条新 ASR 证据，然后再从列表打开同一 ID。
    await app.toggleRecording();
    await _settle();
    expect(app.recording.state, SessionState.recording);
    platform.publish('RECORDING', capturedMs: 8000);
    await store.append(_oldFinal(session: 'session-1', seq: 6, start: 5000, end: 8000, text: '第二段新证据'));
    platform.reopenedCapturedMs['session-1'] = 8000;
    await _settle();

    await app.openRecording('session-1');
    await _settle();

    expect(platform.reopened, hasLength(2));
    expect(platform.reopened.every((({String sessionId, int asrStartSeq}) r) => r.sessionId == 'session-1'), isTrue);
    expect(platform.reopened.last.asrStartSeq, 7);
    expect(app.recording.sessionId, 'session-1');
    expect(app.recording.state, SessionState.paused);
    expect(app.recording.elapsedMs, 8000);
    expect(app.transcript.segments.map((SegmentView s) => s.visibleText).toList(),
        <String>['第一段旧证据', '第二段新证据']);
  });

  test('快速连续打开只让最后一次生效，不把旧异步结果串进新会话', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 1000);
    await _settle();
    platform.reopenGate = Completer<void>();

    final Future<void> first = app.openRecording('s1');
    final Future<void> second = app.openRecording('s2');
    await _settle();
    platform.reopenGate!.complete();
    platform.reopenGate = null;
    await first;
    await second;
    await _settle();

    expect(platform.reopened.last.sessionId, 's2');
    expect(app.recording.sessionId, 's2');
    expect(app.recording.state, SessionState.paused);
    expect(app.selectedSessionId, 's2');
  });

  test('空 sessionId 不改状态也不调用原生', () async {
    await app.openRecording('');
    await _settle();
    expect(platform.reopened, isEmpty);
    expect(platform.commands, isEmpty);
    expect(app.recording.state, SessionState.idle);
  });
}
