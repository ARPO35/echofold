import 'dart:convert';

import 'package:drift/drift.dart';

import '../native/asr_event.dart';
import '../domain/models.dart';
import 'echo_database.dart';

/// 所有证据、人工修订与默认版本共用 EchoDatabase，不另建存储。
final class TranscriptStore {
  TranscriptStore(this.database);
  final EchoDatabase database;

  Future<void> ensureSession(String id) => database.customStatement(
    'INSERT OR IGNORE INTO sessions (id, placeholder_title, created_at_utc, state) VALUES (?, ?, ?, ?)',
    [id, '录音', DateTime.now().millisecondsSinceEpoch, 'IDLE']);

  Future<List<QueryRow>> sessions() => database.customSelect(
    'SELECT id, placeholder_title, created_at_utc FROM sessions ORDER BY created_at_utc DESC').get();

  Future<void> append(AsrEvent event) => database.transaction(() async {
    await ensureSession(event.sessionId);
    await database.customStatement(
      'INSERT OR IGNORE INTO transcript_events (id, session_id, payload) VALUES (?, ?, ?)',
      [event.eventId, event.sessionId, jsonEncode(event.toJson())]);
    if (event is! AsrFinal && event is! AsrGap) return;
    final String id = event is AsrFinal ? event.finalId : (event as AsrGap).segmentId;
    final int start = event is AsrFinal ? event.capturedStartMs : (event as AsrGap).capturedStartMs;
    final int end = event is AsrFinal ? event.capturedEndMs : (event as AsrGap).capturedEndMs;
    final chunks = event is AsrFinal ? event.chunkIds : (event as AsrGap).chunkIds;
    if (event is AsrFinal) {
      await database.customStatement('''INSERT OR IGNORE INTO final_sources
        (id, session_id, text, finalized_at_utc, capture_started_mono_ns, capture_ended_mono_ns,
         captured_start_ms, captured_end_ms, chunk_ids, model_id, model_version)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [id, event.sessionId, event.text, event.finalizedAtUtcMs, event.captureStartedMonoNs,
         event.captureEndedMonoNs, start, end, jsonEncode(chunks), event.modelId ?? 'UNKNOWN', event.modelVersion ?? 'UNKNOWN']);
    }
    await database.customStatement('''INSERT OR IGNORE INTO segments
      (id, session_id, ordinal, kind, source_final_ids, captured_start_ms, captured_end_ms, chunk_ids, gap_reason)
      VALUES (?, ?, (SELECT COALESCE(MAX(ordinal), -1) + 1 FROM segments WHERE session_id = ?), ?, ?, ?, ?, ?, ?)''',
      [id, event.sessionId, event.sessionId, event is AsrFinal ? 'TEXT' : 'GAP',
       jsonEncode(event is AsrFinal ? [id] : []), start, end, jsonEncode(chunks), event is AsrGap ? 'ASR_OVERLOAD' : null]);
    if (event is AsrFinal) {
      await database.customStatement('''INSERT OR IGNORE INTO versions
        (id, segment_id, kind, layer, text, model_id, model_version, created_at_utc, finalized_at_utc,
         capture_start_ms, capture_end_ms, source_versions)
        VALUES (?, ?, 'ASR', 0, ?, ?, ?, ?, ?, ?, ?, '[]')''',
        ['$id:l0', id, event.text, event.modelId, event.modelVersion, event.finalizedAtUtcMs,
         event.finalizedAtUtcMs, start, end]);
      await database.customStatement('UPDATE segments SET default_version_id = ? WHERE id = ? AND default_version_id IS NULL', ['$id:l0', id]);
    }
  });

  Future<List<AsrEvent>> events(String session) async {
    final rows = await database.customSelect('SELECT payload FROM transcript_events WHERE session_id = ? ORDER BY rowid',
      variables: [Variable<String>(session)]).get();
    return rows.map((row) => AsrEvent.fromJson(Map<String, Object?>.from(jsonDecode(row.read<String>('payload')) as Map))).toList();
  }

  Future<List<QueryRow>> edits(String session) => database.customSelect(
    'SELECT * FROM speaker_edits WHERE session_id = ? ORDER BY id', variables: [Variable<String>(session)]).get();

  Future<void> editSpeaker(String session, String target, String kind, String value, {int? start, int? end}) => database.transaction(() async {
    await ensureSession(session);
    await database.customStatement('''INSERT INTO speaker_edits
      (session_id, target_id, kind, value, captured_start_ms, captured_end_ms, parent_id, created_at_utc)
      VALUES (?, ?, ?, ?, ?, ?, (SELECT MAX(id) FROM speaker_edits WHERE session_id = ? AND target_id = ? AND kind = ?), ?)''',
      [session, target, kind, value, start, end, session, target, kind, DateTime.now().millisecondsSinceEpoch]);
    await _invalidateSpeakerSources(session, target, kind);
  });

  /// 下游只绑定所使用的身份修订；名称与归属使用不同 sourceId。
  Future<SourceVersionRef?> speakerSource(String session, String target, String kind) async {
    final row = await database.customSelect('SELECT MAX(id) AS id FROM speaker_edits WHERE session_id = ? AND target_id = ? AND kind = ?',
      variables: [Variable<String>(session), Variable<String>(target), Variable<String>(kind)]).getSingle();
    final id = row.readNullable<int>('id');
    return id == null ? null : SourceVersionRef(sourceId: '$session:$kind:$target',
      versionId: 'speaker-edit:$id', sourceKind: SourceKind.speaker);
  }

  Future<void> _invalidateSpeakerSources(String session, String target, String kind) async {
    final source = await speakerSource(session, target, kind);
    if (source == null) return;
    for (final table in ['artifacts', 'jobs']) {
      final rows = await database.customSelect('SELECT id, source_versions FROM $table WHERE session_id = ?',
        variables: [Variable<String>(session)]).get();
      for (final row in rows) {
        final refs = (jsonDecode(row.read<String>('source_versions')) as List).map(SourceVersionRef.fromJson);
        if (refs.any((ref) => ref.sourceKind == SourceKind.speaker && ref.sourceId == source.sourceId && ref.versionId != source.versionId)) {
          await database.customStatement('UPDATE $table SET state = ? WHERE id = ?',
            [table == 'artifacts' ? 'STALE' : 'SUPERSEDED', row.read<String>('id')]);
        }
      }
    }
  }

  Future<List<QueryRow>> savedSegments(String session) => database.customSelect('''SELECT s.*, f.text AS l0_text,
    v.text AS visible_text FROM segments s LEFT JOIN final_sources f ON f.id = s.id
    LEFT JOIN versions v ON v.id = s.default_version_id WHERE s.session_id = ? ORDER BY s.captured_start_ms, s.ordinal''',
    variables: [Variable<String>(session)]).get();

  Future<void> saveRecognition({required String segmentId, required String text, required String modelId,
    required String modelVersion, required int start, required int end, required int createdAt}) => database.transaction(() async {
    final originals = await database.customSelect('SELECT model_id, model_version FROM final_sources WHERE id = ?',
      variables: [Variable<String>(segmentId)]).get();
    if (originals.isNotEmpty) {
      final original = originals.single;
      if (original.read<String>('model_id') != modelId || original.read<String>('model_version') != modelVersion) {
        throw StateError('重新识别模型与原始证据不一致');
      }
    }
    final row = await database.customSelect('SELECT default_version_id FROM segments WHERE id = ?', variables: [Variable<String>(segmentId)]).getSingle();
    final parent = row.readNullable<String>('default_version_id');
    // 自增修订号来自数据库，不依赖可能重复的毫秒时钟。
    final count = await database.customSelect('SELECT COUNT(*) AS n FROM versions WHERE segment_id = ?', variables: [Variable<String>(segmentId)]).getSingle();
    final id = '$segmentId:r${count.read<int>('n')}';
    await database.customStatement('''INSERT INTO versions (id, segment_id, kind, layer, text, parent_version_id,
      model_id, model_version, created_at_utc, finalized_at_utc, capture_start_ms, capture_end_ms, source_versions)
      VALUES (?, ?, 'RERECOGNITION', 0, ?, ?, ?, ?, ?, ?, ?, ?, '[]')''',
      [id, segmentId, text, parent, modelId, modelVersion, createdAt, createdAt, start, end]);
    await database.customStatement('UPDATE segments SET default_version_id = ? WHERE id = ?', [id, segmentId]);
  });
}
