/// 会话语义链投影：把段、版本、产物与任务解析成“每段当前有效的 L0/L1/L2/L3”。
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import '../app/app_contract.dart';
import '../domain/models.dart';
import '../domain/semantic_processing.dart';
import 'echo_database.dart';

/// 先订阅触发流再读首帧；读期间到来的触发合并成一次重读。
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

List<String> decodeStringList(String json) => (jsonDecode(json) as List)
    .map((Object? value) => value! as String)
    .toList(growable: false);

List<SourceVersionRef> decodeSourceRefs(String json) =>
    (jsonDecode(json) as List).map(SourceVersionRef.fromJson).toList(growable: false);

List<SemanticInput> decodeInputs(String json) =>
    (jsonDecode(json) as List).map(SemanticInput.fromJson).toList(growable: false);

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
    this.l2Text,
    this.l2Source,
    this.l2ReadyAtUtcMs,
    this.l3Text,
  });

  final TranscriptSegment segment;
  final String? l0Text;
  final String? l0EvidenceText;
  final SourceVersionRef? l0Source;
  final int? l0ReadyAtUtcMs;
  final String? l1Text;
  final SourceVersionRef? l1Source;
  final int? l1ReadyAtUtcMs;
  final String? l2Text;
  final SourceVersionRef? l2Source;
  final int? l2ReadyAtUtcMs;
  final String? l3Text;

  bool get isGap => segment.isGap;

  SemanticLayer get visibleLayer {
    if (l3Text != null) return SemanticLayer.l3;
    if (l2Text != null) return SemanticLayer.l2;
    if (l1Text != null) return SemanticLayer.l1;
    return SemanticLayer.l0;
  }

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
  final Map<String, String> speakerVersions;

  List<SourceVersionRef> get effectiveL1Sources => <SourceVersionRef>[
        for (final SemanticChain chain in chains)
          if (chain.l1Source != null) chain.l1Source!,
      ];

  SemanticArtifactRecord? get validTitle {
    final List<SourceVersionRef> expected = effectiveL1Sources;
    if (expected.isEmpty) return null;
    return _latestWhere(
      artifacts,
      (SemanticArtifactRecord artifact) =>
          artifact.layer == ProcessingStage.title.persistedLayer &&
          artifact.isReady &&
          matchesSources(artifact.sourceVersions, expected, speakerVersions),
    );
  }
}

/// 逐项比较：前 [core] 个来源必须完全一致；之后只允许仍有效的说话人身份版本。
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

SemanticArtifactRecord? _latestWhere(
  Iterable<SemanticArtifactRecord> artifacts,
  bool Function(SemanticArtifactRecord artifact) test,
) {
  SemanticArtifactRecord? latest;
  for (final SemanticArtifactRecord artifact in artifacts) {
    if (!test(artifact)) continue;
    if (latest == null || artifact.createdAtUtcMs >= latest.createdAtUtcMs) {
      latest = artifact;
    }
  }
  return latest;
}

typedef _VersionRecord = ({
  String id,
  String segmentId,
  String kind,
  int layer,
  String text,
  int createdAtUtcMs,
});
typedef _ProjectionIndexes = ({
  Map<String, Map<int, List<SemanticArtifactRecord>>> artifacts,
  Map<String, List<SemanticJobRecord>> jobs,
});
typedef _LoadedProjection = ({
  SemanticSnapshot snapshot,
  _ProjectionIndexes indexes,
});

/// 把会话当前有效状态解析成投影；所有查询只读。
final class SemanticProjection {
  SemanticProjection(this.database);

  final EchoDatabase database;

  Future<SemanticSnapshot> load(String sessionId) async =>
      (await _loadWithIndexes(sessionId)).snapshot;

  Future<List<QueryRow>> _rows(String sql, String sessionId) =>
      database.customSelect(
        sql,
        variables: <Variable<Object>>[Variable<String>(sessionId)],
      ).get();

  Future<_LoadedProjection> _loadWithIndexes(String sessionId) async {
    final List<QueryRow> segmentRows = await _rows(
      'SELECT id, session_id, ordinal, kind, source_final_ids, captured_start_ms, '
      'captured_end_ms, chunk_ids, gap_reason, default_version_id FROM segments '
      'WHERE session_id = ? ORDER BY ordinal',
      sessionId,
    );
    final List<QueryRow> versionRows = await _rows(
      'SELECT v.id, v.segment_id, v.kind, v.layer, v.text, v.parent_version_id, '
      'v.created_at_utc FROM versions v JOIN segments s ON s.id = v.segment_id '
      'WHERE s.session_id = ? ORDER BY v.rowid',
      sessionId,
    );
    final List<QueryRow> artifactRows = await _rows(
      'SELECT id, segment_id, layer, state, text, source_versions, created_at_utc '
      'FROM artifacts WHERE session_id = ? ORDER BY created_at_utc, id',
      sessionId,
    );
    final List<QueryRow> jobRows = await _rows(
      'SELECT id, layer, state, inputs, source_versions, updated_at_utc FROM jobs '
      'WHERE session_id = ? ORDER BY updated_at_utc, id',
      sessionId,
    );
    final List<QueryRow> finalRows = await _rows(
      'SELECT id, text FROM final_sources WHERE session_id = ?',
      sessionId,
    );
    final List<QueryRow> speakerRows = await _rows(
      'SELECT target_id, kind, MAX(id) AS id FROM speaker_edits WHERE session_id = ? '
      'GROUP BY target_id, kind',
      sessionId,
    );

    final Map<String, String> speakerVersions = <String, String>{
      for (final QueryRow row in speakerRows)
        '$sessionId:${row.read<String>('kind')}:${row.read<String>('target_id')}':
            'speaker-edit:${row.read<int>('id')}',
    };
    final Map<String, String> finalTexts = <String, String>{
      for (final QueryRow row in finalRows)
        row.read<String>('id'): row.read<String>('text'),
    };
    final Map<String, List<_VersionRecord>> versionsBySegment =
        <String, List<_VersionRecord>>{};
    for (final QueryRow row in versionRows) {
      final _VersionRecord version = (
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
          sourceVersions: decodeSourceRefs(row.read<String>('source_versions')),
          createdAtUtcMs: row.read<int>('created_at_utc'),
        ),
    ];
    final List<SemanticJobRecord> jobs = <SemanticJobRecord>[
      for (final QueryRow row in jobRows)
        SemanticJobRecord(
          id: row.read<String>('id'),
          layer: row.read<int>('layer'),
          state: row.read<String>('state'),
          inputs: decodeInputs(row.read<String>('inputs')),
          sourceVersions: decodeSourceRefs(row.read<String>('source_versions')),
          updatedAtUtcMs: row.read<int>('updated_at_utc'),
        ),
    ];
    final _ProjectionIndexes indexes = _buildIndexes(artifacts, jobs);

    final List<SemanticChain> chains = <SemanticChain>[];
    for (final QueryRow row in segmentRows) {
      final String? gapReason = row.readNullable<String>('gap_reason');
      final TranscriptSegment segment = TranscriptSegment(
        id: row.read<String>('id'),
        sessionId: row.read<String>('session_id'),
        kind: SegmentKind.values.firstWhere(
          (SegmentKind kind) => kind.wireName == row.read<String>('kind'),
        ),
        ordinal: row.read<int>('ordinal'),
        sourceFinalIds: decodeStringList(row.read<String>('source_final_ids')),
        capturedStartMs: row.read<int>('captured_start_ms'),
        capturedEndMs: row.read<int>('captured_end_ms'),
        chunkIds: decodeStringList(row.read<String>('chunk_ids')),
        gapReason: gapReason == null
            ? null
            : GapReason.values.firstWhere(
                (GapReason reason) => reason.wireName == gapReason),
        defaultVersionId: row.readNullable<String>('default_version_id'),
      );
      chains.add(_chain(
        segment: segment,
        versions: versionsBySegment[segment.id] ?? const <_VersionRecord>[],
        finalTexts: finalTexts,
        artifactsIndex: indexes.artifacts,
        speakerVersions: speakerVersions,
      ));
    }

    return (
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

  List<SegmentView> segmentViews(
    SemanticSnapshot snapshot, {
    Map<String, Map<int, List<SemanticArtifactRecord>>>? artifactsIndex,
    Map<String, List<SemanticJobRecord>>? jobsIndex,
  }) {
    final _ProjectionIndexes indexes =
        artifactsIndex != null && jobsIndex != null
            ? (artifacts: artifactsIndex, jobs: jobsIndex)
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
    required Map<String, Map<int, List<SemanticArtifactRecord>>> artifactsIndex,
    required Map<String, String> speakerVersions,
  }) {
    _VersionRecord? firstL0;
    _VersionRecord? latestL0;
    for (final _VersionRecord version in versions) {
      if (version.layer != 0) continue;
      firstL0 ??= version;
      latestL0 = version;
    }
    final bool isGap = segment.isGap;
    final bool latestL0Usable = latestL0 != null &&
        latestL0.text.trim().isNotEmpty &&
        !(isGap && latestL0.text == TranscriptSegment.gapDisplayText);
    final String? latestL0Text = latestL0Usable ? latestL0.text : null;
    final String? joinedFinalText = segment.sourceFinalIds.isEmpty
        ? null
        : segment.sourceFinalIds.map((String id) => finalTexts[id] ?? '').join();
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
    final bool userTookOver = defaultVersion != null &&
        defaultVersion.kind == VersionKind.user.wireName &&
        defaultVersion.layer == SemanticLayer.l1.level;
    final _VersionRecord? userL1 = userTookOver ? defaultVersion : null;
    final Map<int, List<SemanticArtifactRecord>> segmentArtifacts =
        artifactsIndex[segment.id] ?? const <int, List<SemanticArtifactRecord>>{};
    List<SemanticArtifactRecord> layerArtifacts(ProcessingStage stage) =>
        segmentArtifacts[stage.persistedLayer] ??
        const <SemanticArtifactRecord>[];

    SemanticArtifactRecord? aiL1;
    SemanticArtifactRecord? aiL2;
    SemanticArtifactRecord? aiL3;
    if (l0Source != null && !userTookOver) {
      aiL1 = _latestReady(layerArtifacts(ProcessingStage.l1), segment.id,
          <SourceVersionRef>[l0Source], speakerVersions);
    }
    final SourceVersionRef? l1Source = userL1 != null
        ? SourceVersionRef(
            sourceId: segment.id, versionId: userL1.id, sourceKind: SourceKind.user)
        : aiL1 == null
            ? null
            : SourceVersionRef(
                sourceId: segment.id, versionId: aiL1.id, sourceKind: SourceKind.ai);
    if (l1Source != null) {
      aiL2 = _latestReady(layerArtifacts(ProcessingStage.l2), segment.id,
          <SourceVersionRef>[l1Source], speakerVersions);
    }
    final SourceVersionRef? l2Source = aiL2 == null
        ? null
        : SourceVersionRef(
            sourceId: segment.id, versionId: aiL2.id, sourceKind: SourceKind.ai);
    if (l2Source != null) {
      aiL3 = _latestReady(layerArtifacts(ProcessingStage.l3), segment.id,
          <SourceVersionRef>[l2Source], speakerVersions);
    }

    return SemanticChain(
      segment: segment,
      l0Text: l0Text,
      l0Source: l0Source,
      l0ReadyAtUtcMs: latestL0?.createdAtUtcMs,
      l0EvidenceText: isGap
          ? TranscriptSegment.gapDisplayText
          : (originalText ?? latestL0Text),
      l1Text: userL1?.text ?? aiL1?.text,
      l1Source: l1Source,
      l1ReadyAtUtcMs: userL1?.createdAtUtcMs ?? aiL1?.createdAtUtcMs,
      l2Text: aiL2?.text,
      l2Source: l2Source,
      l2ReadyAtUtcMs: aiL2?.createdAtUtcMs,
      l3Text: aiL3?.text,
    );
  }

  SemanticArtifactRecord? _latestReady(
    List<SemanticArtifactRecord> artifacts,
    String segmentId,
    List<SourceVersionRef> core,
    Map<String, String> speakerVersions,
  ) =>
      _latestWhere(
        artifacts,
        (SemanticArtifactRecord artifact) =>
            artifact.segmentId == segmentId &&
            artifact.isReady &&
            matchesSources(artifact.sourceVersions, core, speakerVersions),
      );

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
    return (artifacts: artifactsBySegmentLayer, jobs: jobsBySegment);
  }
}
