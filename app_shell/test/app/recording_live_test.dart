import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/recording/recording_app_controller.dart';
import 'package:echofold_app/ui/recording/recording_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../recording/app_test_harness.dart';
import '../recording/fake_recording_platform.dart';

Future<void> _settle() async {
  for (int i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

void main() {
  late EchoDatabase database;
  late FakeRecordingPlatform platform;
  late RecordingController recording;
  late RecordingAppController app;
  late int globalNotices;
  late int liveNotices;

  setUp(() async {
    database = EchoDatabase.inMemory();
    platform = FakeRecordingPlatform();
    recording = RecordingController(platform: platform);
    app = buildTestAppController(database: database, recording: recording);
    await app.initialize();
    globalNotices = 0;
    liveNotices = 0;
    app.addListener(() => globalNotices++);
    app.recordingLive.addListener(() => liveNotices++);
  });

  tearDown(() async {
    await app.disposeController();
    recording.dispose();
    await platform.dispose();
    await database.close();
  });

  Future<void> reset() async {
    await _settle();
    globalNotices = 0;
    liveNotices = 0;
  }

  test('纯振幅批只通知 recordingLive，不触发全局重建', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 0);
    await reset();
    expect(app.recording.state, SessionState.recording);

    platform.amplitude(1000, 1000);
    platform.amplitude(2000, 2000);
    await _settle();

    expect(globalNotices, 0);
    expect(liveNotices, greaterThan(0));
    expect(app.recordingLive.value.amplitudes, isNotEmpty);
    expect(app.recording.amplitudes, hasLength(app.recordingLive.value.amplitudes.length));
  });

  test('相同 sequence 重复快照不重建，业务字段变化仍走全局通知', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 0);
    await reset();

    // 原生 100ms 重投同 sequence、同内容。
    platform.sessionEvents.add(Map<Object?, Object?>.from(platform.snapshot));
    await _settle();
    expect(globalNotices, 0);
    expect(liveNotices, 0);

    // 同 sequence 但业务字段 onlyRecording 变化：不能吞掉。
    platform.sessionEvents.add(<Object?, Object?>{
      ...platform.snapshot,
      'onlyRecording': false,
    });
    await _settle();
    expect(app.onlyRecording, isFalse);
    expect(globalNotices, 1);
    // onlyRecording 不在 RecordingUiState，胶囊内容未变，不重建。
    expect(liveNotices, 0);
  });

  test('同值新 sequence 快照不重建，时钟变化只通知 live', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 0);
    await reset();

    platform.publish('RECORDING', capturedMs: 0);
    await _settle();
    expect(globalNotices, 0);
    expect(liveNotices, 0);

    platform.publish('RECORDING', capturedMs: 2000);
    await _settle();
    expect(globalNotices, 0);
    expect(liveNotices, 1);
    expect(app.recordingLive.value.elapsedMs, 2000);
  });

  test('暂停后重复同值快照不重建', () async {
    await app.startOnlyRecording();
    platform.publish('PAUSED', capturedMs: 2000);
    await reset();
    expect(app.recording.state, SessionState.paused);

    platform.publish('PAUSED', capturedMs: 2000);
    await _settle();
    expect(globalNotices, 0);
    expect(liveNotices, 0);
  });

  test('连接/忙碌/模型等不在 RecordingUiState 的变化仍触发全局通知', () async {
    await app.startOnlyRecording();
    platform.publish('RECORDING', capturedMs: 0);
    await reset();

    await app.refreshModel();
    await _settle();
    expect(globalNotices, greaterThan(0));
    // 忙碌会映射到 isDispatching，因此录音视图可更新；关键是全局通知未丢。
    expect(app.recordingLive.value.isDispatching, isFalse);
  });
}
