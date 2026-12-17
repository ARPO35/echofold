/// ASR 事件模型：与 Kotlin `com.echofold.core.asr.AsrEvent` 的 JSON 字段一一对应。
library;

/// 事件类型，取值与 Kotlin `AsrEventKind.wireName` 完全一致。
enum AsrEventKind {
  partial('partial'),
  finalCandidate('finalCandidate'),
  finalEvent('final'),
  health('health'),
  gap('gap');

  const AsrEventKind(this.wireName);

  final String wireName;

  static AsrEventKind fromWireName(String wireName) {
    for (final AsrEventKind kind in AsrEventKind.values) {
      if (kind.wireName == wireName) return kind;
    }
    throw FormatException('未知的 ASR 事件类型 kind=$wireName');
  }
}

/// 原生 ASR 事件基类；`eventId` 必须等于 `sessionId:generation:kind:seq`。
sealed class AsrEvent {
  AsrEvent({
    required this.sessionId,
    required this.generation,
    required this.seq,
    required this.kind,
    String? eventId,
  }) : eventId = _validatedEventId(
          sessionId: sessionId,
          generation: generation,
          seq: seq,
          kind: kind,
          explicit: eventId,
        );

  final String sessionId;
  final int generation;
  final int seq;
  final AsrEventKind kind;
  final String eventId;

  static String deriveEventId({
    required String sessionId,
    required int generation,
    required AsrEventKind kind,
    required int seq,
  }) =>
      '$sessionId:$generation:${kind.wireName}:$seq';

  static String _validatedEventId({
    required String sessionId,
    required int generation,
    required int seq,
    required AsrEventKind kind,
    required String? explicit,
  }) {
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', '不能为空');
    }
    if (generation < 0) {
      throw ArgumentError.value(generation, 'generation', '不能为负数');
    }
    if (seq < 0) {
      throw ArgumentError.value(seq, 'seq', '不能为负数');
    }
    final String expected =
        deriveEventId(sessionId: sessionId, generation: generation, kind: kind, seq: seq);
    if (explicit != null && explicit != expected) {
      throw ArgumentError.value(
        explicit,
        'eventId',
        '必须由 sessionId/generation/kind/seq 派生为 $expected',
      );
    }
    return expected;
  }

  /// 从 EventChannel 投递的 Map 解析；字段缺失、类型不符或违反不变量时抛 [FormatException]。
  static AsrEvent fromJson(Map<String, Object?> json) {
    try {
      final AsrEventKind kind = AsrEventKind.fromWireName(_requireString(json, 'kind'));
      return switch (kind) {
        AsrEventKind.partial => AsrPartial._fromJson(json),
        AsrEventKind.finalCandidate => AsrFinalCandidate._fromJson(json),
        AsrEventKind.finalEvent => AsrFinal._fromJson(json),
        AsrEventKind.health => AsrHealth._fromJson(json),
        AsrEventKind.gap => AsrGap._fromJson(json),
      };
    } on ArgumentError catch (error) {
      throw FormatException('ASR 事件字段不合法：${error.message}');
    }
  }

  Map<String, Object?> toJson();

  Map<String, Object?> baseJson() => <String, Object?>{
        'eventId': eventId,
        'kind': kind.wireName,
        'sessionId': sessionId,
        'generation': generation,
        'seq': seq,
      };
}

/// ASR 积压跳读产生的不可变 GAP 证据。
final class AsrGap extends AsrEvent {
  AsrGap({
    required super.sessionId,
    required super.generation,
    required super.seq,
    required this.segmentId,
    required this.finalizedAtUtcMs,
    required this.captureStartedMonoNs,
    required this.captureEndedMonoNs,
    required this.capturedStartMs,
    required this.capturedEndMs,
    required this.gapReason,
    required this.chunkIds,
    required this.modelId,
    required this.modelVersion,
    required this.lagMs,
    super.eventId,
  }) : super(kind: AsrEventKind.gap) {
    if (segmentId.isEmpty || modelId.isEmpty || modelVersion.isEmpty) {
      throw ArgumentError('GAP segmentId/modelId/modelVersion 不能为空');
    }
    if (gapReason != 'ASR_OVERLOAD' ||
        chunkIds.isEmpty ||
        chunkIds.any((String id) => id.trim().isEmpty) ||
        chunkIds.toSet().length != chunkIds.length) {
      throw ArgumentError('GAP reason/chunkIds 非法');
    }
    if (finalizedAtUtcMs < 0 ||
        captureStartedMonoNs < 0 ||
        captureEndedMonoNs < captureStartedMonoNs ||
        capturedStartMs < 0 ||
        capturedEndMs <= capturedStartMs ||
        lagMs < 0) {
      throw ArgumentError('GAP 时间区间或 lagMs 非法');
    }
  }

  factory AsrGap._fromJson(Map<String, Object?> json) => AsrGap(
        sessionId: _requireString(json, 'sessionId'),
        generation: _requireInt(json, 'generation'),
        seq: _requireInt(json, 'seq'),
        eventId: _requireString(json, 'eventId'),
        segmentId: _requireString(json, 'segmentId'),
        finalizedAtUtcMs: _requireInt(json, 'finalizedAtUtcMs'),
        captureStartedMonoNs: _requireInt(json, 'captureStartedMonoNs'),
        captureEndedMonoNs: _requireInt(json, 'captureEndedMonoNs'),
        capturedStartMs: _requireInt(json, 'capturedStartMs'),
        capturedEndMs: _requireInt(json, 'capturedEndMs'),
        gapReason: _requireString(json, 'gapReason'),
        chunkIds: _requireStringList(json, 'chunkIds'),
        modelId: _requireString(json, 'modelId'),
        modelVersion: _requireString(json, 'modelVersion'),
        lagMs: _requireInt(json, 'lagMs'),
      );

  static const String displayText = '...';
  final String segmentId;
  final int finalizedAtUtcMs;
  final int captureStartedMonoNs;
  final int captureEndedMonoNs;
  final int capturedStartMs;
  final int capturedEndMs;
  final String gapReason;
  final List<String> chunkIds;
  final String modelId;
  final String modelVersion;
  final int lagMs;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
        ...baseJson(),
        'segmentId': segmentId,
        'finalizedAtUtcMs': finalizedAtUtcMs,
        'captureStartedMonoNs': captureStartedMonoNs,
        'captureEndedMonoNs': captureEndedMonoNs,
        'capturedStartMs': capturedStartMs,
        'capturedEndMs': capturedEndMs,
        'gapReason': gapReason,
        'chunkIds': chunkIds,
        'modelId': modelId,
        'modelVersion': modelVersion,
        'lagMs': lagMs,
      };
}

/// 可覆盖的临时识别结果。
final class AsrPartial extends AsrEvent {
  AsrPartial({
    required super.sessionId,
    required super.generation,
    required super.seq,
    required this.text,
    required this.startMs,
    required this.endMs,
    required this.modelId,
    required this.modelVersion,
    super.eventId,
  }) : super(kind: AsrEventKind.partial) {
    if (startMs < 0 || endMs < startMs) {
      throw ArgumentError('Partial 区间非法：startMs=$startMs, endMs=$endMs');
    }
    if (modelId.isEmpty || modelVersion.isEmpty) {
      throw ArgumentError('Partial 的 modelId/modelVersion 不能为空');
    }
  }

  factory AsrPartial._fromJson(Map<String, Object?> json) => AsrPartial(
        sessionId: _requireString(json, 'sessionId'),
        generation: _requireInt(json, 'generation'),
        seq: _requireInt(json, 'seq'),
        eventId: _requireString(json, 'eventId'),
        text: _requireString(json, 'text'),
        startMs: _requireInt(json, 'startMs'),
        endMs: _requireInt(json, 'endMs'),
        modelId: _requireString(json, 'modelId'),
        modelVersion: _requireString(json, 'modelVersion'),
      );

  final String text;
  final int startMs;
  final int endMs;
  final String modelId;
  final String modelVersion;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
        ...baseJson(),
        'text': text,
        'startMs': startMs,
        'endMs': endMs,
        'modelId': modelId,
        'modelVersion': modelVersion,
      };
}

/// 已出现稳定前缀的端点候选。
final class AsrFinalCandidate extends AsrEvent {
  AsrFinalCandidate({
    required super.sessionId,
    required super.generation,
    required super.seq,
    required this.text,
    required this.stablePrefixChars,
    required this.startMs,
    required this.endMs,
    super.eventId,
  }) : super(kind: AsrEventKind.finalCandidate) {
    if (startMs < 0 || endMs < startMs) {
      throw ArgumentError('FinalCandidate 区间非法：startMs=$startMs, endMs=$endMs');
    }
    if (stablePrefixChars < 0 || stablePrefixChars > text.length) {
      throw ArgumentError(
        'stablePrefixChars($stablePrefixChars) 必须落在 0..${text.length}',
      );
    }
  }

  factory AsrFinalCandidate._fromJson(Map<String, Object?> json) =>
      AsrFinalCandidate(
        sessionId: _requireString(json, 'sessionId'),
        generation: _requireInt(json, 'generation'),
        seq: _requireInt(json, 'seq'),
        eventId: _requireString(json, 'eventId'),
        text: _requireString(json, 'text'),
        stablePrefixChars: _requireInt(json, 'stablePrefixChars'),
        startMs: _requireInt(json, 'startMs'),
        endMs: _requireInt(json, 'endMs'),
      );

  final String text;
  final int stablePrefixChars;
  final int startMs;
  final int endMs;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
        ...baseJson(),
        'text': text,
        'stablePrefixChars': stablePrefixChars,
        'startMs': startMs,
        'endMs': endMs,
      };
}

/// 已提交的不可变 FINAL 证据。
final class AsrFinal extends AsrEvent {
  AsrFinal({
    required super.sessionId,
    required super.generation,
    required super.seq,
    required this.finalId,
    required this.text,
    required this.finalizedAtUtcMs,
    required this.captureStartedMonoNs,
    required this.captureEndedMonoNs,
    required this.capturedStartMs,
    required this.capturedEndMs,
    required this.chunkIds,
    this.modelId,
    this.modelVersion,
    super.eventId,
  }) : super(kind: AsrEventKind.finalEvent) {
    if (finalId.isEmpty) {
      throw ArgumentError.value(finalId, 'finalId', '不能为空');
    }
    if (text.trim().isEmpty) throw ArgumentError('FINAL 的 text 不能为空白');
    if (finalizedAtUtcMs < 0) {
      throw ArgumentError.value(finalizedAtUtcMs, 'finalizedAtUtcMs', '不能为负数');
    }
    if (captureStartedMonoNs < 0 || captureEndedMonoNs < captureStartedMonoNs) {
      throw ArgumentError(
        '单调时钟区间非法：captureStartedMonoNs=$captureStartedMonoNs, '
        'captureEndedMonoNs=$captureEndedMonoNs',
      );
    }
    if (capturedStartMs < 0 || capturedEndMs < capturedStartMs) {
      throw ArgumentError(
        '有效音频区间非法：capturedStartMs=$capturedStartMs, capturedEndMs=$capturedEndMs',
      );
    }
    if (chunkIds.isEmpty || chunkIds.any((String id) => id.isEmpty)) {
      throw ArgumentError('chunkIds 必须非空且不含空串');
    }
    if (chunkIds.toSet().length != chunkIds.length) {
      throw ArgumentError('chunkIds 不能包含重复值：$chunkIds');
    }
  }

  factory AsrFinal._fromJson(Map<String, Object?> json) => AsrFinal(
        sessionId: _requireString(json, 'sessionId'),
        generation: _requireInt(json, 'generation'),
        seq: _requireInt(json, 'seq'),
        eventId: _requireString(json, 'eventId'),
        finalId: _requireString(json, 'finalId'),
        text: _requireString(json, 'text'),
        finalizedAtUtcMs: _requireInt(json, 'finalizedAtUtcMs'),
        captureStartedMonoNs: _requireInt(json, 'captureStartedMonoNs'),
        captureEndedMonoNs: _requireInt(json, 'captureEndedMonoNs'),
        capturedStartMs: _requireInt(json, 'capturedStartMs'),
        capturedEndMs: _requireInt(json, 'capturedEndMs'),
        chunkIds: _requireStringList(json, 'chunkIds'),
        modelId: _optionalString(json, 'modelId'),
        modelVersion: _optionalString(json, 'modelVersion'),
      );

  final String? modelId, modelVersion;
  final String finalId;
  final String text;
  final int finalizedAtUtcMs;
  final int captureStartedMonoNs;
  final int captureEndedMonoNs;
  final int capturedStartMs;
  final int capturedEndMs;
  final List<String> chunkIds;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
        ...baseJson(),
        'finalId': finalId,
        'text': text,
        'finalizedAtUtcMs': finalizedAtUtcMs,
        'captureStartedMonoNs': captureStartedMonoNs,
        'captureEndedMonoNs': captureEndedMonoNs,
        'capturedStartMs': capturedStartMs,
        'capturedEndMs': capturedEndMs,
        'chunkIds': chunkIds,
        if (modelId != null) 'modelId': modelId,
        if (modelVersion != null) 'modelVersion': modelVersion,
      };
}

/// ASR 队列指标，字段顺序与 Kotlin `QueueMetrics` 一致。
final class AsrQueueMetrics {
  AsrQueueMetrics({
    required this.capacity,
    required this.depth,
    required this.highWatermark,
    required this.oldestEnqueuedMonoNs,
    required this.newestEnqueuedMonoNs,
    required this.rejectedCount,
    required this.blocked,
  }) {
    if (capacity < 0 || depth < 0 || depth > capacity) {
      throw ArgumentError('队列深度非法：capacity=$capacity, depth=$depth');
    }
    if (highWatermark < depth || highWatermark > capacity) {
      throw ArgumentError('highWatermark($highWatermark) 必须落在 $depth..$capacity');
    }
    if (newestEnqueuedMonoNs < 0 || rejectedCount < 0) {
      throw ArgumentError('newestEnqueuedMonoNs/rejectedCount 不能为负数');
    }
    final int? oldest = oldestEnqueuedMonoNs;
    if (depth == 0 && oldest != null) {
      throw ArgumentError('队列为空时 oldestEnqueuedMonoNs 必须为 null');
    }
    if (depth > 0 && (oldest == null || oldest > newestEnqueuedMonoNs)) {
      throw ArgumentError('队列非空时 oldestEnqueuedMonoNs 必须存在且不晚于 newestEnqueuedMonoNs');
    }
  }

  factory AsrQueueMetrics._fromJson(Map<String, Object?> json) => AsrQueueMetrics(
        capacity: _requireInt(json, 'capacity'),
        depth: _requireInt(json, 'depth'),
        highWatermark: _requireInt(json, 'highWatermark'),
        oldestEnqueuedMonoNs: _optionalInt(json, 'oldestEnqueuedMonoNs'),
        newestEnqueuedMonoNs: _requireInt(json, 'newestEnqueuedMonoNs'),
        rejectedCount: _requireInt(json, 'rejectedCount'),
        blocked: _requireBool(json, 'blocked'),
      );

  final int capacity;
  final int depth;
  final int highWatermark;
  final int? oldestEnqueuedMonoNs;
  final int newestEnqueuedMonoNs;
  final int rejectedCount;
  final bool blocked;

  Map<String, Object?> toJson() => <String, Object?>{
        'capacity': capacity,
        'depth': depth,
        'highWatermark': highWatermark,
        'oldestEnqueuedMonoNs': oldestEnqueuedMonoNs,
        'newestEnqueuedMonoNs': newestEnqueuedMonoNs,
        'rejectedCount': rejectedCount,
        'blocked': blocked,
      };
}

/// 运行健康采样。
final class AsrHealth extends AsrEvent {
  AsrHealth({
    required super.sessionId,
    required super.generation,
    required super.seq,
    required this.rtf,
    required this.oldestUnprocessedAgeMs,
    required this.threadCount,
    required this.memoryBytes,
    required this.skipCount,
    required this.queue,
    this.errorCode,
    this.errorMessage,
    super.eventId,
  }) : super(kind: AsrEventKind.health) {
    if (rtf.isNaN || rtf < 0) {
      throw ArgumentError.value(rtf, 'rtf', '必须为非负有限值');
    }
    if (oldestUnprocessedAgeMs < 0) {
      throw ArgumentError.value(oldestUnprocessedAgeMs, 'oldestUnprocessedAgeMs', '不能为负数');
    }
    if (threadCount <= 0) {
      throw ArgumentError.value(threadCount, 'threadCount', '必须为正数');
    }
    if (memoryBytes < 0 || skipCount < 0) {
      throw ArgumentError('memoryBytes/skipCount 不能为负数');
    }
  }

  factory AsrHealth._fromJson(Map<String, Object?> json) => AsrHealth(
        sessionId: _requireString(json, 'sessionId'),
        generation: _requireInt(json, 'generation'),
        seq: _requireInt(json, 'seq'),
        eventId: _requireString(json, 'eventId'),
        rtf: _requireDouble(json, 'rtf'),
        oldestUnprocessedAgeMs: _requireInt(json, 'oldestUnprocessedAgeMs'),
        threadCount: _requireInt(json, 'threadCount'),
        memoryBytes: _requireInt(json, 'memoryBytes'),
        skipCount: _requireInt(json, 'skipCount'),
        queue: AsrQueueMetrics._fromJson(_requireMap(json, 'queue')),
        errorCode: _optionalString(json, 'errorCode'),
        errorMessage: _optionalString(json, 'errorMessage'),
      );

  final double rtf;
  final int oldestUnprocessedAgeMs;
  final int threadCount;
  final int memoryBytes;
  final int skipCount;
  final AsrQueueMetrics queue;
  final String? errorCode;
  final String? errorMessage;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
        ...baseJson(),
        'rtf': rtf,
        'oldestUnprocessedAgeMs': oldestUnprocessedAgeMs,
        'threadCount': threadCount,
        'memoryBytes': memoryBytes,
        'skipCount': skipCount,
        'queue': queue.toJson(),
        'errorCode': errorCode,
        'errorMessage': errorMessage,
      };
}

String _requireString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is String) return value;
  throw FormatException('字段 $key 必须是字符串，实际为 ${value.runtimeType}');
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null || value is String) return value as String?;
  throw FormatException('字段 $key 必须是字符串或 null，实际为 ${value.runtimeType}');
}

int _requireInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is int) return value;
  if (value is double && value == value.roundToDouble()) return value.toInt();
  throw FormatException('字段 $key 必须是整数，实际为 ${value.runtimeType}');
}

int? _optionalInt(Map<String, Object?> json, String key) =>
    json[key] == null ? null : _requireInt(json, key);

double _requireDouble(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is num) return value.toDouble();
  throw FormatException('字段 $key 必须是数值，实际为 ${value.runtimeType}');
}

bool _requireBool(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is bool) return value;
  throw FormatException('字段 $key 必须是布尔值，实际为 ${value.runtimeType}');
}

List<String> _requireStringList(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is List && value.every((element) => element is String)) {
    return List<String>.unmodifiable(value.cast<String>());
  }
  throw FormatException('字段 $key 必须是字符串数组，实际为 ${value.runtimeType}');
}

Map<String, Object?> _requireMap(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is Map) {
    return value.map((mapKey, mapValue) => MapEntry(mapKey.toString(), mapValue));
  }
  throw FormatException('字段 $key 必须是对象，实际为 ${value.runtimeType}');
}

/// 事件被门控拒绝的原因。
enum AsrEventRejection {
  duplicateEventId,
  staleGeneration,
}

/// 门控判定结果；不可变，不修改入参。
final class AsrEventGateResult {
  const AsrEventGateResult({
    required this.accepted,
    required this.reason,
    required this.generation,
    required this.seenEventIds,
  });

  final bool accepted;
  final AsrEventRejection? reason;
  final int generation;
  final Set<String> seenEventIds;
}

/// ASR 事件门控：纯函数实现，调用方持有 `generation` 与 `seenEventIds` 状态。
final class AsrEventGate {
  const AsrEventGate._();

  static const int defaultMaxTrackedEventIds = 4096;

  static AsrEventGateResult evaluate({
    required AsrEvent event,
    required int generation,
    required Set<String> seenEventIds,
    int maxTrackedEventIds = defaultMaxTrackedEventIds,
  }) {
    if (maxTrackedEventIds <= 0) {
      throw ArgumentError.value(maxTrackedEventIds, 'maxTrackedEventIds', '必须为正数');
    }
    if (event.generation < generation) {
      return AsrEventGateResult(
        accepted: false,
        reason: AsrEventRejection.staleGeneration,
        generation: generation,
        seenEventIds: seenEventIds,
      );
    }
    if (event.generation > generation) {
      return AsrEventGateResult(
        accepted: true,
        reason: null,
        generation: event.generation,
        seenEventIds: Set<String>.unmodifiable(<String>{event.eventId}),
      );
    }
    if (seenEventIds.contains(event.eventId)) {
      return AsrEventGateResult(
        accepted: false,
        reason: AsrEventRejection.duplicateEventId,
        generation: generation,
        seenEventIds: seenEventIds,
      );
    }
    final next = Set<String>.of(seenEventIds)..add(event.eventId);
    while (next.length > maxTrackedEventIds) {
      next.remove(next.first);
    }
    return AsrEventGateResult(
      accepted: true,
      reason: null,
      generation: generation,
      seenEventIds: Set<String>.unmodifiable(next),
    );
  }
}
