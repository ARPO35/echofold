/// EchoFold 共享领域模型；字段语义变更必须同步 Kotlin 侧协议。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

enum SessionState {
  idle('IDLE'), recording('RECORDING'), paused('PAUSED'), stopping('STOPPING'),
  lowStoragePaused('LOW_STORAGE_PAUSED'), failed('FAILED');

  const SessionState(this.wireName);
  final String wireName;

  static SessionState fromWireName(String value) => values.firstWhere(
        (SessionState state) => state.wireName == value,
        orElse: () => throw FormatException('未知的会话状态：$value'),
      );
}

enum ChunkState {
  placeholder('PLACEHOLDER'), open('OPEN'), sealing('SEALING'), sealed('SEALED'),
  sealFailed('SEAL_FAILED'), recoverable('RECOVERABLE'), corrupt('CORRUPT');

  const ChunkState(this.wireName);
  final String wireName;
}

enum SegmentKind {
  text('TEXT'), gap('GAP');

  const SegmentKind(this.wireName);
  final String wireName;
}

enum GapReason {
  asrOverload('ASR_OVERLOAD');

  const GapReason(this.wireName);
  final String wireName;
}

enum SourceKind {
  finalSource('FINAL'), ai('AI'), user('USER'), gap('GAP'), speaker('SPEAKER');

  const SourceKind(this.wireName);
  final String wireName;
}

enum VersionKind {
  asr('ASR'), ai('AI'), user('USER'), rerecognition('RERECOGNITION'), gap('GAP');

  const VersionKind(this.wireName);
  final String wireName;
}

enum SemanticLayer {
  l0(0), l1(1), l2(2), l3(3);

  const SemanticLayer(this.level);
  final int level;
}

enum ArtifactState {
  processing('PROCESSING'), ready('READY'), failed('FAILED'), stale('STALE');

  const ArtifactState(this.wireName);
  final String wireName;
}

enum JobState {
  queued('QUEUED'), running('RUNNING'), succeeded('SUCCEEDED'),
  failed('FAILED'), cancelled('CANCELLED'), superseded('SUPERSEDED');

  const JobState(this.wireName);
  final String wireName;
}

/// 一条有序来源版本引用。
final class SourceVersionRef {
  const SourceVersionRef({
    required this.sourceId,
    required this.versionId,
    required this.sourceKind,
  });

  final String sourceId;
  final String versionId;
  final SourceKind sourceKind;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceId': sourceId,
        'versionId': versionId,
        'sourceKind': sourceKind.wireName,
      };

  static SourceVersionRef fromJson(Object? value) {
    if (value is! Map) throw const FormatException('sourceVersions 元素必须是对象');
    final Object? sourceId = value['sourceId'];
    final Object? versionId = value['versionId'];
    final Object? sourceKind = value['sourceKind'];
    if (sourceId is! String || sourceId.isEmpty) {
      throw const FormatException('sourceId 不能为空');
    }
    if (versionId is! String || versionId.isEmpty) {
      throw const FormatException('versionId 不能为空');
    }
    if (sourceKind is! String) {
      throw const FormatException('sourceKind 必须是字符串');
    }
    return SourceVersionRef(
      sourceId: sourceId,
      versionId: versionId,
      sourceKind: SourceKind.values.firstWhere(
        (SourceKind kind) => kind.wireName == sourceKind,
        orElse: () => throw FormatException('未知的 sourceKind：$sourceKind'),
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SourceVersionRef &&
      other.sourceId == sourceId &&
      other.versionId == versionId &&
      other.sourceKind == sourceKind;

  @override
  int get hashCode => Object.hash(sourceId, versionId, sourceKind);
}

/// 规范来源集模式版本；变更会改变所有哈希。
const String sourceSetSchema = 'echofold.source-set.v1';

/// 有序来源版本集合；禁止排序或去重。
final class SourceSet {
  SourceSet(List<SourceVersionRef> ordered)
      : ordered = List<SourceVersionRef>.unmodifiable(ordered) {
    if (ordered.isEmpty) {
      throw ArgumentError.value(ordered, 'ordered', '多源产物至少需要一个来源版本');
    }
    final Set<String> seen = <String>{};
    for (final SourceVersionRef ref in ordered) {
      if (!seen.add(ref.sourceId)) {
        throw ArgumentError.value(
          ordered, 'ordered', 'sourceId 重复：${ref.sourceId}；数组顺序有语义，禁止去重');
      }
    }
  }

  final List<SourceVersionRef> ordered;

  /// 规范 JSON：固定键顺序、无空白、数组顺序保留。
  String get canonicalJson => jsonEncode(<String, Object?>{
        'schema': sourceSetSchema,
        'sources': ordered.map((SourceVersionRef ref) => ref.toJson()).toList(),
      });

  late final String hash = sha256.convert(utf8.encode(canonicalJson)).toString();

  List<Map<String, Object?>> toJson() =>
      ordered.map((SourceVersionRef ref) => ref.toJson()).toList(growable: false);

  static SourceSet fromJson(Object? value, {String? expectedHash}) {
    if (value is! List) throw const FormatException('sourceVersions 必须是数组');
    final SourceSet set = SourceSet(
      value.map(SourceVersionRef.fromJson).toList(growable: false),
    );
    if (expectedHash != null && expectedHash != set.hash) {
      throw FormatException('sourceSetHash 不匹配：$expectedHash != ${set.hash}');
    }
    return set;
  }

  /// 逐项比较 ID、版本、顺序与类型。
  bool matches(SourceSet other) {
    if (hash != other.hash || ordered.length != other.ordered.length) return false;
    for (int index = 0; index < ordered.length; index++) {
      if (ordered[index] != other.ordered[index]) return false;
    }
    return true;
  }
}

/// 一段不可变转写版本。
final class TranscriptVersion {
  TranscriptVersion({
    required this.id,
    required this.segmentId,
    required this.kind,
    required this.layer,
    required this.text,
    required this.createdAtUtcMs,
    required this.finalizedAtUtcMs,
    required this.captureStartMs,
    required this.captureEndMs,
    this.parentVersionId,
    this.modelId,
    this.modelVersion,
    List<SourceVersionRef> sourceVersions = const <SourceVersionRef>[],
    this.isDefault = false,
  }) : sourceSet = sourceVersions.isEmpty ? null : SourceSet(sourceVersions) {
    if (id.isEmpty) throw ArgumentError.value(id, 'id', '不能为空');
    if (segmentId.isEmpty) {
      throw ArgumentError.value(segmentId, 'segmentId', '不能为空');
    }
    if (captureStartMs < 0 || captureEndMs < captureStartMs) {
      throw ArgumentError('音频区间非法：$captureStartMs..$captureEndMs');
    }
    if (kind != VersionKind.gap &&
        layer == SemanticLayer.l0 &&
        text.trim().isEmpty) {
      throw ArgumentError('TEXT 版本的正文不能为空白');
    }
    if (kind == VersionKind.gap && text != TranscriptSegment.gapDisplayText) {
      throw ArgumentError('GAP 版本的展示字面量必须为 ...');
    }
    if (parentVersionId == id) {
      throw ArgumentError('parentVersionId 不能指向自身');
    }
  }

  final String id;
  final String segmentId;
  final VersionKind kind;
  final SemanticLayer layer;
  final String text;
  final String? parentVersionId;
  final String? modelId;
  final String? modelVersion;
  final int createdAtUtcMs;
  final int finalizedAtUtcMs;
  final int captureStartMs;
  final int captureEndMs;
  final SourceSet? sourceSet;
  final bool isDefault;

  String? get sourceSetHash => sourceSet?.hash;
}

/// 一个不可变转写段。
final class TranscriptSegment {
  TranscriptSegment({
    required this.id,
    required this.sessionId,
    required this.kind,
    required this.ordinal,
    required this.capturedStartMs,
    required this.capturedEndMs,
    required this.chunkIds,
    this.sourceFinalIds = const <String>[],
    this.gapReason,
    this.defaultVersionId,
  }) {
    if (id.isEmpty || sessionId.isEmpty) {
      throw ArgumentError('段 ID 与会话 ID 不能为空');
    }
    if (capturedStartMs < 0 || capturedEndMs < capturedStartMs) {
      throw ArgumentError('段音频区间非法：$capturedStartMs..$capturedEndMs');
    }
    if (kind == SegmentKind.text) {
      if (sourceFinalIds.isEmpty) {
        throw ArgumentError('TEXT 段的 sourceFinalIds 不能为空');
      }
      if (sourceFinalIds.toSet().length != sourceFinalIds.length) {
        throw ArgumentError('TEXT 段的 sourceFinalIds 不能重复');
      }
      if (gapReason != null) throw ArgumentError('TEXT 段不得带 gapReason');
    } else {
      if (sourceFinalIds.isNotEmpty) {
        throw ArgumentError('GAP 段的 sourceFinalIds 必须为空');
      }
      if (gapReason != GapReason.asrOverload) {
        throw ArgumentError('GAP 段的 gapReason 必须为 ASR_OVERLOAD');
      }
    }
  }

  static const String gapDisplayText = '...';

  final String id;
  final String sessionId;
  final SegmentKind kind;
  final int ordinal;
  final List<String> sourceFinalIds;
  final int capturedStartMs;
  final int capturedEndMs;
  final List<String> chunkIds;
  final GapReason? gapReason;
  final String? defaultVersionId;

  bool get isGap => kind == SegmentKind.gap;
}

/// 当前会话的原始 FINAL 证据。
final class FinalSource {
  const FinalSource({
    required this.id,
    required this.sessionId,
    required this.text,
    required this.finalizedAtUtcMs,
    required this.captureStartedMonoNs,
    required this.captureEndedMonoNs,
    required this.capturedStartMs,
    required this.capturedEndMs,
    required this.chunkIds,
    required this.modelId,
    required this.modelVersion,
  });

  final String id;
  final String sessionId;
  final String text;
  final int finalizedAtUtcMs;
  final int captureStartedMonoNs;
  final int captureEndedMonoNs;
  final int capturedStartMs;
  final int capturedEndMs;
  final List<String> chunkIds;
  final String modelId;
  final String modelVersion;
}

/// 会话摘要。
final class SessionRecord {
  const SessionRecord({
    required this.id,
    required this.placeholderTitle,
    required this.createdAtUtcMs,
    required this.state,
    this.title,
    this.modelId,
    this.modelVersion,
    this.installationId,
    this.asrConfigHash,
    this.durationMs = 0,
    this.gapCount = 0,
    this.failureLabel,
    this.audioBytes = 0,
  });

  final String id;
  final String placeholderTitle;
  final int createdAtUtcMs;
  final SessionState state;
  final String? title;
  final String? modelId;
  final String? modelVersion;
  final String? installationId;
  final String? asrConfigHash;
  final int durationMs;
  final int gapCount;
  final String? failureLabel;
  final int audioBytes;

  String get displayTitle => title ?? placeholderTitle;
}

/// 音频块索引；只保存元数据。
final class AudioChunkRecord {
  const AudioChunkRecord({
    required this.id,
    required this.sessionId,
    required this.chunkSeq,
    required this.state,
    required this.createdAtUtcMs,
    required this.tempPath,
    this.finalPath,
    this.sealedAtUtcMs,
    this.capturedStartMs,
    this.capturedEndMs,
    this.durationMs,
    this.codec,
    this.sampleRate,
    this.bitRate,
    this.checksum,
    this.failureStage,
  });

  final String id;
  final String sessionId;
  final int chunkSeq;
  final ChunkState state;
  final int createdAtUtcMs;
  final String tempPath;
  final String? finalPath;
  final int? sealedAtUtcMs;
  final int? capturedStartMs;
  final int? capturedEndMs;
  final int? durationMs;
  final String? codec;
  final int? sampleRate;
  final int? bitRate;
  final String? checksum;
  final String? failureStage;
}

/// 语义产物（L1/L2/L3 或标题）。
final class SemanticArtifact {
  const SemanticArtifact({
    required this.id,
    required this.sessionId,
    required this.layer,
    required this.text,
    required this.state,
    required this.sourceSet,
    required this.promptVersion,
    required this.model,
    required this.createdAtUtcMs,
    this.segmentId,
    this.parentVersionId,
    this.citations = const <ArtifactCitation>[],
    this.errorCategory,
  });

  final String id;
  final String sessionId;
  final String? segmentId;
  final SemanticLayer layer;
  final String text;
  final ArtifactState state;
  final SourceSet sourceSet;
  final String promptVersion;
  final String model;
  final int createdAtUtcMs;
  final String? parentVersionId;
  final List<ArtifactCitation> citations;
  final String? errorCategory;

  String get sourceSetHash => sourceSet.hash;
}

/// 产物中对来源文字的引用范围。
final class ArtifactCitation {
  const ArtifactCitation({
    required this.sourceId,
    required this.versionId,
    required this.startChar,
    required this.endChar,
  });

  final String sourceId;
  final String versionId;
  final int startChar;
  final int endChar;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceId': sourceId,
        'versionId': versionId,
        'startChar': startChar,
        'endChar': endChar,
      };

  static ArtifactCitation fromJson(Object? value) {
    if (value is! Map) throw const FormatException('citation 必须是对象');
    return ArtifactCitation(
      sourceId: value['sourceId'] as String,
      versionId: value['versionId'] as String,
      startChar: value['startChar'] as int,
      endChar: value['endChar'] as int,
    );
  }
}

/// 标题展示状态。
final class TitlePresentation {
  const TitlePresentation({
    required this.sessionId,
    required this.placeholder,
    this.latestTitle,
    this.latestVersionId,
    this.sourceSet,
    this.generatedAtUtcMs,
  });

  final String sessionId;
  final String placeholder;
  final String? latestTitle;
  final String? latestVersionId;
  final SourceSet? sourceSet;
  final int? generatedAtUtcMs;

  String get displayTitle => latestTitle ?? placeholder;
}

String _two(int value) => value.toString().padLeft(2, '0');

/// 排序/展示用的本地时间标签。
String formatSessionDate(int utcMs) {
  final DateTime local =
      DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

/// 毫秒时长的人类可读格式。
String formatDuration(int ms) {
  final int totalSeconds = ms ~/ 1000;
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  if (hours > 0) return '$hours:${_two(minutes)}:${_two(seconds)}';
  return '$minutes:${_two(seconds)}';
}
