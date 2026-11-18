import 'dart:io';

import 'package:drift/drift.dart' show QueryRow;
import 'package:drift/native.dart';
import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// v1/v2 迁移：旧库保留主外键、稳定 ID、来源顺序、版本、引用与时间；
/// 旧折叠到期值不参与任何折叠判定。
void main() {
  late Directory directory;
  var fixtureIndex = 0;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('echofold-migration');
  });

  tearDown(() async {
    if (directory.existsSync()) {
      await directory.delete(recursive: true);
    }
  });

  /// 只落盘 v1/v2 夹具：open 时禁用迁移，测试打开的连接才会真正执行迁移。
  Future<File> writeFixture({required int userVersion, required bool withV2Tables}) async {
    final File file = File('${directory.path}/fixture-${fixtureIndex++}.sqlite');
    final EchoDatabase fixture = EchoDatabase(NativeDatabase(
      file,
      enableMigrations: false,
      setup: (db) {
        db.execute(_schema(withV2Tables));
        db.execute(_seed(withV2Tables));
        db.execute('PRAGMA user_version = $userVersion');
      },
    ));
    await fixture.customSelect('SELECT 1 AS ok').getSingle();
    await fixture.close();
    return file;
  }

  test('v1 先建 v2 两表再升 v3，证据与产物不变', () async {
    final File file = await writeFixture(userVersion: 1, withV2Tables: false);
    final EchoDatabase database = EchoDatabase(NativeDatabase(file));
    addTearDown(database.close);
    await _assertMigrated(database);
    final QueryRow tables = await database.customSelect(
      "SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('transcript_events', 'speaker_edits')",
    ).getSingle();
    expect(tables.read<int>('n'), 2, reason: 'v1 必须先完成 v1→v2 建表');
    final QueryRow events = await database.customSelect(
      'SELECT COUNT(*) AS n FROM transcript_events',
    ).getSingle();
    expect(events.read<int>('n'), 0);
  });

  test('v2 打开 v3 保留事件日志并删除旧到期列', () async {
    final File file = await writeFixture(userVersion: 2, withV2Tables: true);
    final EchoDatabase database = EchoDatabase(NativeDatabase(file));
    addTearDown(database.close);
    await _assertMigrated(database);
    final QueryRow events = await database.customSelect(
      'SELECT COUNT(*) AS n FROM transcript_events',
    ).getSingle();
    expect(events.read<int>('n'), 1, reason: '事件恢复日志不得丢失');
    final QueryRow says = await database.customSelect(
      'SELECT COUNT(*) AS n FROM speaker_edits',
    ).getSingle();
    expect(says.read<int>('n'), 1);
  });

  test('已是 v3 再打开不迁移也不改数据', () async {
    final File file = await writeFixture(userVersion: 2, withV2Tables: true);
    final EchoDatabase first = EchoDatabase(NativeDatabase(file));
    await _assertMigrated(first);
    await first.close();
    final EchoDatabase second = EchoDatabase(NativeDatabase(file));
    addTearDown(second.close);
    await _assertMigrated(second);
  });
}

Future<void> _assertMigrated(EchoDatabase database) async {
  final QueryRow version = await database.customSelect('PRAGMA user_version').getSingle();
  expect(version.read<int>('user_version'), echoDatabaseSchemaVersion);

  final List<QueryRow> segmentColumns = await database.customSelect('PRAGMA table_info(segments)').get();
  final Set<String> names = segmentColumns.map((QueryRow row) => row.read<String>('name')).toSet();
  expect(names, isNot(contains('fold_due_at_utc')), reason: 'v3 必须删除旧折叠到期列');
  expect(names, containsAll(<String>['id', 'source_final_ids', 'default_version_id']));

  final List<QueryRow> segments = await database.customSelect(
    'SELECT id, ordinal, kind, source_final_ids, default_version_id, captured_start_ms, '
    'captured_end_ms, gap_reason FROM segments ORDER BY ordinal',
  ).get();
  expect(segments.map((QueryRow row) => row.read<String>('id')).toList(), <String>['segA', 'segB', 'segG']);
  expect(segments[0].read<String>('kind'), 'TEXT');
  expect(segments[0].read<String>('source_final_ids'), '["f1","f2"]', reason: '来源顺序不得重排');
  expect(segments[0].read<String>('default_version_id'), 'segA:u1', reason: '人工默认版本必须保留');
  expect(segments[0].read<int>('captured_start_ms'), 0);
  expect(segments[0].read<int>('captured_end_ms'), 2000);
  expect(segments[2].read<String>('kind'), 'GAP');
  expect(segments[2].read<String>('gap_reason'), 'ASR_OVERLOAD');

  final List<QueryRow> versions = await database.customSelect(
    'SELECT id, kind, layer, text, created_at_utc, source_versions FROM versions '
    'ORDER BY created_at_utc, id',
  ).get();
  expect(
    versions.map((QueryRow row) => row.read<String>('id')).toList(),
    <String>['segA:l0', 'segB:l0', 'segA:u1', 'segG:r1'],
  );
  expect(versions[2].read<String>('kind'), 'USER');
  expect(versions[2].read<int>('layer'), 1);
  expect(versions[2].read<String>('text'), '你好，世界。');
  expect(versions[2].read<int>('created_at_utc'), 3000);

  final List<QueryRow> artifacts = await database.customSelect(
    'SELECT id, text, source_versions, citations, created_at_utc FROM artifacts',
  ).get();
  final QueryRow artifact = artifacts.single;
  expect(artifact.read<String>('text'), '世界。');
  expect(artifact.read<String>('source_versions'), '[{"sourceId":"segA","versionId":"segA:u1","sourceKind":"USER"}]');
  expect(artifact.read<String>('citations'), '[{"sourceId":"segA","versionId":"segA:u1","startChar":0,"endChar":2}]');
  expect(artifact.read<int>('created_at_utc'), 5000);

  final QueryRow job = await database.customSelect('SELECT * FROM jobs').getSingle();
  expect(job.read<String>('state'), 'SUPERSEDED', reason: '旧任务没有持久计划，不得假装可运行');
  expect(job.read<String>('error_category'), 'MIGRATION_NO_PLAN');
  expect(job.read<String>('inputs'), '[]');
  expect(job.read<int>('captured_through_ms'), 0);
  expect(job.read<String>('endpoint_identity'), '');
  expect(job.read<bool>('user_initiated'), isFalse);

  final QueryRow title = await database.customSelect('SELECT * FROM titles').getSingle();
  expect(title.read<String>('latest_title'), '旧标题');
  expect(title.readNullable<int>('revealed_at_utc'), isNull);

  final List<SegmentView> views =
      await TranscriptStore(database).watchSemanticSegments('s1').first;
  expect(views.map((SegmentView view) => view.segment.id).toList(), <String>['segA', 'segB', 'segG']);
  // segA 有有效 USER L1 与匹配的 L2 产物：折叠来自产物而不是时间。
  expect(views[0].visibleLayer, SemanticLayer.l2);
  expect(views[0].visibleText, '世界。');
  expect(views[0].isFolded, isTrue);
  // segB 的旧到期值早已过去，但没有任何有效产物：不得因此收起。
  expect(views[1].visibleLayer, SemanticLayer.l0);
  expect(views[1].isFolded, isFalse);
  expect(views[1].visibleText, '句子二。');
  // GAP 保留字面证据，同时使用成功重识别的文字。
  expect(views[2].l0Text, '...');
  expect(views[2].visibleText, '缺口识别文字');
}

const String _v1Schema = '''
CREATE TABLE sessions (
  id TEXT NOT NULL PRIMARY KEY,
  title TEXT NULL,
  placeholder_title TEXT NOT NULL,
  created_at_utc INTEGER NOT NULL,
  state TEXT NOT NULL,
  model_id TEXT NULL,
  model_version TEXT NULL,
  installation_id TEXT NULL,
  asr_config_hash TEXT NULL,
  duration_ms INTEGER NOT NULL DEFAULT 0,
  gap_count INTEGER NOT NULL DEFAULT 0,
  audio_bytes INTEGER NOT NULL DEFAULT 0,
  failure_label TEXT NULL
);
CREATE TABLE audio_chunks (
  id TEXT NOT NULL PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  chunk_seq INTEGER NOT NULL,
  state TEXT NOT NULL,
  created_at_utc INTEGER NOT NULL,
  temp_path TEXT NOT NULL,
  final_path TEXT NULL,
  sealed_at_utc INTEGER NULL,
  captured_start_ms INTEGER NULL,
  captured_end_ms INTEGER NULL,
  duration_ms INTEGER NULL,
  codec TEXT NULL,
  sample_rate INTEGER NULL,
  bit_rate INTEGER NULL,
  checksum TEXT NULL,
  failure_stage TEXT NULL,
  UNIQUE (session_id, chunk_seq)
);
CREATE TABLE final_sources (
  id TEXT NOT NULL PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  text TEXT NOT NULL,
  finalized_at_utc INTEGER NOT NULL,
  capture_started_mono_ns INTEGER NOT NULL,
  capture_ended_mono_ns INTEGER NOT NULL,
  captured_start_ms INTEGER NOT NULL,
  captured_end_ms INTEGER NOT NULL,
  chunk_ids TEXT NOT NULL,
  model_id TEXT NOT NULL,
  model_version TEXT NOT NULL
);
CREATE TABLE segments (
  id TEXT NOT NULL PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  ordinal INTEGER NOT NULL,
  kind TEXT NOT NULL,
  source_final_ids TEXT NOT NULL,
  captured_start_ms INTEGER NOT NULL,
  captured_end_ms INTEGER NOT NULL,
  chunk_ids TEXT NOT NULL,
  gap_reason TEXT NULL,
  fold_due_at_utc INTEGER NULL,
  default_version_id TEXT NULL,
  UNIQUE (session_id, ordinal)
);
CREATE TABLE versions (
  id TEXT NOT NULL PRIMARY KEY,
  segment_id TEXT NOT NULL REFERENCES segments (id) ON DELETE CASCADE,
  kind TEXT NOT NULL,
  layer INTEGER NOT NULL,
  text TEXT NOT NULL,
  parent_version_id TEXT NULL,
  model_id TEXT NULL,
  model_version TEXT NULL,
  created_at_utc INTEGER NOT NULL,
  finalized_at_utc INTEGER NOT NULL,
  capture_start_ms INTEGER NOT NULL,
  capture_end_ms INTEGER NOT NULL,
  source_versions TEXT NOT NULL DEFAULT '[]',
  source_set_hash TEXT NULL
);
CREATE TABLE artifacts (
  id TEXT NOT NULL PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  segment_id TEXT NULL REFERENCES segments (id) ON DELETE CASCADE,
  layer INTEGER NOT NULL,
  state TEXT NOT NULL,
  text TEXT NOT NULL,
  source_versions TEXT NOT NULL,
  source_set_hash TEXT NOT NULL,
  prompt_version TEXT NOT NULL,
  model TEXT NOT NULL,
  created_at_utc INTEGER NOT NULL,
  parent_version_id TEXT NULL,
  citations TEXT NOT NULL DEFAULT '[]',
  error_category TEXT NULL
);
CREATE TABLE jobs (
  id TEXT NOT NULL PRIMARY KEY,
  idempotency_key TEXT NOT NULL UNIQUE,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  target_id TEXT NOT NULL,
  layer INTEGER NOT NULL,
  state TEXT NOT NULL,
  source_versions TEXT NOT NULL,
  source_set_hash TEXT NOT NULL,
  prompt_version TEXT NOT NULL,
  model TEXT NOT NULL,
  created_at_utc INTEGER NOT NULL,
  updated_at_utc INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  error_category TEXT NULL
);
CREATE TABLE titles (
  session_id TEXT NOT NULL PRIMARY KEY REFERENCES sessions (id) ON DELETE CASCADE,
  placeholder TEXT NOT NULL,
  pending_first_reveal INTEGER NOT NULL DEFAULT 0,
  latest_title TEXT NULL,
  latest_version_id TEXT NULL,
  revealed_at_utc INTEGER NULL,
  source_versions TEXT NULL,
  source_set_hash TEXT NULL,
  generated_at_utc INTEGER NULL
);
CREATE TABLE settings (
  key TEXT NOT NULL PRIMARY KEY,
  value TEXT NOT NULL
);
''';

const String _v2ExtraTables = '''
CREATE TABLE transcript_events (
  id TEXT NOT NULL PRIMARY KEY,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  payload TEXT NOT NULL
);
CREATE TABLE speaker_edits (
  id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
  session_id TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
  target_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  value TEXT NOT NULL,
  source TEXT NOT NULL DEFAULT 'USER',
  captured_start_ms INTEGER NULL,
  captured_end_ms INTEGER NULL,
  parent_id INTEGER NULL,
  created_at_utc INTEGER NOT NULL
);
''';

String _schema(bool withV2Tables) => withV2Tables ? '$_v1Schema$_v2ExtraTables' : _v1Schema;

String _seed(bool withV2Tables) => '''
INSERT INTO sessions (id, placeholder_title, created_at_utc, state) VALUES ('s1', '录音', 1000, 'IDLE');
INSERT INTO final_sources (id, session_id, text, finalized_at_utc, capture_started_mono_ns,
  capture_ended_mono_ns, captured_start_ms, captured_end_ms, chunk_ids, model_id, model_version)
  VALUES ('f1', 's1', '你好世界。', 1000, 0, 1000000000, 0, 1000, '["c0"]', 'm', '1');
INSERT INTO final_sources (id, session_id, text, finalized_at_utc, capture_started_mono_ns,
  capture_ended_mono_ns, captured_start_ms, captured_end_ms, chunk_ids, model_id, model_version)
  VALUES ('f2', 's1', '句子二。', 2000, 1000000000, 2000000000, 1000, 2000, '["c0"]', 'm', '1');
INSERT INTO segments (id, session_id, ordinal, kind, source_final_ids, captured_start_ms,
  captured_end_ms, chunk_ids, gap_reason, fold_due_at_utc, default_version_id) VALUES
  ('segA', 's1', 0, 'TEXT', '["f1","f2"]', 0, 2000, '["c0"]', NULL, 60000, 'segA:u1'),
  ('segB', 's1', 1, 'TEXT', '["f2"]', 2000, 3000, '["c0"]', NULL, 1, 'segB:l0'),
  ('segG', 's1', 2, 'GAP', '[]', 3000, 4000, '["c0"]', 'ASR_OVERLOAD', NULL, 'segG:r1');
INSERT INTO versions (id, segment_id, kind, layer, text, parent_version_id, model_id,
  model_version, created_at_utc, finalized_at_utc, capture_start_ms, capture_end_ms,
  source_versions, source_set_hash) VALUES
  ('segA:l0', 'segA', 'ASR', 0, '你好世界。', NULL, 'm', '1', 1000, 2000, 0, 2000, '[]', NULL),
  ('segA:u1', 'segA', 'USER', 1, '你好，世界。', 'segA:l0', NULL, NULL, 3000, 3000, 0, 2000, '[]', NULL),
  ('segB:l0', 'segB', 'ASR', 0, '句子二。', NULL, 'm', '1', 2000, 2500, 2000, 3000, '[]', NULL),
  ('segG:r1', 'segG', 'RERECOGNITION', 0, '缺口识别文字', NULL, 'm', '1', 4000, 4500, 3000, 4000, '[]', NULL);
INSERT INTO artifacts (id, session_id, segment_id, layer, state, text, source_versions,
  source_set_hash, prompt_version, model, created_at_utc, parent_version_id, citations,
  error_category) VALUES
  ('art-l2', 's1', 'segA', 2, 'READY', '世界。',
   '[{"sourceId":"segA","versionId":"segA:u1","sourceKind":"USER"}]', 'hash-l2', 'p1', 'm1',
   5000, NULL, '[{"sourceId":"segA","versionId":"segA:u1","startChar":0,"endChar":2}]', NULL);
INSERT INTO jobs (id, idempotency_key, session_id, target_id, layer, state, source_versions,
  source_set_hash, prompt_version, model, created_at_utc, updated_at_utc, attempts,
  error_category) VALUES
  ('job-old', 'key-old', 's1', 'segA', 2, 'QUEUED',
   '[{"sourceId":"segA","versionId":"segA:u1","sourceKind":"USER"}]', 'hash-l2', 'p1', 'm1',
   6000, 6000, 0, NULL);
INSERT INTO titles (session_id, placeholder, pending_first_reveal, latest_title,
  latest_version_id, revealed_at_utc, source_versions, source_set_hash, generated_at_utc)
  VALUES ('s1', '录音', 1, '旧标题', 'title-old', NULL, '[]', 'hash-title', 7000);
${withV2Tables ? '''
INSERT INTO transcript_events (id, session_id, payload) VALUES ('s1:0:final:1', 's1', '{}');
INSERT INTO speaker_edits (session_id, target_id, kind, value, source, created_at_utc)
  VALUES ('s1', 'spk-1', 'NAME', '张三', 'USER', 8000);
''' : ''}
''';