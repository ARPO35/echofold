import 'dart:async';
import 'package:echofold_app/app/app_contract.dart';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test_harness.dart';
import 'fake_recording_platform.dart';

Future<void> _settle() async {
  for (int i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

Map<String, Object?> _finalJson(String text, {int seq = 1}) => <String, Object?>{
      'eventId': 'session-1:0:final:$seq',
      'kind': 'final',
      'sessionId': 'session-1',
      'generation': 0,
      'seq': seq,
      'finalId': 'session-1:final:$seq',
      'text': text,
      'finalizedAtUtcMs': 1700000000000,
      'captureStartedMonoNs': 0,
      'captureEndedMonoNs': 5000000000,
      'capturedStartMs': 0,
      'capturedEndMs': 5000,
      'chunkIds': <String>['session-1-chunk'],
      'modelId': 'sensevoice',
      'modelVersion': '1',
    };

void main() {
  late EchoDatabase database;
  late FakeRecordingPlatform platform;
  late RecordingController recording;
  late FakeSemanticProcessing processing;
  late FakeCatalogPort catalog;
  late LlmSettings settings;
  late StreamController<Object?> events;
  late AsrEventBridge bridge;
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
    events = StreamController<Object?>.broadcast();
    bridge = AsrEventBridge(eventStream: events.stream);
    app = buildTestAppController(
      database: database,
      recording: recording,
      processing: processing,
      catalog: catalog,
      settings: settings,
      ownsSettings: false,
      transcript: TranscriptController(
        bridge: bridge,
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
    await events.close();
    await database.close();
  });

  test('STOP 后迟到 FINAL 与 drained=false 保留已封存音频、禁止绕过并原位重试', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 5000);
    await _settle();
    platform.reopenedCapturedMs['session-1'] = 5000;
    // 首次交接与三次独立操作尝试全部超时，最后一次点选会话重试成功。
    platform.drainResults.addAll(<bool>[false, false, false, false, true]);

    await app.openRecording('s2');
    await _settle();

    expect(platform.commands, <String>['STOP']);
    expect(platform.reopened, isEmpty, reason: '未交付尾部前不得打开别的会话');
    expect(app.recording.state, SessionState.idle, reason: '音频封存成功，不是失败态');
    expect(app.recording.failure, isNull);
    expect(app.selectedSessionId, 'session-1', reason: '保留旧阅读证据');
    expect(app.notice, contains('转写尚未确认'));
    expect(processing.flushes, hasLength(1));
    expect(processing.flushes.single.sessionId, 'session-1');
    expect(processing.flushes.single.throughCapturedMs, 5000);

    // 快照监听不能清空旧会话阅读上下文。
    platform.publish('IDLE', capturedMs: 5000);
    await _settle();
    expect(app.selectedSessionId, 'session-1');

    // STOP 之后到达的最后 FINAL 仍属于旧会话，必须被接收。
    events.add(_finalJson('会话尾部证据'));
    await _settle();
    expect(app.transcript.segments.map((SegmentView s) => s.visibleText),
        contains('会话尾部证据'));

    // 独立开始、选会话、清空会话都不能绕过未交付尾部。
    final int startsBefore = platform.starts;
    await app.startOnlyRecording();
    await _settle();
    expect(platform.starts, startsBefore);
    expect(app.selectedSessionId, 'session-1');

    await app.selectSession('s2');
    await _settle();
    expect(app.selectedSessionId, 'session-1');

    await app.createIdleSession();
    await _settle();
    expect(app.selectedSessionId, 'session-1');

    // 重复点选该会话是生产重试入口：成功后同一 ID 重开为可续录暂停。
    await app.openRecording('session-1');
    await _settle();

    expect(platform.reopened.single.sessionId, 'session-1');
    expect(platform.reopened.single.asrStartSeq, 2,
        reason: '迟到的尾部 FINAL 已持久化，续录序号必须接在它之后');
    expect(app.recording.state, SessionState.paused);
    expect(app.selectedSessionId, 'session-1');
    expect(processing.flushes.last.sessionId, 'session-1');
    expect(processing.flushes.last.throughCapturedMs, 5000);
  });

  test('暂停也等待原生排空并按本次水位冲刷，不留下待重试交接', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 3000);
    await _settle();

    await app.toggleRecording();
    await _settle();

    expect(platform.commands, <String>['PAUSE']);
    expect(platform.flushedAsr, <String>['session-1']);
    expect(processing.flushes.single.sessionId, 'session-1');
    expect(processing.flushes.single.throughCapturedMs, 3000);
    expect(app.recording.state, SessionState.paused);
    expect(app.notice, isNull);
  });

  test('暂停交接进行中再次 toggle 不得恢复或新开始', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 3000);
    await _settle();
    platform.flushGate = Completer<void>();

    final Future<void> pause = app.toggleRecording();
    await _settle();
    expect(app.recording.state, SessionState.paused);

    final int startsBefore = platform.starts;
    await app.toggleRecording();
    await _settle();
    expect(platform.commands, <String>['PAUSE'], reason: '交接中不得发 RESUME');
    expect(platform.starts, startsBefore);
    expect(app.notice, contains('正在确认'));

    platform.flushGate!.complete();
    platform.flushGate = null;
    await pause;
    await _settle();
    expect(app.recording.state, SessionState.paused);
    expect(platform.flushedAsr, <String>['session-1']);
  });

  test('封存失败不进入交接也不冲刷，保留失败现场', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 4000);
    await _settle();
    platform.sealFails = true;

    await app.stopRecording();
    await _settle();

    expect(platform.commands, <String>['STOP']);
    expect(platform.flushedAsr, isEmpty);
    expect(processing.flushes, isEmpty);
    expect(app.recording.state, SessionState.failed);
  });

  test('排空通道异常同样留下可见错误并允许重试', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 2000);
    await _settle();
    platform.reopenedCapturedMs['session-1'] = 2000;
    platform.flushError = StateError('通道断开');

    await app.stopRecording();
    await _settle();

    expect(app.recording.state, SessionState.idle);
    expect(app.recording.failure, isNull);
    expect(app.notice, contains('转写尚未确认'));

    platform.flushError = null;
    await app.openRecording('session-1');
    await _settle();
    expect(platform.reopened.single.sessionId, 'session-1');
  });

  test('持久写失败显示未完成，但不设阻塞交接也不阻断下一段媒体录音', () async {
    await database.customStatement('DROP TABLE transcript_events');
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 1500);
    await _settle();
    events.add(_finalJson('不能持久化的文字'));
    await _settle();

    await app.stopRecording();
    await _settle();

    expect(app.recording.state, SessionState.idle);
    expect(app.recording.failure, isNull, reason: '音频封存成功，不是失败态');
    expect(app.notice, contains('未能确认可读'));
    expect(processing.flushes.single.throughCapturedMs, 1500);

    // 持久失败只保留可见提示；下一次媒体录音必须仍可开始。
    final int startsBefore = platform.starts;
    await app.startOnlyRecording();
    await _settle();
    expect(platform.starts, startsBefore + 1);
  });
}
