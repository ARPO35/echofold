/// 从 Drift 读取一次导出的完整只读快照。
///
/// 所有查询在同一个读取事务内完成：会话、标题（含标题产物引用）、音频块、FINAL 证据、
/// 段、版本与 L1–L3 产物要么一起可见，要么都不导出。这里只读持久化事实，不补造
/// 缺失版本、时间或引用。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../data/echo_database.dart';
import '../domain/models.dart';
import 'session_export.dart';

/// 会话不存在或行损坏时抛出；由调用方映射成导出错误码。
final class ExportSnapshotException implements Exception {
  const ExportSnapshotException(this.message);

  final String message;

  @override
  String toString() => 'ExportSnapshotException: $message';
}

/// 会话导出快照读取器。
final class SessionExportLoader {
  const SessionExportLoader(this.database);

  final EchoDatabase database;

  /// 读事务内构建快照；失败即整体失败，不返回半份数据。
  Future<SessionExportSnapshot> load(String sessionId) =>
      database.transaction(() => _read(sessionId));

  Future<SessionExportSnapshot> _read(String sessionId) async {
    final List<QueryRow> sessionRows = await database.customSelect(
      'SELECT id, placeholder_title, created_at_utc, state, title, model_id, '
      'model_version, installation_id, asr_config_hash, duration_ms, gap_count, '
      'audio_bytes, failure_label FROM sessions WHERE id = ?',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();
    if (sessionRows.isEmpty) {
      throw ExportSnapshotException('会话不存在：$sessionId');
    }
    final QueryRow sessionRow = sessionRows.single;

    final List<QueryRow> chunkRows = await database.customSelect(
      'SELECT id, chunk_seq, state, created_at_utc, temp_path, final_path, '
      'sealed_at_utc, captured_start_ms, captured_end_ms, duration_ms, codec, '
      'sample_rate, bit_rate, checksum, failure_stage FROM audio_chunks '
      'WHERE session_id = ? ORDER BY chunk_seq',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> finalRows = await database.customSelect(
      'SELECT id, text, finalized_at_utc, capture_started_mono_ns, '
      'capture_ended_mono_ns, captured_start_ms, captured_end_ms, chunk_ids, '
      'model_id, model_version FROM final_sources WHERE session_id = ? '
      'ORDER BY captured_start_ms, id',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> segmentRows = await database.customSelect(
      'SELECT id, ordinal, kind, source_final_ids, captured_start_ms, '
      'captured_end_ms, chunk_ids, gap_reason, default_version_id FROM segments '
      'WHERE session_id = ? ORDER BY ordinal',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> versionRows = await database.customSelect(
      'SELECT v.id, v.segment_id, v.kind, v.layer, v.text, v.parent_version_id, '
      'v.model_id, v.model_version, v.created_at_utc, v.finalized_at_utc, '
      'v.capture_start_ms, v.capture_end_ms, v.source_versions, v.source_set_hash '
      'FROM versions v JOIN segments s ON s.id = v.segment_id '
      'WHERE s.session_id = ? ORDER BY v.created_at_utc, v.id',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> artifactRows = await database.customSelect(
      'SELECT id, segment_id, layer, state, text, source_versions, source_set_hash, '
      'prompt_version, model, created_at_utc, parent_version_id, citations, '
      'error_category FROM artifacts WHERE session_id = ? AND segment_id IS NOT NULL '
      'AND layer BETWEEN 1 AND 3 ORDER BY created_at_utc, id',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> titleRows = await database.customSelect(
      'SELECT placeholder, pending_first_reveal, latest_title, latest_version_id, '
      'revealed_at_utc, source_versions, source_set_hash, generated_at_utc '
      'FROM titles WHERE session_id = ?',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<AudioChunkRecord> chunks = <AudioChunkRecord>[
      for (final QueryRow row in chunkRows)
        AudioChunkRecord(
          id: row.read<String>('id'),
          sessionId: sessionId,
          chunkSeq: row.read<int>('chunk_seq'),
          state: _chunkState(row.read<String>('state')),
          createdAtUtcMs: row.read<int>('created_at_utc'),
          tempPath: row.read<String>('temp_path'),
          finalPath: row.readNullable<String>('final_path'),
          sealedAtUtcMs: row.readNullable<int>('sealed_at_utc'),
          capturedStartMs: row.readNullable<int>('captured_start_ms'),
          capturedEndMs: row.readNullable<int>('captured_end_ms'),
          durationMs: row.readNullable<int>('duration_ms'),
          codec: row.readNullable<String>('codec'),
          sampleRate: row.readNullable<int>('sample_rate'),
          bitRate: row.readNullable<int>('bit_rate'),
          checksum: row.readNullable<String>('checksum'),
          failureStage: row.readNullable<String>('failure_stage'),
        ),
    ];

    final List<FinalSource> finals = <FinalSource>[
      for (final QueryRow row in finalRows)
        FinalSource(
          id: row.read<String>('id'),
          sessionId: sessionId,
          text: row.read<String>('text'),
          finalizedAtUtcMs: row.read<int>('finalized_at_utc'),
          captureStartedMonoNs: row.read<int>('capture_started_mono_ns'),
          captureEndedMonoNs: row.read<int>('capture_ended_mono_ns'),
          capturedStartMs: row.read<int>('captured_start_ms'),
          capturedEndMs: row.read<int>('captured_end_ms'),
          chunkIds: _stringList(row.read<String>('chunk_ids')),
          modelId: row.read<String>('model_id'),
          modelVersion: row.read<String>('model_version'),
        ),
    ];

    final Map<String, String?> defaultVersionBySegment = <String, String?>{
      for (final QueryRow row in segmentRows)
        row.read<String>('id'): row.readNullable<String>('default_version_id'),
    };

    final List<TranscriptSegment> segments = <TranscriptSegment>[
      for (final QueryRow row in segmentRows)
        TranscriptSegment(
          id: row.read<String>('id'),
          sessionId: sessionId,
          kind: _segmentKind(row.read<String>('kind')),
          ordinal: row.read<int>('ordinal'),
          capturedStartMs: row.read<int>('captured_start_ms'),
          capturedEndMs: row.read<int>('captured_end_ms'),
          chunkIds: _stringList(row.read<String>('chunk_ids')),
          sourceFinalIds: _stringList(row.read<String>('source_final_ids')),
          gapReason: row.readNullable<String>('gap_reason') == null
              ? null
              : _gapReason(row.read<String>('gap_reason')),
          defaultVersionId: row.readNullable<String>('default_version_id'),
        ),
    ];

    final Map<String, List<TranscriptVersion>> versionsBySegment =
        <String, List<TranscriptVersion>>{};
    for (final QueryRow row in versionRows) {
      final String segmentId = row.read<String>('segment_id');
      final String id = row.read<String>('id');
      final String? hash = row.readNullable<String>('source_set_hash');
      final TranscriptVersion version = TranscriptVersion(
        id: id,
        segmentId: segmentId,
        kind: _versionKind(row.read<String>('kind')),
        layer: _readingLayer(row.read<int>('layer')),
        text: row.read<String>('text'),
        createdAtUtcMs: row.read<int>('created_at_utc'),
        finalizedAtUtcMs: row.read<int>('finalized_at_utc'),
        captureStartMs: row.read<int>('capture_start_ms'),
        captureEndMs: row.read<int>('capture_end_ms'),
        parentVersionId: row.readNullable<String>('parent_version_id'),
        modelId: row.readNullable<String>('model_id'),
        modelVersion: row.readNullable<String>('model_version'),
        sourceVersions: _versionSources(row.read<String>('source_versions'), hash),
        isDefault: defaultVersionBySegment[segmentId] == id,
      );
      (versionsBySegment[segmentId] ??= <TranscriptVersion>[]).add(version);
    }

    final Map<String, List<SemanticArtifact>> artifactsBySegment =
        <String, List<SemanticArtifact>>{};
    for (final QueryRow row in artifactRows) {
      final String segmentId = row.read<String>('segment_id');
      final SemanticArtifact artifact = SemanticArtifact(
        id: row.read<String>('id'),
        sessionId: sessionId,
        segmentId: segmentId,
        layer: _readingLayer(row.read<int>('layer')),
        text: row.read<String>('text'),
        state: _artifactState(row.read<String>('state')),
        sourceSet: _sourceSet(
          row.read<String>('source_versions'),
          row.read<String>('source_set_hash'),
        ),
        promptVersion: row.read<String>('prompt_version'),
        model: row.read<String>('model'),
        createdAtUtcMs: row.read<int>('created_at_utc'),
        parentVersionId: row.readNullable<String>('parent_version_id'),
        citations: _citations(row.read<String>('citations')),
        errorCategory: row.readNullable<String>('error_category'),
      );
      (artifactsBySegment[segmentId] ??= <SemanticArtifact>[]).add(artifact);
    }

    final TitlePresentation? title = titleRows.isEmpty
        ? null
        : _title(titleRows.single, sessionId);
    final TitleExportArtifact? titleArtifact =
        title?.latestVersionId == null ? null : await _titleArtifact(sessionId, title!.latestVersionId!);

    return SessionExportSnapshot(
      session: SessionRecord(
        id: sessionRow.read<String>('id'),
        placeholderTitle: sessionRow.read<String>('placeholder_title'),
        createdAtUtcMs: sessionRow.read<int>('created_at_utc'),
        state: SessionState.fromWireName(sessionRow.read<String>('state')),
        title: sessionRow.readNullable<String>('title'),
        modelId: sessionRow.readNullable<String>('model_id'),
        modelVersion: sessionRow.readNullable<String>('model_version'),
        installationId: sessionRow.readNullable<String>('installation_id'),
        asrConfigHash: sessionRow.readNullable<String>('asr_config_hash'),
        durationMs: sessionRow.read<int>('duration_ms'),
        gapCount: sessionRow.read<int>('gap_count'),
        failureLabel: sessionRow.readNullable<String>('failure_label'),
        audioBytes: sessionRow.read<int>('audio_bytes'),
      ),
      title: title,
      titleArtifact: titleArtifact,
      chunks: chunks,
      finals: finals,
      segments: segments,
      versionsBySegment: versionsBySegment,
      artifactsBySegment: artifactsBySegment,
    );
  }

  Future<TitleExportArtifact?> _titleArtifact(String sessionId, String versionId) async {
    final List<QueryRow> rows = await database.customSelect(
      'SELECT id, text, source_versions, source_set_hash, prompt_version, model, '
      'created_at_utc, parent_version_id, citations FROM artifacts '
      'WHERE id = ? AND session_id = ?',
      variables: <Variable<Object>>[Variable<String>(versionId), Variable<String>(sessionId)],
    ).get();
    if (rows.isEmpty) {
      // 标题展示指针指向已不存在的产物：明确失败，不导出空标题产物。
      throw ExportSnapshotException('标题产物不存在：$versionId');
    }
    final QueryRow row = rows.single;
    return TitleExportArtifact(
      id: row.read<String>('id'),
      text: row.read<String>('text'),
      model: row.read<String>('model'),
      promptVersion: row.read<String>('prompt_version'),
      createdAtUtcMs: row.read<int>('created_at_utc'),
      sourceSet: _sourceSet(
        row.read<String>('source_versions'),
        row.read<String>('source_set_hash'),
      ),
      parentVersionId: row.readNullable<String>('parent_version_id'),
      citations: _citations(row.read<String>('citations')),
    );
  }

  TitlePresentation _title(QueryRow row, String sessionId) {
    final String? sourceVersions = row.readNullable<String>('source_versions');
    final String? sourceHash = row.readNullable<String>('source_set_hash');
    return TitlePresentation(
      sessionId: sessionId,
      placeholder: row.read<String>('placeholder'),
      pendingFirstReveal: row.read<bool>('pending_first_reveal'),
      latestTitle: row.readNullable<String>('latest_title'),
      latestVersionId: row.readNullable<String>('latest_version_id'),
      revealedAtUtcMs: row.readNullable<int>('revealed_at_utc'),
      sourceSet: sourceVersions == null ? null : _sourceSet(sourceVersions, sourceHash),
      generatedAtUtcMs: row.readNullable<int>('generated_at_utc'),
    );
  }

  SourceSet _sourceSet(String json, String? expectedHash) => SourceSet.fromJson(
        jsonDecode(json),
        expectedHash: expectedHash,
      );

  /// L0/重识别版本可以没有上游来源版本；此时哈希必须缺失，绝不伪造来源。
  List<SourceVersionRef> _versionSources(String json, String? expectedHash) {
    final Object? decoded = jsonDecode(json);
    if (decoded is! List) {
      throw const FormatException('sourceVersions 必须是数组');
    }
    final List<SourceVersionRef> refs =
        decoded.map(SourceVersionRef.fromJson).toList(growable: false);
    if (refs.isEmpty) {
      if (expectedHash != null) {
        throw const FormatException('sourceSetHash 存在但来源为空');
      }
      return const <SourceVersionRef>[];
    }
    final SourceSet set = SourceSet(refs);
    if (expectedHash != null && expectedHash != set.hash) {
      throw FormatException('sourceSetHash 不匹配：$expectedHash != ${set.hash}');
    }
    return set.ordered;
  }

  List<ArtifactCitation> _citations(String json) {
    final Object? decoded = jsonDecode(json);
    if (decoded is! List) {
      throw const FormatException('citations 必须是数组');
    }
    return decoded.map(ArtifactCitation.fromJson).toList(growable: false);
  }

  List<String> _stringList(String json) {
    final Object? decoded = jsonDecode(json);
    if (decoded is! List) {
      throw const FormatException('有序 ID 字段必须是数组');
    }
    return decoded.map((Object? value) {
      if (value is! String || value.isEmpty) {
        throw const FormatException('有序 ID 元素必须是非空字符串');
      }
      return value;
    }).toList(growable: false);
  }

  SegmentKind _segmentKind(String value) => SegmentKind.values.firstWhere(
        (SegmentKind kind) => kind.wireName == value,
        orElse: () => throw FormatException('未知的段类型：$value'),
      );

  GapReason _gapReason(String value) => GapReason.values.firstWhere(
        (GapReason reason) => reason.wireName == value,
        orElse: () => throw FormatException('未知的缺口原因：$value'),
      );

  VersionKind _versionKind(String value) => VersionKind.values.firstWhere(
        (VersionKind kind) => kind.wireName == value,
        orElse: () => throw FormatException('未知的版本类型：$value'),
      );

  ChunkState _chunkState(String value) => ChunkState.values.firstWhere(
        (ChunkState state) => state.wireName == value,
        orElse: () => throw FormatException('未知的音频块状态：$value'),
      );

  ArtifactState _artifactState(String value) => ArtifactState.values.firstWhere(
        (ArtifactState state) => state.wireName == value,
        orElse: () => throw FormatException('未知的产物状态：$value'),
      );

  /// 持久化层号 0–3 映射阅读层；标题层（4）不进入 L0–L3。
  SemanticLayer _readingLayer(int layer) => SemanticLayer.values.firstWhere(
        (SemanticLayer value) => value.level == layer,
        orElse: () => throw FormatException('未知的阅读层：$layer'),
      );
}