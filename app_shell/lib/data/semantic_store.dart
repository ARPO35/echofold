/// 分层语义任务的持久化存储：待批来源、队列、批提交与依赖失效。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../domain/models.dart';
import '../domain/semantic_processing.dart';
import 'echo_database.dart';
import 'semantic_projection.dart';

/// 单个会话在一次调度规划内的只读快照。
final class SemanticPlanSnapshot {
  SemanticPlanSnapshot._(this.snapshot, this._pendingFor);

  final SemanticSnapshot snapshot;
  final List<SemanticInput> Function(ProcessingStage stage) _pendingFor;
  final Map<ProcessingStage, List<SemanticInput>> _pendingByStage =
      <ProcessingStage, List<SemanticInput>>{};

  String get sessionId => snapshot.sessionId;

  List<SemanticInput> pending(ProcessingStage stage) =>
      _pendingByStage.putIfAbsent(stage, () => _pendingFor(stage));
}

/// 分层语义的调度与持久化入口。
final class SemanticStore {
  SemanticStore(this.database) : projection = SemanticProjection(database);

  final EchoDatabase database;
  final SemanticProjection projection;

  static const int queueCapacity = 32;

  Stream<void> get changes => database.semanticChanges;

  Future<List<SemanticInput>> pending(
    String sessionId,
    ProcessingStage layer,
  ) async =>
      _pending(await projection.load(sessionId), layer);

  Future<SemanticPlanSnapshot> planSnapshot(String sessionId) async {
    final SemanticSnapshot snapshot = await projection.load(sessionId);
    return SemanticPlanSnapshot._(
      snapshot,
      (ProcessingStage stage) => _pending(snapshot, stage),
    );
  }

  /// 入队一批；同一 idempotencyKey 幂等返回 true，容量满返回 false。
  Future<bool> enqueue(SemanticBatch batch) async {
    final bool stored = await database.transaction(() async {
      final QueryRow? existing = await database.customSelect(
        'SELECT 1 AS present FROM jobs WHERE idempotency_key = ?',
        variables: <Variable<Object>>[Variable<String>(batch.idempotencyKey)],
      ).getSingleOrNull();
      if (existing != null) return true;
      final QueryRow count = await database.customSelect(
        "SELECT COUNT(*) AS n FROM jobs WHERE session_id = ? AND state IN ('QUEUED', 'RUNNING')",
        variables: <Variable<Object>>[Variable<String>(batch.sessionId)],
      ).getSingle();
      if (count.read<int>('n') >= queueCapacity) return false;
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int readyAt = batch.inputs
          .map((SemanticInput input) => input.readyAtUtcMs)
          .reduce(min);
      final int capturedThrough =
          batch.inputs.map((SemanticInput input) => input.capturedEndMs).reduce(max);
      await database.customStatement(
        'INSERT INTO jobs (id, idempotency_key, session_id, target_id, layer, state, '
        'source_versions, source_set_hash, prompt_version, model, created_at_utc, '
        'updated_at_utc, attempts, error_category, inputs, captured_through_ms, '
        'endpoint_identity, user_initiated, identity_dependencies, ready_at_utc) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          batch.idempotencyKey,
          batch.idempotencyKey,
          batch.sessionId,
          batch.layer == ProcessingStage.title
              ? batch.sessionId
              : batch.inputs.first.segmentId,
          batch.layer.persistedLayer,
          JobState.queued.wireName,
          jsonEncode(batch.sourceSet.toJson()),
          batch.sourceSetHash,
          batch.promptVersion,
          batch.model,
          now,
          now,
          jsonEncode(batch.inputs.map((SemanticInput input) => input.toJson()).toList()),
          capturedThrough,
          batch.endpointIdentity,
          batch.userInitiated ? 1 : 0,
          jsonEncode(batch.identityDependencies
              .map((SourceVersionRef ref) => ref.toJson())
              .toList()),
          readyAt,
        ],
      );
      return true;
    });
    if (stored) database.notifySemanticChange();
    return stored;
  }

  Future<SemanticBatch?> claimNext() => _claim(
        () => database.customSelect(
          "SELECT * FROM jobs WHERE state = 'QUEUED' ORDER BY ready_at_utc, "
          "CASE WHEN layer = ${ProcessingStage.title.persistedLayer} THEN 0 ELSE 1 END, "
          'created_at_utc, layer, id LIMIT 1',
        ).getSingleOrNull(),
      );

  Future<SemanticBatch?> claimByKey(String idempotencyKey) => _claim(
        () => database.customSelect(
          "SELECT * FROM jobs WHERE id = ? AND state = 'QUEUED'",
          variables: <Variable<Object>>[Variable<String>(idempotencyKey)],
        ).getSingleOrNull(),
      );

  Future<SemanticBatch?> _claim(Future<QueryRow?> Function() find) async {
    final SemanticBatch? batch = await database.transaction(() async {
      final QueryRow? row = await find();
      if (row == null) return null;
      final int updated = await database.customUpdate(
        "UPDATE jobs SET state = 'RUNNING', updated_at_utc = ? "
        "WHERE id = ? AND state = 'QUEUED'",
        variables: <Variable<Object>>[
          Variable<int>(DateTime.now().millisecondsSinceEpoch),
          Variable<String>(row.read<String>('id')),
        ],
      );
      if (updated == 0) return null;
      return _batchFromRow(row);
    });
    if (batch != null) database.notifySemanticChange();
    return batch;
  }

  /// 整批接受或整批丢弃：来源或输出不可信时不写产物并返回 false。
  Future<bool> commit(SemanticBatch batch, List<SemanticOutput> outputs) async {
    final bool accepted = await database.transaction(() async {
      final QueryRow? row = await database.customSelect(
        'SELECT state FROM jobs WHERE id = ?',
        variables: <Variable<Object>>[Variable<String>(batch.idempotencyKey)],
      ).getSingleOrNull();
      if (row == null || row.read<String>('state') != JobState.running.wireName) {
        return false;
      }
      final SemanticSnapshot snapshot = await projection.load(batch.sessionId);
      if (!_inputsStillCurrent(snapshot, batch)) {
        await _closeJob(batch.idempotencyKey, JobState.superseded, 'SOURCE_CHANGED');
        return false;
      }
      if (!_outputsValid(batch, outputs)) {
        await _closeJob(batch.idempotencyKey, JobState.cancelled, 'INVALID_OUTPUT');
        return false;
      }
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int artifactLayer = batch.layer.persistedLayer;
      for (int index = 0; index < outputs.length; index++) {
        final SemanticOutput output = outputs[index];
        final bool isTitle = batch.layer == ProcessingStage.title;
        final String artifactId =
            isTitle ? 'art:${batch.idempotencyKey}' : 'art:${batch.idempotencyKey}:${output.segmentId}';
        final SourceSet artifactSources = isTitle
            ? batch.sourceSet
            : SourceSet(<SourceVersionRef>[
                batch.inputs[index].source,
                ...batch.identityDependencies,
              ]);
        await database.customStatement(
          'INSERT OR REPLACE INTO artifacts (id, session_id, segment_id, layer, '
          'state, text, source_versions, source_set_hash, prompt_version, model, '
          'created_at_utc, parent_version_id, citations, error_category) '
          "VALUES (?, ?, ?, ?, 'READY', ?, ?, ?, ?, ?, ?, NULL, ?, NULL)",
          <Object?>[
            artifactId,
            batch.sessionId,
            isTitle ? null : output.segmentId,
            artifactLayer,
            output.text,
            jsonEncode(artifactSources.toJson()),
            artifactSources.hash,
            batch.promptVersion,
            batch.model,
            now,
            jsonEncode(_artifactCitations(batch, output)
                .map((ArtifactCitation citation) => citation.toJson())
                .toList()),
          ],
        );
        if (isTitle) await _writeTitle(batch, artifactId, output.text, now);
      }
      await _closeJob(batch.idempotencyKey, JobState.succeeded, null, updatedAtUtcMs: now);
      return true;
    });
    await _revalidate(batch.sessionId);
    database.notifySemanticChange();
    if (accepted && batch.layer == ProcessingStage.title) {
      database.notifyTitleChange();
    }
    return accepted;
  }

  Future<void> fail(SemanticBatch batch, String category) async {
    await database.transaction(() async {
      await _closeJob(
        batch.idempotencyKey,
        JobState.failed,
        category,
        updatedAtUtcMs: DateTime.now().millisecondsSinceEpoch,
      );
    });
    database.notifySemanticChange();
  }

  /// 崩溃恢复：未提交的 RUNNING 任务回到待调度。
  Future<void> recoverJobs() async {
    await database.customUpdate(
      "UPDATE jobs SET state = 'QUEUED', updated_at_utc = ? WHERE state = 'RUNNING'",
      variables: <Variable<Object>>[
        Variable<int>(DateTime.now().millisecondsSinceEpoch),
      ],
    );
    database.notifySemanticChange();
  }

  Future<List<String>> schedulableSessions() async {
    final List<String> sessions = <String>[];
    await forEachSchedulablePlan((SemanticPlanSnapshot plan) async {
      sessions.add(plan.sessionId);
    });
    return sessions;
  }

  Future<void> forEachSchedulablePlan(
    Future<void> Function(SemanticPlanSnapshot plan) visit,
  ) async {
    final Set<String> active = await _activeSemanticSessions();
    final Set<String> candidates = await _segmentSessions();
    final List<String> sessionIds = <String>{...active, ...candidates}.toList()
      ..sort();
    for (final String sessionId in sessionIds) {
      final SemanticPlanSnapshot plan = await planSnapshot(sessionId);
      if (active.contains(sessionId)) {
        await visit(plan);
        continue;
      }
      for (final ProcessingStage stage in ProcessingStage.values) {
        if (plan.pending(stage).isNotEmpty) {
          await visit(plan);
          break;
        }
      }
    }
  }

  Future<void> invalidateDependents(String sessionId) async {
    await _revalidate(sessionId);
    database.notifySemanticChange();
  }

  /// 只重置覆盖 [segmentId] 的最近失败任务；已成功产物不受影响。
  Future<void> retryFailed(String sessionId, String segmentId) async {
    final bool retried = await database.transaction(() async {
      final List<QueryRow> rows = await database.customSelect(
        "SELECT id, inputs FROM jobs WHERE session_id = ? AND state = 'FAILED' "
        'ORDER BY updated_at_utc DESC, id DESC',
        variables: <Variable<Object>>[Variable<String>(sessionId)],
      ).get();
      for (final QueryRow row in rows) {
        final List<SemanticInput> inputs = decodeInputs(row.read<String>('inputs'));
        if (!inputs.any((SemanticInput input) => input.segmentId == segmentId)) {
          continue;
        }
        await database.customStatement(
          "UPDATE jobs SET state = 'QUEUED', error_category = NULL, "
          'attempts = attempts + 1, updated_at_utc = ? WHERE id = ?',
          <Object?>[DateTime.now().millisecondsSinceEpoch, row.read<String>('id')],
        );
        return true;
      }
      return false;
    });
    if (retried) database.notifySemanticChange();
  }

  /// 人工 L1 修订：追加 USER 版本并设为默认；空白拒绝且不写。
  Future<void> editUserText(String segmentId, String text) async {
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', '空白编辑不得写入');
    }
    final String sessionId = await database.transaction(() async {
      final QueryRow? segment = await database.customSelect(
        'SELECT session_id, captured_start_ms, captured_end_ms, default_version_id '
        'FROM segments WHERE id = ?',
        variables: <Variable<Object>>[Variable<String>(segmentId)],
      ).getSingleOrNull();
      if (segment == null) throw StateError('未知转写段：$segmentId');
      final QueryRow count = await database.customSelect(
        "SELECT COUNT(*) AS n FROM versions WHERE segment_id = ? AND kind = 'USER'",
        variables: <Variable<Object>>[Variable<String>(segmentId)],
      ).getSingle();
      final String versionId = '$segmentId:u${count.read<int>('n') + 1}';
      final int now = DateTime.now().millisecondsSinceEpoch;
      await database.customStatement(
        'INSERT INTO versions (id, segment_id, kind, layer, text, parent_version_id, '
        'model_id, model_version, created_at_utc, finalized_at_utc, capture_start_ms, '
        "capture_end_ms, source_versions, source_set_hash) "
        "VALUES (?, ?, 'USER', 1, ?, ?, NULL, NULL, ?, ?, ?, ?, '[]', NULL)",
        <Object?>[
          versionId,
          segmentId,
          text,
          segment.readNullable<String>('default_version_id'),
          now,
          now,
          segment.read<int>('captured_start_ms'),
          segment.read<int>('captured_end_ms'),
        ],
      );
      await database.customStatement(
        'UPDATE segments SET default_version_id = ? WHERE id = ?',
        <Object?>[versionId, segmentId],
      );
      return segment.read<String>('session_id');
    });
    await _revalidate(sessionId);
    database.notifySemanticChange();
  }

  /// 撤销默认 USER 版本：回退其父版本（没有则最初 L0）；不删除历史行。
  Future<void> deleteUserText(String segmentId) async {
    final String? sessionId = await database.transaction(() async {
      final QueryRow? segment = await database.customSelect(
        'SELECT session_id, default_version_id FROM segments WHERE id = ?',
        variables: <Variable<Object>>[Variable<String>(segmentId)],
      ).getSingleOrNull();
      if (segment == null) return null;
      final String? defaultVersionId = segment.readNullable<String>('default_version_id');
      if (defaultVersionId == null) return null;
      final QueryRow? version = await database.customSelect(
        'SELECT kind, layer, parent_version_id FROM versions WHERE id = ?',
        variables: <Variable<Object>>[Variable<String>(defaultVersionId)],
      ).getSingleOrNull();
      if (version == null ||
          version.read<String>('kind') != VersionKind.user.wireName ||
          version.read<int>('layer') != SemanticLayer.l1.level) {
        return null;
      }
      String? parent = version.readNullable<String>('parent_version_id');
      if (parent == null) {
        final QueryRow? l0 = await database.customSelect(
          'SELECT id FROM versions WHERE segment_id = ? AND layer = 0 '
          'ORDER BY created_at_utc, id LIMIT 1',
          variables: <Variable<Object>>[Variable<String>(segmentId)],
        ).getSingleOrNull();
        parent = l0?.read<String>('id');
      }
      await database.customStatement(
        'UPDATE segments SET default_version_id = ? WHERE id = ?',
        <Object?>[parent, segmentId],
      );
      return segment.read<String>('session_id');
    });
    if (sessionId == null) return;
    await _revalidate(sessionId);
    database.notifySemanticChange();
  }

  Future<Set<String>> _activeSemanticSessions() => _querySessionIds(
        "SELECT DISTINCT session_id AS id FROM jobs WHERE state IN ('QUEUED', 'RUNNING')",
      );

  Future<Set<String>> _segmentSessions() =>
      _querySessionIds('SELECT DISTINCT session_id AS id FROM segments');

  Future<Set<String>> _querySessionIds(String sql) async => <String>{
        for (final QueryRow row in await database.customSelect(sql).get())
          row.read<String>('id'),
      };

  static (SourceVersionRef?, String?, int?) _upstreamOf(
    SemanticChain chain,
    ProcessingStage layer,
  ) =>
      switch (layer) {
        ProcessingStage.l1 => (chain.l0Source, chain.l0Text, chain.l0ReadyAtUtcMs),
        ProcessingStage.l2 => (chain.l1Source, chain.l1Text, chain.l1ReadyAtUtcMs),
        ProcessingStage.l3 => (chain.l2Source, chain.l2Text, chain.l2ReadyAtUtcMs),
        ProcessingStage.title => (chain.l1Source, chain.l1Text, chain.l1ReadyAtUtcMs),
      };

  List<SemanticInput> _eligible(SemanticSnapshot snapshot, ProcessingStage layer) {
    final List<SemanticInput> inputs = <SemanticInput>[];
    for (final SemanticChain chain in snapshot.chains) {
      final bool hasExisting = switch (layer) {
        ProcessingStage.l1 => chain.l1Text != null,
        ProcessingStage.l2 => chain.l2Text != null,
        ProcessingStage.l3 => chain.l3Text != null,
        ProcessingStage.title => false,
      };
      if (hasExisting) continue;
      final (SourceVersionRef? source, String? text, int? readyAtUtcMs) =
          _upstreamOf(chain, layer);
      if (source == null ||
          text == null ||
          (layer != ProcessingStage.title && text.trim().isEmpty)) {
        continue;
      }
      inputs.add(_input(chain, source, text, readyAtUtcMs));
    }
    return inputs;
  }

  SemanticInput _input(
    SemanticChain chain,
    SourceVersionRef source,
    String text,
    int? readyAtUtcMs,
  ) =>
      SemanticInput(
        segmentId: chain.segment.id,
        source: source,
        text: text,
        readyAtUtcMs: readyAtUtcMs ?? 0,
        capturedEndMs: chain.segment.capturedEndMs,
      );

  List<SemanticInput> _pending(SemanticSnapshot snapshot, ProcessingStage layer) {
    if (layer == ProcessingStage.title) {
      if (snapshot.validTitle != null) return const <SemanticInput>[];
      final List<SourceVersionRef> core = snapshot.effectiveL1Sources;
      if (core.isEmpty) return const <SemanticInput>[];
      final List<SemanticInput> inputs = _eligible(snapshot, layer);
      return _blockedByJobs(snapshot, layer, core, inputs)
          ? const <SemanticInput>[]
          : inputs;
    }
    final List<SemanticInput> inputs = _eligible(snapshot, layer);
    final List<SemanticInput> open = <SemanticInput>[];
    for (final SemanticInput input in inputs) {
      if (_blockedByJobs(snapshot, layer, <SourceVersionRef>[input.source],
          <SemanticInput>[input])) {
        continue;
      }
      open.add(input);
    }
    return open;
  }

  bool _blockedByJobs(
    SemanticSnapshot snapshot,
    ProcessingStage stage,
    List<SourceVersionRef> core,
    List<SemanticInput> inputs,
  ) {
    for (final SemanticJobRecord job in snapshot.jobs) {
      if (job.layer != stage.persistedLayer) continue;
      if (stage == ProcessingStage.title) {
        if (!matchesSources(job.sourceVersions, core, snapshot.speakerVersions)) {
          continue;
        }
      } else {
        bool sameSources = true;
        for (final SemanticInput input in inputs) {
          final SemanticInput? stored = _jobInputOf(job, input.segmentId);
          if (stored == null || stored.source != input.source) {
            sameSources = false;
            break;
          }
        }
        if (!sameSources) continue;
        if (!_identityCurrent(snapshot, job.sourceVersions.skip(job.inputs.length))) {
          continue;
        }
      }
      if (job.isActive || job.isFailed) return true;
    }
    return false;
  }

  static bool _identityCurrent(
    SemanticSnapshot snapshot,
    Iterable<SourceVersionRef> dependencies,
  ) {
    for (final SourceVersionRef dependency in dependencies) {
      if (snapshot.speakerVersions[dependency.sourceId] != dependency.versionId) {
        return false;
      }
    }
    return true;
  }

  SemanticInput? _jobInputOf(SemanticJobRecord job, String segmentId) {
    for (final SemanticInput input in job.inputs) {
      if (input.segmentId == segmentId) return input;
    }
    return null;
  }

  static SourceVersionRef? _upstreamSource(
    SemanticChain chain,
    ProcessingStage stage,
  ) =>
      _upstreamOf(chain, stage).$1;

  static bool _orderedL1Matches(
    List<SourceVersionRef> ordered,
    List<SemanticInput> inputs, {
    required bool exact,
  }) {
    if (exact ? inputs.length != ordered.length : inputs.length > ordered.length) {
      return false;
    }
    for (int index = 0; index < inputs.length; index++) {
      if (inputs[index].segmentId != ordered[index].sourceId) return false;
    }
    return true;
  }

  bool _inputsStillCurrent(SemanticSnapshot snapshot, SemanticBatch batch) {
    if (batch.layer == ProcessingStage.title &&
        !_orderedL1Matches(snapshot.effectiveL1Sources, batch.inputs, exact: false)) {
      return false;
    }
    for (final SemanticInput input in batch.inputs) {
      final SemanticChain? chain = _chainOf(snapshot, input.segmentId);
      if (chain == null) return false;
      if (_upstreamSource(chain, batch.layer) != input.source) return false;
    }
    return _identityCurrent(snapshot, batch.identityDependencies);
  }

  /// 把批内 sourceIndex 引用解析为持久化来源身份与正文范围。
  static List<ArtifactCitation> _artifactCitations(
    SemanticBatch batch,
    SemanticOutput output,
  ) =>
      <ArtifactCitation>[
        for (final SemanticCitation citation in output.citations)
          ArtifactCitation(
            sourceId: batch.inputs[citation.sourceIndex].source.sourceId,
            versionId: batch.inputs[citation.sourceIndex].source.versionId,
            startChar: citation.start,
            endChar: citation.end,
          ),
      ];

  bool _outputsValid(SemanticBatch batch, List<SemanticOutput> outputs) {
    if (batch.layer == ProcessingStage.title) {
      if (outputs.length != 1 || outputs.single.segmentId != batch.sessionId) {
        return false;
      }
    } else {
      if (outputs.length != batch.inputs.length) return false;
      for (int index = 0; index < outputs.length; index++) {
        if (outputs[index].segmentId != batch.inputs[index].segmentId) return false;
      }
    }
    for (int index = 0; index < outputs.length; index++) {
      final SemanticOutput output = outputs[index];
      final bool needsCitations = batch.layer != ProcessingStage.l1;
      if (needsCitations && output.citations.isEmpty) return false;
      for (final SemanticCitation citation in output.citations) {
        if (citation.sourceIndex < 0 || citation.sourceIndex >= batch.inputs.length) {
          return false;
        }
        if (batch.layer != ProcessingStage.title && citation.sourceIndex != index) {
          return false;
        }
        if (citation.end > batch.inputs[citation.sourceIndex].text.length) return false;
      }
    }
    return true;
  }

  Future<void> _writeTitle(
    SemanticBatch batch,
    String artifactId,
    String text,
    int generatedAtUtcMs,
  ) =>
      database.customStatement(
        'INSERT INTO titles (session_id, placeholder, latest_title, latest_version_id, '
        'source_versions, source_set_hash, generated_at_utc) '
        "VALUES (?, (SELECT COALESCE(placeholder_title, '录音') FROM sessions WHERE id = ?), "
        '?, ?, ?, ?, ?) ON CONFLICT(session_id) DO UPDATE SET '
        'latest_title = excluded.latest_title, '
        'latest_version_id = excluded.latest_version_id, '
        'source_versions = excluded.source_versions, '
        'source_set_hash = excluded.source_set_hash, '
        'generated_at_utc = excluded.generated_at_utc',
        <Object?>[
          batch.sessionId,
          batch.sessionId,
          text,
          artifactId,
          jsonEncode(batch.sourceSet.toJson()),
          batch.sourceSetHash,
          generatedAtUtcMs,
        ],
      );

  Future<void> _revalidate(String sessionId) async {
    final SemanticSnapshot snapshot = await projection.load(sessionId);
    for (final SemanticArtifactRecord artifact in snapshot.artifacts) {
      if (!artifact.isReady) continue;
      final List<SourceVersionRef> expected = _expectedCore(snapshot, artifact);
      if (expected.isNotEmpty &&
          matchesSources(artifact.sourceVersions, expected, snapshot.speakerVersions)) {
        continue;
      }
      await database.customStatement(
        'UPDATE artifacts SET state = ? WHERE id = ?',
        <Object?>[ArtifactState.stale.wireName, artifact.id],
      );
      if (artifact.layer == ProcessingStage.title.persistedLayer) {
        await database.customStatement(
          'UPDATE titles SET latest_title = NULL, latest_version_id = NULL, '
          'source_versions = NULL, source_set_hash = NULL, generated_at_utc = NULL '
          'WHERE session_id = ? AND latest_version_id = ?',
          <Object?>[sessionId, artifact.id],
        );
      }
    }
    for (final SemanticJobRecord job in snapshot.jobs) {
      if (!job.isActive) continue;
      if (!_jobStillCurrent(snapshot, job)) {
        await _closeJob(job.id, JobState.superseded, 'SOURCE_CHANGED');
      }
    }
  }

  List<SourceVersionRef> _expectedCore(
    SemanticSnapshot snapshot,
    SemanticArtifactRecord artifact,
  ) {
    final ProcessingStage? stage = artifact.stage;
    if (stage == null) return const <SourceVersionRef>[];
    if (stage == ProcessingStage.title) return snapshot.effectiveL1Sources;
    final String? segmentId = artifact.segmentId;
    if (segmentId == null) return const <SourceVersionRef>[];
    final SemanticChain? chain = _chainOf(snapshot, segmentId);
    if (chain == null) return const <SourceVersionRef>[];
    final SourceVersionRef? source = _upstreamSource(chain, stage);
    return source == null ? const <SourceVersionRef>[] : <SourceVersionRef>[source];
  }

  bool _jobStillCurrent(SemanticSnapshot snapshot, SemanticJobRecord job) {
    if (job.inputs.isEmpty) return false;
    final ProcessingStage? stage = job.stage;
    if (stage == ProcessingStage.title) {
      final List<SourceVersionRef> core = snapshot.effectiveL1Sources;
      if (core.isEmpty) return false;
      if (!_orderedL1Matches(core, job.inputs, exact: true)) return false;
      return matchesSources(job.sourceVersions, core, snapshot.speakerVersions);
    }
    if (stage == null) return false;
    final List<SourceVersionRef> core = <SourceVersionRef>[];
    for (final SemanticInput input in job.inputs) {
      final SemanticChain? chain = _chainOf(snapshot, input.segmentId);
      if (chain == null) return false;
      final SourceVersionRef? current = _upstreamSource(chain, stage);
      if (current == null || current != input.source) return false;
      core.add(current);
    }
    return matchesSources(job.sourceVersions, core, snapshot.speakerVersions);
  }

  SemanticChain? _chainOf(SemanticSnapshot snapshot, String segmentId) {
    for (final SemanticChain chain in snapshot.chains) {
      if (chain.segment.id == segmentId) return chain;
    }
    return null;
  }

  Future<void> _closeJob(
    String jobId,
    JobState state,
    String? errorCategory, {
    int? updatedAtUtcMs,
  }) =>
      database.customStatement(
        "UPDATE jobs SET state = ?, error_category = ?, updated_at_utc = ? "
        "WHERE id = ? AND state IN ('QUEUED', 'RUNNING')",
        <Object?>[
          state.wireName,
          errorCategory,
          updatedAtUtcMs ?? DateTime.now().millisecondsSinceEpoch,
          jobId,
        ],
      );

  SemanticBatch _batchFromRow(QueryRow row) {
    final ProcessingStage? stage =
        ProcessingStage.fromPersistedLayer(row.read<int>('layer'));
    if (stage == null) throw StateError('任务层号非法：${row.read<int>('layer')}');
    return SemanticBatch(
      sessionId: row.read<String>('session_id'),
      layer: stage,
      inputs: decodeInputs(row.read<String>('inputs')),
      model: row.read<String>('model'),
      promptVersion: row.read<String>('prompt_version'),
      idempotencyKey: row.read<String>('idempotency_key'),
      userInitiated: row.read<bool>('user_initiated'),
      endpointIdentity: row.read<String>('endpoint_identity'),
      identityDependencies: decodeSourceRefs(row.read<String>('identity_dependencies')),
    );
  }
}
