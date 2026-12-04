/// 从原生录音目录取得真实媒体路径并生成播放计划。
///
/// 原生 `recordings.list` 仍是唯一权威；本模块不接收 Flutter 传入路径，也不反写索引。
/// 播放位置使用原生块的 `capturedStartMs/capturedEndMs`（不含暂停间隙）。
library;

import 'package:flutter/services.dart';

import '../diagnostics/platform_invoker.dart';
import '../domain/models.dart';
import '../native/platform_contracts.dart';
import 'playback_planner.dart';
import 'recording_catalog.dart';

/// 播放计划来源；测试注入内存计划，不触碰平台通道。
abstract interface class PlaybackMediaSource {
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  });
}

/// 播放计划不可用的稳定错误。
final class PlaybackSourceException implements Exception {
  const PlaybackSourceException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PlaybackSourceException($code): $message';
}

/// 生产实现：读取 `recordings.list`，过滤会话/块并裁剪到请求区间。
///
/// 目录访问、可播块转换与计划校验集中在这里：任何调用方（回听控制器、
/// `SessionOperations`）都拿到同一份 [PlaybackSourceException] 稳定错误码。
final class NativePlaybackMediaSource implements PlaybackMediaSource {
  NativePlaybackMediaSource({PlatformInvoker? invoker})
    : _invoker = invoker ?? MethodChannelPlatformInvoker();

  final PlatformInvoker _invoker;

  @override
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  }) async {
    final RecordingCatalog catalog;
    try {
      final Object? raw = await _invoker.invoke(PlatformMethods.recordingsList);
      catalog = RecordingCatalog.parse(raw);
    } on PlaybackSourceException {
      rethrow;
    } on PlatformException catch (error) {
      // 原生错误码原样透传（如 RECORDINGS_UNAVAILABLE），不再包成通用字符串。
      throw PlaybackSourceException(error.code, error.message ?? '读取录音目录失败');
    } on MissingPluginException {
      throw const PlaybackSourceException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录通道不可用',
      );
    } on FormatException catch (error) {
      throw PlaybackSourceException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录字段非法：${error.message}',
      );
    } catch (error) {
      throw PlaybackSourceException(
        PlatformErrorCodes.recordingsUnavailable,
        '读取录音目录失败：$error',
      );
    }
    final RecordingCatalogEntry? entry = catalog.byId(sessionId);
    if (entry == null) {
      throw const PlaybackSourceException(
        PlatformErrorCodes.sessionNotFound,
        '未知录音会话，无法播放',
      );
    }
    // 录音/停止中不能回听；暂停态由上层决定（可听已封存块），这里不改既有语义。
    if (entry.state == SessionState.recording ||
        entry.state == SessionState.stopping) {
      throw const PlaybackSourceException(
        PlatformErrorCodes.sessionActive,
        '录音进行中，请先手动暂停录音后再回听',
      );
    }
    final int resolvedStart = startMs ?? 0;
    final int resolvedEnd = endMs ?? _sessionEndMs(entry);
    if (resolvedStart < 0 || resolvedEnd < resolvedStart) {
      throw PlaybackSourceException(
        'INVALID_RANGE',
        '播放区间非法：$resolvedStart..$resolvedEnd',
      );
    }
    final List<AudioChunkRecord> chunks = <AudioChunkRecord>[];
    for (int index = 0; index < entry.chunks.length; index++) {
      final RecordingChunk chunk = entry.chunks[index];
      if (chunkIds != null &&
          chunkIds.isNotEmpty &&
          !chunkIds.contains(chunk.chunkId)) {
        continue;
      }
      chunks.add(_toRecord(chunk, index, sessionId));
    }
    final PlaybackPlan plan = PlaybackPlanner.plan(
      chunks: chunks,
      startMs: resolvedStart,
      endMs: resolvedEnd,
    );
    if (plan.clips.isEmpty) {
      final String reason = plan.unavailable.isEmpty
          ? '该会话没有可播放的音频证据'
          : plan.unavailable.first.reason;
      throw PlaybackSourceException('NO_AUDIO', reason);
    }
    return plan;
  }

  int _sessionEndMs(RecordingCatalogEntry entry) {
    int end = entry.capturedMs;
    for (final RecordingChunk chunk in entry.chunks) {
      final int? chunkEnd = chunk.capturedEndMs;
      if (chunkEnd != null && chunkEnd > end) end = chunkEnd;
    }
    return end;
  }

  AudioChunkRecord _toRecord(
    RecordingChunk chunk,
    int index,
    String sessionId,
  ) {
    final ChunkState state =
        chunk.state == ChunkState.sealed && chunk.path == null
        ? ChunkState.corrupt
        : chunk.state;
    return AudioChunkRecord(
      id: chunk.chunkId,
      sessionId: sessionId,
      chunkSeq: index,
      state: state,
      createdAtUtcMs: 0,
      tempPath: '',
      finalPath: chunk.path,
      capturedStartMs: chunk.capturedStartMs,
      capturedEndMs: chunk.capturedEndMs,
      checksum: chunk.checksum,
    );
  }
}
