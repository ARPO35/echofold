import 'dart:convert';

import 'package:drift/drift.dart';

import '../app/app_contract.dart';
import '../native/asr_event.dart';
import '../domain/models.dart';
import 'echo_database.dart';
import 'semantic_projection.dart';
import 'semantic_store.dart';

/// 所有证据、人工修订与默认版本共用 EchoDatabase，不另建存储。
final class TranscriptStore {
  TranscriptStore(this.database);
  final EchoDatabase database;

  Future<void> ensureSession(String id) => database.customStatement(
    'INSERT OR IGNORE INTO sessions (id, placeholder_title, created_at_utc, state) VALUES (?, ?, ?, ?)',
    [id, '录音', DateTime.now().millisecondsSinceEpoch, 'IDLE']);

  Future<List<QueryRow>> sessions() => database.customSelect(
    'SELECT id, placeholder_title, created_at_utc FROM sessions ORDER BY created_at_utc DESC').get();

  Future<void> append(AsrEvent event) async {
    await database.transaction(() async {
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
    // 只有新证据改变投影与待批来源；Partial/健康/说话人事件不触发重投影。
    if (event is AsrFinal || event is AsrGap) database.notifySemanticChange();
  }

  Future<List<AsrEvent>> events(String session) async {
    final rows = await database.customSelect('SELECT payload FROM transcript_events WHERE session_id = ? ORDER BY rowid',
      variables: [Variable<String>(session)]).get();
    return rows.map((row) => AsrEvent.fromJson(Map<String, Object?>.from(jsonDecode(row.read<String>('payload')) as Map))).toList();
  }

  /// 续录时新事件必须从已有尾部继续：返回该会话已持久化事件的最大 seq + 1（无事件为 0）。
  Future<int> nextEventSeq(String session) async {
    final rows = await database.customSelect(
      'SELECT payload FROM transcript_events WHERE session_id = ?',
      variables: [Variable<String>(session)],
    ).get();
    int next = 0;
    for (final QueryRow row in rows) {
      final Object? decoded = jsonDecode(row.read<String>('payload'));
      if (decoded is! Map) continue;
      final Object? seq = decoded['seq'];
      if (seq is int && seq >= next) next = seq + 1;
    }
    return next;
  }

  Future<List<QueryRow>> edits(String session) => database.customSelect(
    'SELECT * FROM speaker_edits WHERE session_id = ? ORDER BY id', variables: [Variable<String>(session)]).get();

  Future<void> editSpeaker(String session, String target, String kind, String value, {int? start, int? end}) async {
    await database.transaction(() async {
      await ensureSession(session);
      await database.customStatement('''INSERT INTO speaker_edits
        (session_id, target_id, kind, value, captured_start_ms, captured_end_ms, parent_id, created_at_utc)
        VALUES (?, ?, ?, ?, ?, ?, (SELECT MAX(id) FROM speaker_edits WHERE session_id = ? AND target_id = ? AND kind = ?), ?)''',
        [session, target, kind, value, start, end, session, target, kind, DateTime.now().millisecondsSinceEpoch]);
    });
    await SemanticStore(database).invalidateDependents(session);
  }

  /// 下游只绑定所使用的身份修订；名称与归属使用不同 sourceId。
  Future<SourceVersionRef?> speakerSource(String session, String target, String kind) async {
    final row = await database.customSelect('SELECT MAX(id) AS id FROM speaker_edits WHERE session_id = ? AND target_id = ? AND kind = ?',
      variables: [Variable<String>(session), Variable<String>(target), Variable<String>(kind)]).getSingle();
    final id = row.readNullable<int>('id');
    return id == null ? null : SourceVersionRef(sourceId: '$session:$kind:$target',
      versionId: 'speaker-edit:$id', sourceKind: SourceKind.speaker);
  }

  Future<void> saveRecognition({required String segmentId, required String text, required String modelId,
    required String modelVersion, required int start, required int end, required int createdAt}) async {
    await database.transaction(() async {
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
      final QueryRow? parentVersion = parent == null ? null : await database.customSelect(
        'SELECT kind, layer FROM versions WHERE id = ?',
        variables: [Variable<String>(parent)]).getSingleOrNull();
      final bool parentIsUser = parentVersion != null &&
          parentVersion.read<String>('kind') == VersionKind.user.wireName &&
          parentVersion.read<int>('layer') == SemanticLayer.l1.level;
      // 自增修订号来自数据库，不依赖可能重复的毫秒时钟。
      final count = await database.customSelect('SELECT COUNT(*) AS n FROM versions WHERE segment_id = ?', variables: [Variable<String>(segmentId)]).getSingle();
      final id = '$segmentId:r${count.read<int>('n')}';
      await database.customStatement('''INSERT INTO versions (id, segment_id, kind, layer, text, parent_version_id,
        model_id, model_version, created_at_utc, finalized_at_utc, capture_start_ms, capture_end_ms, source_versions)
        VALUES (?, ?, 'RERECOGNITION', 0, ?, ?, ?, ?, ?, ?, ?, ?, '[]')''',
        [id, segmentId, text, parent, modelId, modelVersion, createdAt, createdAt, start, end]);
      // 默认指针若已指向人工 L1，保持不动；新 L0 由投影按写入顺序读取，
      // 不靠覆盖默认版本来表达“最新重识别”。
      if (!parentIsUser) {
        await database.customStatement('UPDATE segments SET default_version_id = ? WHERE id = ?', [id, segmentId]);
      }
    });
    final QueryRow segmentRow = await database.customSelect(
      'SELECT session_id FROM segments WHERE id = ?',
      variables: [Variable<String>(segmentId)]).getSingle();
    await SemanticStore(database).invalidateDependents(segmentRow.read<String>('session_id'));
  }

  /// 语义失效通知；阅读控制器与投影订阅共用同一触发源。
  Stream<void> get semanticChanges => database.semanticChanges;

  /// 严格按 ordinal 的阅读段投影：有效 USER→AI L1→有效 ASR/重识别及独立 L0，
  /// 并给出有效 L2/L3、折叠态与处理中/失败态。
  Stream<List<SegmentView>> watchSemanticSegments(String sessionId) =>
      SemanticProjection(database).watchSegmentViews(sessionId);

  /// 每行标题展示状态；合并调度变化（失效）与标题写入。
  Stream<List<TitleRow>> watchTitles() => watchQueries(
        () => (database.select(database.titles)
              ..orderBy(<OrderingTerm Function(Titles)>[
                (Titles titles) => OrderingTerm(expression: titles.sessionId),
              ]))
            .get(),
        <Stream<void>>[database.semanticChanges, database.titleChanges],
      );
}
