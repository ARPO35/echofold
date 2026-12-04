/// 会话语义链投影：把段、版本、产物与任务解析成“每段当前有效的 L0/L1/L2/L3”。
///
/// 有效性的唯一判据是**逐项比较存储的来源顺序**（[SourceVersionRef]，不另造哈希）：
/// 产物/任务记录的有序来源必须是“当前上游有效来源”加上仍然有效的说话人身份版本；
/// 任一版本或顺序变化即视为失效。分层调度（`SemanticStore`）与阅读投影
/// （`TranscriptStore.watchSemanticSegments`）共用本文件，避免两套判定。
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import '../app/app_contract.dart';
import '../domain/models.dart';
import '../domain/semantic_processing.dart';
import 'echo_database.dart';

/// 先订阅触发流再读首帧，订阅期间的提交不会丢；读期间到来的触发合并成一次重读。
Stream<T> watchQueries<T>(
  Future<T> Function() read,
  List<Stream<void>> triggers,
) {
  final StreamController<T> controller = StreamController<T>();
  final List<StreamSubscription<void>> subscriptions = <StreamSubscription<void>>[];
  bool reading = false;
  bool dirty = false;
  bool closed = false;

  Future<void> pump() async {
    if (closed) return;
    if (reading) {
      dirty = true;
      return;
    }
    reading = true;
    try {
      do {
        dirty = false;
        final T value = await read();
        if (closed) return;
        controller.add(value);
      } while (dirty);
    } catch (error, stackTrace) {
      if (!closed) controller.addError(error, stackTrace);
    } finally {
      reading = false;
    }
  }

  controller.onListen = () {
    for (final Stream<void> trigger in triggers) {
      subscriptions.add(trigger.listen((_) => pump()));
    }
    pump();
  };
  controller.onCancel = () async {
    closed = true;
    for (final StreamSubscription<void> subscription in subscriptions) {
      await subscription.cancel();
    }
  };
  return controller.stream;
}

/// 一段的语义链：有效来源与文字，按层从证据到折叠。
final class SemanticChain {
  SemanticChain({
    required this.segment,
    this.l0Text,
    this.l0Source,
    this.l0ReadyAtUtcMs,
    this.l0EvidenceText,
    this.l1Text,
    this.l1Source,
    this.l1ReadyAtUtcMs,
    this.l1FromUser = false,
    this.l2Text,
    this.l2Source,
    this.l2ReadyAtUtcMs,
    this.l3Text,
  });

  final TranscriptSegment segment;

  /// 有效 L0 文字；GAP 在被成功重识别出文字前为 `null`。
  final String? l0Text;

  /// 不可变原始证据文字：FINAL 为来源 final_sources 原文按顺序拼接，GAP 为字面缺口。
  /// 重识别只产生新的 L0 版本，不回写这里。
  final String? l0EvidenceText;

  /// 有效 L0 来源版本引用；GAP 无重识别版本时为 `null`。
  final SourceVersionRef? l0Source;
  final int? l0ReadyAtUtcMs;

  /// 有效 L1（USER 优先，否则 READY AI 产物）。
  final String? l1Text;
  final SourceVersionRef? l1Source;
  final int? l1ReadyAtUtcMs;

  /// 有效 L1 是否来自人工编辑；人工 L1 不被 AI 覆盖。
  final bool l1FromUser;

  /// 有效 L2/L3：READY 产物且来源与当前上游逐项一致。
  final String? l2Text;
  final SourceVersionRef? l2Source;
  final int? l2ReadyAtUtcMs;
  final String? l3Text;

  int get ordinal => segment.ordinal;

  bool get isGap => segment.isGap;

  /// 当前可见文字所在的层。
  SemanticLayer get visibleLayer {
    if (l3Text != null) return SemanticLayer.l3;
    if (l2Text != null) return SemanticLayer.l2;
    if (l1Text != null) return SemanticLayer.l1;
    return SemanticLayer.l0;
  }

  /// 已折叠：可见文字来自更深的折叠层（L2/L3）而非完整 L1。
  bool get isFolded => visibleLayer.level >= SemanticLayer.l2.level;
}

/// 一条持久化产物（只读投影）。
final class SemanticArtifactRecord {
  const SemanticArtifactRecord({
    required this.id,
    required this.layer,
    required this.state,
    required this.text,
    required this.sourceVersions,
    required this.createdAtUtcMs,
    this.segmentId,
  });

  final String id;
  final String? segmentId;
  final int layer;
  final String state;
  final String text;
  final List<SourceVersionRef> sourceVersions;
  final int createdAtUtcMs;

  bool get isReady => state == ArtifactState.ready.wireName;

  ProcessingStage? get stage => ProcessingStage.fromPersistedLayer(layer);
}

/// 一条持久化任务（只读投影）。
final class SemanticJobRecord {
  const SemanticJobRecord({
    required this.id,
    required this.layer,
    required this.state,
    required this.inputs,
    required this.sourceVersions,
    required this.updatedAtUtcMs,
  });

  final String id;
  final int layer;
  final String state;
  final List<SemanticInput> inputs;
  final List<SourceVersionRef> sourceVersions;
  final int updatedAtUtcMs;

  bool get isActive =>
      state == JobState.queued.wireName || state == JobState.running.wireName;

  bool get isFailed => state == JobState.failed.wireName;

  bool covers(String segmentId) =>
      inputs.any((SemanticInput input) => input.segmentId == segmentId);

  ProcessingStage? get stage => ProcessingStage.fromPersistedLayer(layer);
}

/// 一次会话投影的完整只读快照。
final class SemanticSnapshot {
  const SemanticSnapshot({
    required this.sessionId,
    required this.chains,
    required this.artifacts,
    required this.jobs,
    required this.speakerVersions,
  });

  final String sessionId;
  final List<SemanticChain> chains;
  final List<SemanticArtifactRecord> artifacts;
  final List<SemanticJobRecord> jobs;

  /// 说话人来源 ID → 当前有效版本 ID。
  final Map<String, String> speakerVersions;

  /// 按 ordinal 的有效 L1 来源；标题与 L2 的规范输入顺序。
  List<SourceVersionRef> get effectiveL1Sources => <SourceVersionRef>[
        for (final SemanticChain chain in chains)
          if (chain.l1Source != null) chain.l1Source!,
      ];

  /// 当前有效标题产物：READY、来源与当前 L1 集逐项一致（顺序保留）。
  SemanticArtifactRecord? get validTitle {
    final List<SourceVersionRef> expected = effectiveL1Sources;
    if (expected.isEmpty) return null;
    SemanticArtifactRecord? latest;
    for (final SemanticArtifactRecord artifact in artifacts) {
      if (artifact.layer != ProcessingStage.title.persistedLayer || !artifact.isReady) {
        continue;
      }
      if (!matchesSources(artifact.sourceVersions, expected, speakerVersions)) continue;
      if (latest == null || artifact.createdAtUtcMs >= latest.createdAtUtcMs) {
        latest = artifact;
      }
    }
    return latest;
  }
}

/// 逐项比较：前 [core] 个来源必须与存储顺序、ID、版本、类型完全一致；
/// 之后的来源只允许是当前仍然有效的说话人身份版本。
bool matchesSources(
  List<SourceVersionRef> stored,
  List<SourceVersionRef> core,
  Map<String, String> speakerVersions,
) {
  if (stored.length < core.length) return false;
  final Set<String> coreIds = <String>{};
  for (int index = 0; index < core.length; index++) {
    if (stored[index] != core[index]) return false;
    coreIds.add(core[index].sourceId);
  }
  for (int index = core.length; index < stored.length; index++) {
    final SourceVersionRef ref = stored[index];
    if (coreIds.contains(ref.sourceId)) return false;
    if (speakerVersions[ref.sourceId] != ref.versionId) return false;
  }
  return true;
}

/// 把会话当前有效状态解析成投影；所有查询只读。
final class SemanticProjection {
  SemanticProjection(this.database);

  final EchoDatabase database;

  Future<SemanticSnapshot> load(String sessionId) async =>
      (await _loadWithIndexes(sessionId)).snapshot;

  /// 一次读取同时产出快照与索引：阅读视图直接复用，避免二次建表。
  Future<_LoadedProjection> _loadWithIndexes(String sessionId) async {
    final List<QueryRow> segmentRows = await database.customSelect(
      'SELECT id, session_id, ordinal, kind, source_final_ids, captured_start_ms, '
      'captured_end_ms, chunk_ids, gap_reason, default_version_id FROM segments '
      'WHERE session_id = ? ORDER BY ordinal',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> versionRows = await database.customSelect(
      'SELECT v.id, v.segment_id, v.kind, v.layer, v.text, v.parent_version_id, '
      'v.created_at_utc FROM versions v JOIN segments s ON s.id = v.segment_id '
      'WHERE s.session_id = ? ORDER BY v.rowid',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> artifactRows = await database.customSelect(
      'SELECT id, segment_id, layer, state, text, source_versions, created_at_utc '
      'FROM artifacts WHERE session_id = ? ORDER BY created_at_utc, id',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> jobRows = await database.customSelect(
      'SELECT id, layer, state, inputs, source_versions, updated_at_utc FROM jobs '
      'WHERE session_id = ? ORDER BY updated_at_utc, id',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> finalRows = await database.customSelect(
      'SELECT id, text FROM final_sources WHERE session_id = ?',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final List<QueryRow> speakerRows = await database.customSelect(
      'SELECT target_id, kind, MAX(id) AS id FROM speaker_edits WHERE session_id = ? '
      'GROUP BY target_id, kind',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
    ).get();

    final Map<String, String> speakerVersions = <String, String>{
      for (final QueryRow row in speakerRows)
        '$sessionId:${row.read<String>('kind')}:${row.read<String>('target_id')}':
            'speaker-edit:${row.read<int>('id')}',
    };

    final Map<String, String> finalTexts = <String, String>{
      for (final QueryRow row in finalRows) row.read<String>('id'): row.read<String>('text'),
    };

    final Map<String, List<_VersionRecord>> versionsBySegment =
        <String, List<_VersionRecord>>{};
    for (final QueryRow row in versionRows) {
      final _VersionRecord version = _VersionRecord(
        id: row.read<String>('id'),
        segmentId: row.read<String>('segment_id'),
        kind: row.read<String>('kind'),
        layer: row.read<int>('layer'),
        text: row.read<String>('text'),
        createdAtUtcMs: row.read<int>('created_at_utc'),
      );
      (versionsBySegment[version.segmentId] ??= <_VersionRecord>[]).add(version);
    }

    final List<SemanticArtifactRecord> artifacts = <SemanticArtifactRecord>[
      for (final QueryRow row in artifactRows)
        SemanticArtifactRecord(
          id: row.read<String>('id'),
          segmentId: row.readNullable<String>('segment_id'),
          layer: row.read<int>('layer'),
          state: row.read<String>('state'),
          text: row.read<String>('text'),
          sourceVersions: _sourceRefs(row.read<String>('source_versions')),
          createdAtUtcMs: row.read<int>('created_at_utc'),
        ),
    ];

    final List<SemanticJobRecord> jobs = <SemanticJobRecord>[
      for (final QueryRow row in jobRows)
        SemanticJobRecord(
          id: row.read<String>('id'),
          layer: row.read<int>('layer'),
          state: row.read<String>('state'),
          inputs: _parsedInputs(row.read<String>('inputs')),
          sourceVersions: _sourceRefs(row.read<String>('source_versions')),
          updatedAtUtcMs: row.read<int>('updated_at_utc'),
        ),
    ];

    final _ProjectionIndexes indexes = _buildIndexes(artifacts, jobs);

    final List<SemanticChain> chains = <SemanticChain>[];
    for (final QueryRow row in segmentRows) {
      final TranscriptSegment segment = TranscriptSegment(
        id: row.read<String>('id'),
        sessionId: row.read<String>('session_id'),
        kind: SegmentKind.values.firstWhere(
          (SegmentKind kind) => kind.wireName == row.read<String>('kind'),
        ),
        ordinal: row.read<int>('ordinal'),
        sourceFinalIds: _stringList(row.read<String>('source_final_ids')),
        capturedStartMs: row.read<int>('captured_start_ms'),
        capturedEndMs: row.read<int>('captured_end_ms'),
        chunkIds: _stringList(row.read<String>('chunk_ids')),
        gapReason: row.readNullable<String>('gap_reason') == null
            ? null
            : GapReason.values.firstWhere(
                (GapReason reason) =>
                    reason.wireName == row.read<String>('gap_reason'),
              ),
        defaultVersionId: row.readNullable<String>('default_version_id'),
      );
      chains.add(
        _chain(
          segment: segment,
          versions: versionsBySegment[segment.id] ?? const <_VersionRecord>[],
          finalTexts: finalTexts,
          artifacts: artifacts,
          artifactsIndex: indexes.artifacts,
          speakerVersions: speakerVersions,
        ),
      );
    }

    return _LoadedProjection(
      snapshot: SemanticSnapshot(
        sessionId: sessionId,
        chains: chains,
        artifacts: artifacts,
        jobs: jobs,
        speakerVersions: speakerVersions,
      ),
      indexes: indexes,
    );
  }

  /// 阅读段投影；`manualExpanded` 由阅读控制器维护，投影固定为 false。
  ///
  /// 传入预建索引时不再全表扫描产物/任务；不传则就地建索引（行为一致）。
  List<SegmentView> segmentViews(
    SemanticSnapshot snapshot, {
    Map<String, Map<int, List<SemanticArtifactRecord>>>? artifactsIndex,
    Map<String, List<SemanticJobRecord>>? jobsIndex,
  }) {
    final _ProjectionIndexes indexes = artifactsIndex != null && jobsIndex != null
        ? _ProjectionIndexes(artifacts: artifactsIndex, jobs: jobsIndex)
        : _buildIndexes(snapshot.artifacts, snapshot.jobs);
    return <SegmentView>[
      for (final SemanticChain chain in snapshot.chains)
        _segmentView(chain, snapshot, jobsIndex: indexes.jobs),
    ];
  }

  Future<List<SegmentView>> segmentViewsFor(String sessionId) async {
    final _LoadedProjection loaded = await _loadWithIndexes(sessionId);
    return segmentViews(
      loaded.snapshot,
      artifactsIndex: loaded.indexes.artifacts,
      jobsIndex: loaded.indexes.jobs,
    );
  }

  Stream<List<SegmentView>> watchSegmentViews(String sessionId) => watchQueries(
        () => segmentViewsFor(sessionId),
        <Stream<void>>[database.semanticChanges],
      );

  SemanticChain _chain({
    required TranscriptSegment segment,
    required List<_VersionRecord> versions,
    required Map<String, String> finalTexts,
    required List<SemanticArtifactRecord> artifacts,
    required Map<String, String> speakerVersions,
    Map<String, Map<int, List<SemanticArtifactRecord>>>? artifactsIndex,
  }) {
    _VersionRecord? firstL0;
    _VersionRecord? latestL0;
    // 有效 L0 永远取最后写入的 layer-0 版本，不依赖 default_version_id：
    // 默认指针只用来标记人工 L1 是否接管，删除人工 L1 后仍能回到最新重识别。
    for (final _VersionRecord version in versions) {
      if (version.layer != 0) continue;
      firstL0 ??= version;
      latestL0 = version;
    }
    final bool isGap = segment.isGap;
    // 版本按写入顺序排列：同一毫秒或墙钟倒拨时仍以最后一次提交为重识别结果。
    final bool latestL0Usable = latestL0 != null &&
        latestL0.text.trim().isNotEmpty &&
        !(isGap && latestL0.text == TranscriptSegment.gapDisplayText);
    final String? latestL0Text = latestL0Usable ? latestL0.text : null;
    final String? joinedFinalText = segment.sourceFinalIds.isEmpty
        ? null
        : segment.sourceFinalIds
            .map((String id) => finalTexts[id] ?? '')
            .join();
    // 原始证据：FINAL 用 final_sources 原文（缺失时退回首个 ASR 版本），GAP 用字面缺口。
    final String? originalText = isGap
        ? null
        : (joinedFinalText != null && joinedFinalText.isNotEmpty
            ? joinedFinalText
            : (firstL0 != null && firstL0.text != TranscriptSegment.gapDisplayText
                ? firstL0.text
                : null));
    final String? l0Text = isGap ? latestL0Text : (latestL0Text ?? originalText);

    final SourceVersionRef? l0Source = (latestL0 != null && l0Text != null)
        ? SourceVersionRef(
            sourceId: segment.id,
            versionId: latestL0.id,
            sourceKind: isGap ? SourceKind.gap : SourceKind.finalSource,
          )
        : null;

    _VersionRecord? defaultVersion;
    for (final _VersionRecord version in versions) {
      if (version.id == segment.defaultVersionId) defaultVersion = version;
    }
    final bool userTookOver =
        defaultVersion != null &&
        defaultVersion.kind == VersionKind.user.wireName &&
        defaultVersion.layer == SemanticLayer.l1.level;
    final _VersionRecord? userL1 = userTookOver ? defaultVersion : null;

    // 有索引时只看本段本层产物；无索引时保持全表扫描的旧行为。
    final Map<int, List<SemanticArtifactRecord>> segmentArtifacts =
        artifactsIndex?[segment.id] ?? const <int, List<SemanticArtifactRecord>>{};
    final bool artifactsIndexed = artifactsIndex != null;
    List<SemanticArtifactRecord> layerArtifacts(ProcessingStage stage) =>
        artifactsIndexed
            ? (segmentArtifacts[stage.persistedLayer] ??
                const <SemanticArtifactRecord>[])
            : artifacts;

    SemanticArtifactRecord? aiL1;
    SemanticArtifactRecord? aiL2;
    SemanticArtifactRecord? aiL3;
    if (l0Source != null && !userTookOver) {
      aiL1 = _latestReady(
        layerArtifacts(ProcessingStage.l1),
        segment.id,
        ProcessingStage.l1,
        <SourceVersionRef>[l0Source],
        speakerVersions,
      );
    }
    final SourceVersionRef? l1Source = userL1 != null
        ? SourceVersionRef(
            sourceId: segment.id,
            versionId: userL1.id,
            sourceKind: SourceKind.user,
          )
        : aiL1 == null
            ? null
            : SourceVersionRef(
                sourceId: segment.id,
                versionId: aiL1.id,
                sourceKind: SourceKind.ai,
              );
    final String? l1Text = userL1?.text ?? aiL1?.text;
    final int? l1ReadyAt = userL1?.createdAtUtcMs ?? aiL1?.createdAtUtcMs;
    if (l1Source != null) {
      aiL2 = _latestReady(
        layerArtifacts(ProcessingStage.l2),
        segment.id,
        ProcessingStage.l2,
        <SourceVersionRef>[l1Source],
        speakerVersions,
      );
    }
    final SourceVersionRef? l2Source = aiL2 == null
        ? null
        : SourceVersionRef(
            sourceId: segment.id,
            versionId: aiL2.id,
            sourceKind: SourceKind.ai,
          );
    if (l2Source != null) {
      aiL3 = _latestReady(
        layerArtifacts(ProcessingStage.l3),
        segment.id,
        ProcessingStage.l3,
        <SourceVersionRef>[l2Source],
        speakerVersions,
      );
    }

    return SemanticChain(
      segment: segment,
      l0Text: l0Text,
      l0Source: l0Source,
      l0ReadyAtUtcMs: latestL0?.createdAtUtcMs,
      l0EvidenceText: isGap
          ? TranscriptSegment.gapDisplayText
          : (originalText ?? latestL0Text),
      l1Text: l1Text,
      l1Source: l1Source,
      l1ReadyAtUtcMs: l1ReadyAt,
      l1FromUser: userL1 != null,
      l2Text: aiL2?.text,
      l2Source: l2Source,
      l2ReadyAtUtcMs: aiL2?.createdAtUtcMs,
      l3Text: aiL3?.text,
    );
  }

  SemanticArtifactRecord? _latestReady(
    List<SemanticArtifactRecord> artifacts,
    String segmentId,
    ProcessingStage stage,
    List<SourceVersionRef> core,
    Map<String, String> speakerVersions,
  ) {
    SemanticArtifactRecord? latest;
    for (final SemanticArtifactRecord artifact in artifacts) {
      if (artifact.segmentId != segmentId ||
          artifact.layer != stage.persistedLayer ||
          !artifact.isReady) {
        continue;
      }
      if (!matchesSources(artifact.sourceVersions, core, speakerVersions)) continue;
      if (latest == null || artifact.createdAtUtcMs >= latest.createdAtUtcMs) {
        latest = artifact;
      }
    }
    return latest;
  }

  SegmentView _segmentView(
    SemanticChain chain,
    SemanticSnapshot snapshot, {
    Map<String, List<SemanticJobRecord>>? jobsIndex,
  }) {
    final TranscriptSegment segment = chain.segment;
    final String rawL0Text = chain.l0EvidenceText ??
        (segment.isGap ? TranscriptSegment.gapDisplayText : '');
    final String effectiveL0Text = segment.isGap
        ? (chain.l0Text ?? TranscriptSegment.gapDisplayText)
        : (chain.l0Text ?? rawL0Text);
    final SemanticLayer layer = chain.visibleLayer;
    final String visibleText = switch (layer) {
      SemanticLayer.l3 => chain.l3Text!,
      SemanticLayer.l2 => chain.l2Text!,
      SemanticLayer.l1 => chain.l1Text!,
      SemanticLayer.l0 => effectiveL0Text,
    };
    final ProcessingStage? next = chain.l3Text != null
        ? null
        : chain.l2Text != null
            ? ProcessingStage.l3
            : chain.l1Text != null
                ? ProcessingStage.l2
                : ProcessingStage.l1;
    bool pending = false;
    bool failed = false;
    if (next != null) {
      final List<SemanticJobRecord> segmentJobs = jobsIndex == null
          ? snapshot.jobs
          : (jobsIndex[segment.id] ?? const <SemanticJobRecord>[]);
      SemanticJobRecord? latest;
      for (final SemanticJobRecord job in segmentJobs) {
        if (job.layer != next.persistedLayer || !job.covers(segment.id)) continue;
        if (latest == null || job.updatedAtUtcMs > latest.updatedAtUtcMs) latest = job;
      }
      pending = latest != null && latest.isActive;
      failed = latest != null && latest.isFailed;
    }
    return SegmentView(
      segment: segment,
      l0Text: rawL0Text,
      l1Text: chain.l1Text,
      l2Text: chain.l2Text,
      l3Text: chain.l3Text,
      effectiveL0Text: effectiveL0Text,
      visibleText: visibleText,
      visibleLayer: layer,
      isFolded: chain.isFolded,
      manualExpanded: false,
      pendingProcessing: pending,
      processingFailed: failed,
    );
  }

  /// 一次性预建分段索引：产物按段+层、任务按覆盖段分组，均保持查询原序。
  _ProjectionIndexes _buildIndexes(
    List<SemanticArtifactRecord> artifacts,
    List<SemanticJobRecord> jobs,
  ) {
    final Map<String, Map<int, List<SemanticArtifactRecord>>> artifactsBySegmentLayer =
        <String, Map<int, List<SemanticArtifactRecord>>>{};
    for (final SemanticArtifactRecord artifact in artifacts) {
      final String? segmentId = artifact.segmentId;
      if (segmentId == null) continue;
      final Map<int, List<SemanticArtifactRecord>> byLayer =
          artifactsBySegmentLayer[segmentId] ??= <int, List<SemanticArtifactRecord>>{};
      (byLayer[artifact.layer] ??= <SemanticArtifactRecord>[]).add(artifact);
    }

    final Map<String, List<SemanticJobRecord>> jobsBySegment =
        <String, List<SemanticJobRecord>>{};
    for (final SemanticJobRecord job in jobs) {
      final Set<String> covered = <String>{};
      for (final SemanticInput input in job.inputs) {
        if (!covered.add(input.segmentId)) continue;
        (jobsBySegment[input.segmentId] ??= <SemanticJobRecord>[]).add(job);
      }
    }

    return _ProjectionIndexes(artifacts: artifactsBySegmentLayer, jobs: jobsBySegment);
  }

  static List<String> _stringList(String json) => (jsonDecode(json) as List)
      .map((Object? value) => value! as String)
      .toList(growable: false);

  static List<SourceVersionRef> _sourceRefs(String json) =>
      (jsonDecode(json) as List).map(SourceVersionRef.fromJson).toList(growable: false);

  static List<SemanticInput> _parsedInputs(String json) =>
      (jsonDecode(json) as List).map(SemanticInput.fromJson).toList(growable: false);
}

/// 一次投影读取的预建索引：避免每段再扫全表产物/任务。
final class _ProjectionIndexes {
  const _ProjectionIndexes({required this.artifacts, required this.jobs});

  /// segmentId → layer → 该段该层全部产物（保持 created_at_utc,id 原序）。
  final Map<String, Map<int, List<SemanticArtifactRecord>>> artifacts;

  /// segmentId → 覆盖该段的全部任务（保持 updated_at_utc,id 原序）。
  final Map<String, List<SemanticJobRecord>> jobs;
}

/// 一次读取的快照与其索引。
final class _LoadedProjection {
  const _LoadedProjection({required this.snapshot, required this.indexes});

  final SemanticSnapshot snapshot;
  final _ProjectionIndexes indexes;
}

/// 一条版本（只读）。
final class _VersionRecord {
  const _VersionRecord({
    required this.id,
    required this.segmentId,
    required this.kind,
    required this.layer,
    required this.text,
    required this.createdAtUtcMs,
  });

  final String id;
  final String segmentId;
  final String kind;
  final int layer;
  final String text;
  final int createdAtUtcMs;
}