import 'dart:convert';

import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/native/asr_event.dart';

AsrFinal finalEvent({
  String session = 's',
  String id = 'f1',
  int start = 0,
  int end = 1000,
}) =>
    AsrFinal(
      sessionId: session,
      generation: 0,
      seq: start ~/ 1000 + 1,
      finalId: id,
      text: '原始证据$id',
      finalizedAtUtcMs: 1,
      captureStartedMonoNs: 0,
      captureEndedMonoNs: 1000000000,
      capturedStartMs: start,
      capturedEndMs: end,
      chunkIds: <String>['$session-chunk'],
      modelId: 'sensevoice',
      modelVersion: '1',
    );

/// 写入一段 FINAL 与有效 L1/L2/L3 产物，模拟处理器已提交的分层结果。
Future<void> seedSemanticChain(EchoDatabase database, {String session = 's'}) async {
  final TranscriptStore store = TranscriptStore(database);
  await store.append(finalEvent(session: session));
  final SourceVersionRef l0 = SourceVersionRef(
      sourceId: 'f1', versionId: 'f1:l0', sourceKind: SourceKind.finalSource);
  final SourceVersionRef l1 = SourceVersionRef(
      sourceId: 'f1', versionId: 'art1', sourceKind: SourceKind.ai);
  final SourceVersionRef l2 = SourceVersionRef(
      sourceId: 'f1', versionId: 'art2', sourceKind: SourceKind.ai);
  await _insertArtifact(database, session, 'art1', 1, '一层文字', <SourceVersionRef>[l0]);
  await _insertArtifact(database, session, 'art2', 2, '二层文字', <SourceVersionRef>[l1]);
  await _insertArtifact(database, session, 'art3', 3, '三层文字', <SourceVersionRef>[l2]);
  database.notifySemanticChange();
}

Future<void> insertArtifact(
  EchoDatabase database,
  String session,
  String id,
  int layer,
  String text,
  List<SourceVersionRef> sources,
) =>
    _insertArtifact(database, session, id, layer, text, sources);

Future<void> _insertArtifact(
  EchoDatabase database,
  String session,
  String id,
  int layer,
  String text,
  List<SourceVersionRef> sources,
) async {
  await database.customStatement(
    'INSERT INTO artifacts (id, session_id, segment_id, layer, state, text, '
    'source_versions, source_set_hash, prompt_version, model, created_at_utc, '
    'parent_version_id, citations, error_category) '
    "VALUES (?, ?, 'f1', ?, 'READY', ?, ?, 'hash', 'p1', 'fake', ?, NULL, '[]', NULL)",
    <Object?>[
      id,
      session,
      layer,
      text,
      jsonEncode(sources.map((SourceVersionRef ref) => ref.toJson()).toList()),
      layer,
    ],
  );
}