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

void main() {
  group('录音目录摘要', () {
    late EchoDatabase database;
    late FakeRecordingPlatform platform;
    late RecordingController recording;
    late FakeCatalogPort catalog;
    late LlmSettings settings;
    late RecordingAppController app;

    setUp(() async {
      database = EchoDatabase.inMemory();
      platform = FakeRecordingPlatform();
      recording = RecordingController(platform: platform);
      catalog = FakeCatalogPort();
      settings = LlmSettings(database, InMemorySecretStore());
      app = buildTestAppController(
        database: database,
        recording: recording,
        processing: FakeSemanticProcessing(),
        catalog: catalog,
        settings: settings,
        ownsSettings: false,
        transcript: TranscriptController(
          bridge: AsrEventBridge(eventStream: const Stream<Object?>.empty()),
          store: TranscriptStore(database),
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

    test('同一 60 秒会话创建 Drift 行前后时长不变，标题丢失回退日期占位', () async {
      const int createdAtUtcMs = 1700000000000;
      catalog.catalog = <RecordingCatalogEntry>[
        catalogEntry(
          sessionId: 's1',
          createdAtUtcMs: createdAtUtcMs,
          capturedMs: 60000,
          bytes: 4096,
        ),
      ];
      await app.refreshSessions();
      final String datePlaceholder = formatSessionDate(createdAtUtcMs);

      expect(app.sessions.single.session.durationMs, 60000);
      expect(app.sessions.single.session.audioBytes, 4096);
      expect(app.sessions.single.session.state, SessionState.idle);
      expect(app.sessions.single.title.displayTitle, datePlaceholder);

      // 转写创建 Drift 会话行时 duration_ms 是默认 0；列表不得退回 0:00。
      await TranscriptStore(database).ensureSession('s1');
      await app.refreshSessions();
      expect(app.sessions.single.session.durationMs, 60000);
      expect(app.sessions.single.title.displayTitle, datePlaceholder,
          reason: 'Drift 的旧占位不能取代原生日期');

      // 已生成标题是真正持久的数据，必须保留。
      await database.customStatement(
        'INSERT INTO titles (session_id, placeholder, latest_title, '
        'latest_version_id, generated_at_utc) VALUES (?, ?, ?, ?, ?)',
        <Object?>['s1', '录音', '课堂标题', 'title-1', 1234],
      );
      database.notifyTitleChange();
      await app.refreshSessions();
      expect(app.sessions.single.title.latestTitle, '课堂标题');
      expect(app.sessions.single.title.displayTitle, '课堂标题');
      expect(app.sessions.single.session.durationMs, 60000);

      // 标题失效后回退到同一原生日期占位，而不是 Drift 保存的旧占位。
      await database.customStatement(
        'UPDATE titles SET latest_title = NULL, latest_version_id = NULL, '
        'source_versions = NULL, source_set_hash = NULL, '
        'generated_at_utc = NULL WHERE session_id = ?',
        <Object?>['s1'],
      );
      database.notifyTitleChange();
      await app.refreshSessions();
      expect(app.sessions.single.title.latestTitle, isNull);
      expect(app.sessions.single.title.displayTitle, datePlaceholder);
      expect(app.sessions.single.session.durationMs, 60000);
    });

  });
}
