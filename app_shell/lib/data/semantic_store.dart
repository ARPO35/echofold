/// 分层语义任务的持久化存储：待批来源、队列、批提交与依赖失效。
///
/// 全部方法挂在同一个 [EchoDatabase] 上，和证据、版本共用事务；调度者只通过本类读写，
/// 不直接等待 HTTP。有效性判定复用 [SemanticProjection]：按存储的有序来源逐项比较当前
/// 有效上游，不另造哈希。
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
///
/// 同一 [snapshot] 支撑各层待批来源、标题资格、GAP/序数分组与说话人身份来源；
/// 待批来源按层惰性计算并缓存。只在一次规划轮内使用，不得跨轮保留。
/// 本对象不参与写协议：入队/领取仍按原持久规则记录来源，来源是否仍有效由
/// 提交与下游失效路径按数据库当前状态重新校验。
final class SemanticPlanSnapshot {
  SemanticPlanSnapshot._(this.snapshot, this._pendingFor);

  final SemanticSnapshot snapshot;
  final List<SemanticInput> Function(ProcessingStage stage) _pendingFor;
  final Map<ProcessingStage, List<SemanticInput>> _pendingByStage =
      <ProcessingStage, List<SemanticInput>>{};

  String get sessionId => snapshot.sessionId;

  /// 该层当前可进入请求的待批来源；同一快照内只计算一次。
  List<SemanticInput> pending(ProcessingStage stage) =>
      _pendingByStage.putIfAbsent(stage, () => _pendingFor(stage));
}

/// 分层语义的调度与持久化入口。
final class SemanticStore {
  SemanticStore(this.database) : projection = SemanticProjection(database);

  final EchoDatabase database;
  final SemanticProjection projection;

  /// 同一会话同时排队 + 运行中的任务上限。
  static const int queueCapacity = 32;

  /// 影响调度的已提交变化；订阅者据此重新计算待批来源。
  Stream<void> get changes => database.semanticChanges;

  /// 当前会话该层尚未成功处理、可进入请求的有效输入，按 ordinal 排列。
  Future<List<SemanticInput>> pending(
    String sessionId,
    ProcessingStage layer,
  ) async {
    final SemanticSnapshot snapshot = await projection.load(sessionId);
    return _pending(snapshot, layer);
  }

  /// 读取一次规划用的会话快照：投影只加载一次，各层待批、标题资格、分组与
  /// 身份来源共用；调用方不得跨轮缓存。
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
      final int capturedThrough = batch.inputs
          .map((SemanticInput input) => input.capturedEndMs)
          .reduce(max);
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
          jsonEncode(
            batch.inputs.map((SemanticInput input) => input.toJson()).toList(),
          ),
          capturedThrough,
          batch.endpointIdentity,
          batch.userInitiated ? 1 : 0,
          jsonEncode(
            batch.identityDependencies
                .map((SourceVersionRef ref) => ref.toJson())
                .toList(),
          ),
          readyAt,
        ],
      );
      return true;
    });
    if (stored) database.notifySemanticChange();
    return stored;
  }

  /// 原子领取最早就绪的任务：QUEUED → RUNNING；无任务返回 `null`。
  Future<SemanticBatch?> claimNext() async {
    final SemanticBatch? batch = await database.transaction(() async {
      final QueryRow? row = await database.customSelect(
        "SELECT * FROM jobs WHERE state = 'QUEUED' "
        'ORDER BY ready_at_utc, '
        "CASE WHEN layer = ${ProcessingStage.title.persistedLayer} THEN 0 ELSE 1 END, "
        'created_at_utc, layer, id LIMIT 1',
      ).getSingleOrNull();
      if (row == null) return null;
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int updated = await database.customUpdate(
        "UPDATE jobs SET state = 'RUNNING', updated_at_utc = ? "
        "WHERE id = ? AND state = 'QUEUED'",
        variables: <Variable<Object>>[
          Variable<int>(now),
          Variable<String>(row.read<String>('id')),
        ],
      );
      if (updated == 0) return null;
      return _batchFromRow(row);
    });
    if (batch != null) database.notifySemanticChange();
    return batch;
  }

  /// 原子领取指定幂等键的 QUEUED 任务；只用于用户显式触发、需要立即执行并回报结果的路径。
  Future<SemanticBatch?> claimByKey(String idempotencyKey) async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final SemanticBatch? batch = await database.transaction(() async {
      final QueryRow? row = await database.customSelect(
        "SELECT * FROM jobs WHERE id = ? AND state = 'QUEUED'",
        variables: <Variable<Object>>[Variable<String>(idempotencyKey)],
      ).getSingleOrNull();
      if (row == null) return null;
      final int updated = await database.customUpdate(
        "UPDATE jobs SET state = 'RUNNING', updated_at_utc = ? "
        "WHERE id = ? AND state = 'QUEUED'",
        variables: <Variable<Object>>[
          Variable<int>(now),
          Variable<String>(idempotencyKey),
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
        final String artifactId = isTitle
            ? 'art:${batch.idempotencyKey}'
            : 'art:${batch.idempotencyKey}:${output.segmentId}';
        // 逐段产物的来源只记录该段自己的上游 + 身份版本；标题记录整批来源。
        // 这样阅读投影可以逐项比较每段当前上游，而不被同批其他段污染。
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
            jsonEncode(
              output.citations
                  .map((SemanticCitation citation) => citation.toJson())
                  .toList(),
            ),
          ],
        );
        if (isTitle) {
          await _writeTitle(batch, artifactId, output.text, now);
        }
      }
      await _closeJob(
        batch.idempotencyKey,
        JobState.succeeded,
        null,
        updatedAtUtcMs: now,
      );
      return true;
    });
    await _revalidate(batch.sessionId);
    database.notifySemanticChange();
    if (accepted && batch.layer == ProcessingStage.title) {
      database.notifyTitleChange();
    }
    return accepted;
  }

  /// 终态失败；不循环重排，只有显式重试或来源/配置身份变化才会再次安排。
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

  /// 崩溃恢复：未提交的 RUNNING 任务回到待调度（可重建 batch）。
  Future<void> recoverJobs() async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    await database.customUpdate(
      "UPDATE jobs SET state = 'QUEUED', updated_at_utc = ? WHERE state = 'RUNNING'",
      variables: <Variable<Object>>[Variable<int>(now)],
    );
    database.notifySemanticChange();
  }

  /// 有有效待处理输入或未终态任务的会话。
  Future<List<String>> schedulableSessions() async {
    final Set<String> sessions = await _activeSemanticSessions();
    for (final String sessionId in await _segmentSessions()) {
      if (sessions.contains(sessionId)) continue;
      final SemanticSnapshot snapshot = await projection.load(sessionId);
      for (final ProcessingStage stage in ProcessingStage.values) {
        if (_pending(snapshot, stage).isNotEmpty) {
          sessions.add(sessionId);
          break;
        }
      }
    }
    final List<String> result = sessions.toList()..sort();
    return result;
  }

  /// 逐个会话读取只读规划快照并交给 [visit]；同一时刻最多持有一份快照。
  ///
  /// 有活动任务的会话总会访问；其余会话只有存在任一层待批来源时才访问。
  /// 按会话 ID 排序以保证调度顺序稳定；只在单轮内使用，不跨轮缓存。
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

  /// 沿来源依赖重新校验整会话：无效产物 STALE、失效任务作废、相关标题清除。
  /// 供人工编辑、重识别与说话人修订在提交后调用。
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
        final List<SemanticInput> inputs = _parseInputs(row.read<String>('inputs'));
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
      if (segment == null) {
        throw StateError('未知转写段：$segmentId');
      }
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

  // ---- 内部 ----

  /// 排队或运行中的任务所属会话；这些会话即使暂无新待批来源也要继续调度。
  Future<Set<String>> _activeSemanticSessions() async {
    final Set<String> sessions = <String>{};
    final List<QueryRow> rows = await database.customSelect(
      "SELECT DISTINCT session_id AS id FROM jobs WHERE state IN ('QUEUED', 'RUNNING')",
    ).get();
    for (final QueryRow row in rows) {
      sessions.add(row.read<String>('id'));
    }
    return sessions;
  }

  /// 有段记录的会话；是否真正可调度由调用方按待批来源判断。
  Future<Set<String>> _segmentSessions() async {
    final Set<String> sessions = <String>{};
    final List<QueryRow> rows = await database.customSelect(
      'SELECT DISTINCT session_id AS id FROM segments',
    ).get();
    for (final QueryRow row in rows) {
      sessions.add(row.read<String>('id'));
    }
    return sessions;
  }

  /// 可进入请求的有效输入；不考虑任务占位（供 commit 复核）。
  List<SemanticInput> _eligible(SemanticSnapshot snapshot, ProcessingStage layer) {
    switch (layer) {
      case ProcessingStage.title:
        final List<SemanticInput> titleInputs = <SemanticInput>[];
        for (final SemanticChain chain in snapshot.chains) {
          if (chain.l1Source == null || chain.l1Text == null) continue;
          titleInputs.add(_input(chain, chain.l1Source!, chain.l1Text!, chain.l1ReadyAtUtcMs));
        }
        return titleInputs;
      case ProcessingStage.l1:
        final List<SemanticInput> l1Inputs = <SemanticInput>[];
        for (final SemanticChain chain in snapshot.chains) {
          if (chain.l1Text != null) continue;
          final SourceVersionRef? source = chain.l0Source;
          final String? text = chain.l0Text;
          if (source == null || text == null || text.trim().isEmpty) continue;
          l1Inputs.add(_input(chain, source, text, chain.l0ReadyAtUtcMs));
        }
        return l1Inputs;
      case ProcessingStage.l2:
        final List<SemanticInput> l2Inputs = <SemanticInput>[];
        for (final SemanticChain chain in snapshot.chains) {
          if (chain.l2Text != null) continue;
          final SourceVersionRef? source = chain.l1Source;
          final String? text = chain.l1Text;
          if (source == null || text == null || text.trim().isEmpty) continue;
          l2Inputs.add(_input(chain, source, text, chain.l1ReadyAtUtcMs));
        }
        return l2Inputs;
      case ProcessingStage.l3:
        final List<SemanticInput> l3Inputs = <SemanticInput>[];
        for (final SemanticChain chain in snapshot.chains) {
          if (chain.l3Text != null) continue;
          final SourceVersionRef? source = chain.l2Source;
          final String? text = chain.l2Text;
          if (source == null || text == null || text.trim().isEmpty) continue;
          l3Inputs.add(_input(chain, source, text, chain.l2ReadyAtUtcMs));
        }
        return l3Inputs;
    }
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
      if (_blockedByJobs(snapshot, layer, <SourceVersionRef>[input.source], <SemanticInput>[input])) {
        continue;
      }
      open.add(input);
    }
    return open;
  }

  /// 已排队/在跑，或有源未变的终态失败（等待显式重试）时，该输入不再重复安排。
  ///
  /// 标题任务覆盖整批 L1 来源，仍按整批 [matchesSources] 比较；其他层的任务可能
  /// 分组覆盖多个段，[job.sourceVersions] 含整组输入来源，不能拿单个输入的核心
  /// 来源去整批匹配。改为逐段对齐：任务里同 segmentId 的输入来源必须完全相等，
  /// 且来源集尾部的身份依赖仍是当前说话人版本。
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
        bool sameIdentity = true;
        for (final SourceVersionRef dependency
            in job.sourceVersions.skip(job.inputs.length)) {
          if (snapshot.speakerVersions[dependency.sourceId] != dependency.versionId) {
            sameIdentity = false;
            break;
          }
        }
        if (!sameIdentity) continue;
      }
      if (job.isActive || job.isFailed) return true;
    }
    return false;
  }

  /// 任务内覆盖 [segmentId] 的输入；分组任务按段对齐时使用。
  SemanticInput? _jobInputOf(SemanticJobRecord job, String segmentId) {
    for (final SemanticInput input in job.inputs) {
      if (input.segmentId == segmentId) return input;
    }
    return null;
  }

  bool _inputsStillCurrent(SemanticSnapshot snapshot, SemanticBatch batch) {
    if (batch.layer == ProcessingStage.title) {
      final List<SourceVersionRef> ordered = snapshot.effectiveL1Sources;
      if (batch.inputs.length > ordered.length) return false;
      for (int index = 0; index < batch.inputs.length; index++) {
        if (batch.inputs[index].segmentId != ordered[index].sourceId) return false;
      }
    }
    for (final SemanticInput input in batch.inputs) {
      final SemanticChain? chain = _chainOf(snapshot, input.segmentId);
      if (chain == null) return false;
      final SourceVersionRef? current = switch (batch.layer) {
        ProcessingStage.l1 => chain.l0Source,
        ProcessingStage.l2 => chain.l1Source,
        ProcessingStage.l3 => chain.l2Source,
        ProcessingStage.title => chain.l1Source,
      };
      if (current != input.source) return false;
    }
    for (final SourceVersionRef dependency in batch.identityDependencies) {
      if (snapshot.speakerVersions[dependency.sourceId] != dependency.versionId) {
        return false;
      }
    }
    return true;
  }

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
  ) async {
    await database.customStatement(
      'INSERT INTO titles (session_id, placeholder, latest_title, '
      'latest_version_id, source_versions, source_set_hash, generated_at_utc) '
      "VALUES (?, (SELECT COALESCE(placeholder_title, '录音') FROM sessions WHERE id = ?), "
      '?, ?, ?, ?, ?) '
      'ON CONFLICT(session_id) DO UPDATE SET '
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
  }

  /// 逐项重新校验本会话产物与排队任务：来源不再一致的产物 STALE、任务 SUPERSEDED。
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
          'source_versions = NULL, source_set_hash = NULL, '
          'generated_at_utc = NULL WHERE session_id = ? AND latest_version_id = ?',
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

  /// 产物按层推导当前有效上游核心来源；空列表表示无法成立（应失效）。
  List<SourceVersionRef> _expectedCore(
    SemanticSnapshot snapshot,
    SemanticArtifactRecord artifact,
  ) {
    if (artifact.layer == ProcessingStage.title.persistedLayer) {
      return snapshot.effectiveL1Sources;
    }
    final String? segmentId = artifact.segmentId;
    if (segmentId == null) return const <SourceVersionRef>[];
    final SemanticChain? chain = _chainOf(snapshot, segmentId);
    if (chain == null) return const <SourceVersionRef>[];
    final SourceVersionRef? source;
    if (artifact.layer == ProcessingStage.l1.persistedLayer) {
      source = chain.l0Source;
    } else if (artifact.layer == ProcessingStage.l2.persistedLayer) {
      source = chain.l1Source;
    } else if (artifact.layer == ProcessingStage.l3.persistedLayer) {
      source = chain.l2Source;
    } else {
      source = null;
    }
    return source == null ? const <SourceVersionRef>[] : <SourceVersionRef>[source];
  }

  bool _jobStillCurrent(SemanticSnapshot snapshot, SemanticJobRecord job) {
    if (job.inputs.isEmpty) return false;
    if (job.stage == ProcessingStage.title) {
      final List<SourceVersionRef> core = snapshot.effectiveL1Sources;
      if (core.isEmpty) return false;
      if (job.inputs.length != core.length) return false;
      for (int index = 0; index < core.length; index++) {
        if (job.inputs[index].segmentId != core[index].sourceId) return false;
      }
      return matchesSources(job.sourceVersions, core, snapshot.speakerVersions);
    }
    final List<SourceVersionRef> core = <SourceVersionRef>[];
    for (final SemanticInput input in job.inputs) {
      final SemanticChain? chain = _chainOf(snapshot, input.segmentId);
      if (chain == null) return false;
      final SourceVersionRef? current = switch (job.stage) {
        ProcessingStage.l1 => chain.l0Source,
        ProcessingStage.l2 => chain.l1Source,
        ProcessingStage.l3 => chain.l2Source,
        ProcessingStage.title || null => null,
      };
      if (current != input.source) return false;
      core.add(current!);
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
    final ProcessingStage? stage = ProcessingStage.fromPersistedLayer(row.read<int>('layer'));
    if (stage == null) {
      throw StateError('任务层号非法：${row.read<int>('layer')}');
    }
    return SemanticBatch(
      sessionId: row.read<String>('session_id'),
      layer: stage,
      inputs: _parseInputs(row.read<String>('inputs')),
      model: row.read<String>('model'),
      promptVersion: row.read<String>('prompt_version'),
      idempotencyKey: row.read<String>('idempotency_key'),
      userInitiated: row.read<bool>('user_initiated'),
      endpointIdentity: row.read<String>('endpoint_identity'),
      identityDependencies: _parseSourceRefs(row.read<String>('identity_dependencies')),
    );
  }

  static List<SemanticInput> _parseInputs(String json) =>
      (jsonDecode(json) as List).map(SemanticInput.fromJson).toList(growable: false);

  static List<SourceVersionRef> _parseSourceRefs(String json) =>
      (jsonDecode(json) as List).map(SourceVersionRef.fromJson).toList(growable: false);
}