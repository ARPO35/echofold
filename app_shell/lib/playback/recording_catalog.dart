/// 原生录音目录的只读 DTO 与严格解析。
///
/// 原生 `FileSessionStore` / `FileChunkRepository` 是录音权威；这里只按
/// `recordings.list` 契约投影会话与块，不接收、不反写路径。字段缺失或类型不符
/// 一律抛 [FormatException]，避免把坏数据当成可播放/可导出。
library;

import '../domain/models.dart';

/// 一个原生音频块。
final class RecordingChunk {
  const RecordingChunk({
    required this.chunkId,
    required this.state,
    this.path,
    this.capturedStartMs,
    this.capturedEndMs,
    this.bytes,
    this.checksum,
  });

  final String chunkId;

  /// 只有已封存且文件仍存在的块才有绝对路径；其余为 null。
  final String? path;
  final ChunkState state;
  final int? capturedStartMs;
  final int? capturedEndMs;
  final int? bytes;
  final String? checksum;

  /// 原生已验证可播放：密封且给出路径。
  bool get playable => state == ChunkState.sealed && path != null;

  /// 严格解析一个块；未知状态或缺少标识即异常。
  static RecordingChunk parse(Object? raw) {
    final Map<Object?, Object?> map = _asMap(raw, 'chunk');
    final String chunkId = _requireString(map, 'chunkId');
    final String stateWire = _requireString(map, 'state');
    final ChunkState state = ChunkState.values.firstWhere(
      (ChunkState value) => value.wireName == stateWire,
      orElse: () => throw FormatException('未知的音频块状态：$stateWire'),
    );
    return RecordingChunk(
      chunkId: chunkId,
      path: _optionalString(map, 'path'),
      state: state,
      capturedStartMs: _optionalInt(map, 'capturedStartMs'),
      capturedEndMs: _optionalInt(map, 'capturedEndMs'),
      bytes: _optionalInt(map, 'bytes'),
      checksum: _optionalString(map, 'checksum'),
    );
  }
}

/// 一个原生会话及其有序块。
final class RecordingCatalogEntry {
  const RecordingCatalogEntry({
    required this.sessionId,
    required this.status,
    required this.createdAtUtcMs,
    required this.capturedMs,
    required this.chunks,
  });

  final String sessionId;

  /// 原生 `SessionStatus` 原值；[state] 负责严格映射。
  final String status;
  final int createdAtUtcMs;

  /// 原生索引报告的有效采集音频总长（不含暂停间隙）。
  final int capturedMs;
  final List<RecordingChunk> chunks;

  SessionState get state => SessionState.fromWireName(status);

  /// 录音/暂停/停止中都持有会话；回听与删除必须避开。
  bool get isActive =>
      state == SessionState.recording ||
      state == SessionState.paused ||
      state == SessionState.stopping;

  int get audioBytes =>
      chunks.fold(0, (int sum, RecordingChunk chunk) => sum + (chunk.bytes ?? 0));

  RecordingChunk? chunkById(String id) {
    for (final RecordingChunk chunk in chunks) {
      if (chunk.chunkId == id) return chunk;
    }
    return null;
  }

  static RecordingCatalogEntry parse(Object? raw) {
    final Map<Object?, Object?> map = _asMap(raw, 'session');
    final Object? chunksRaw = map['chunks'];
    if (chunksRaw is! List) {
      throw const FormatException('会话 chunks 必须是数组');
    }
    return RecordingCatalogEntry(
      sessionId: _requireString(map, 'sessionId'),
      status: _requireString(map, 'status'),
      createdAtUtcMs: _requireInt(map, 'createdAtUtcMs'),
      capturedMs: _requireInt(map, 'capturedMs'),
      chunks: List<RecordingChunk>.unmodifiable(
        chunksRaw.map(RecordingChunk.parse),
      ),
    );
  }
}

/// `recordings.list` 的完整返回：会话与尚未确认的删除墓碑。
final class RecordingCatalog {
  const RecordingCatalog({
    required this.sessions,
    required this.deletedSessionIds,
  });

  final List<RecordingCatalogEntry> sessions;
  final List<String> deletedSessionIds;

  RecordingCatalogEntry? byId(String sessionId) {
    for (final RecordingCatalogEntry entry in sessions) {
      if (entry.sessionId == sessionId) return entry;
    }
    return null;
  }

  /// 严格解析原生返回；顶层形状错误不得被当成“空目录”。
  static RecordingCatalog parse(Object? raw) {
    final Map<Object?, Object?> map = _asMap(raw, 'recordings.list');
    final Object? sessionsRaw = map['sessions'];
    final Object? deletedRaw = map['deletedSessionIds'];
    if (sessionsRaw is! List) {
      throw const FormatException('recordings.list.sessions 必须是数组');
    }
    if (deletedRaw is! List) {
      throw const FormatException('recordings.list.deletedSessionIds 必须是数组');
    }
    return RecordingCatalog(
      sessions: List<RecordingCatalogEntry>.unmodifiable(
        sessionsRaw.map(RecordingCatalogEntry.parse),
      ),
      deletedSessionIds: List<String>.unmodifiable(
        deletedRaw.map((Object? value) {
          if (value is! String || value.isEmpty) {
            throw const FormatException('deletedSessionIds 元素必须是非空字符串');
          }
          return value;
        }),
      ),
    );
  }
}

Map<Object?, Object?> _asMap(Object? raw, String label) {
  if (raw is! Map) {
    throw FormatException('$label 必须是对象');
  }
  return raw;
}

String _requireString(Map<Object?, Object?> map, String key) {
  final Object? value = map[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('$key 必须是非空字符串');
  }
  return value;
}

String? _optionalString(Map<Object?, Object?> map, String key) {
  final Object? value = map[key];
  if (value == null) return null;
  if (value is! String) {
    throw FormatException('$key 必须是字符串或 null');
  }
  return value;
}

int _requireInt(Map<Object?, Object?> map, String key) {
  final Object? value = map[key];
  if (value is! int) {
    throw FormatException('$key 必须是整数');
  }
  return value;
}

int? _optionalInt(Map<Object?, Object?> map, String key) {
  final Object? value = map[key];
  if (value == null) return null;
  if (value is! int) {
    throw FormatException('$key 必须是整数或 null');
  }
  return value;
}