/// 从真实 M4A/AAC 块解码播放波形。
/// 原生侧流式解码每条块并下采样为 RMS/峰值包络；Dart 只持有稀疏包络点。
/// 加载按当前位置附近的有限窗口优先，每解出一块就通过 onProgress 增量交付。
library;

import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/services.dart';

import '../app/app_contract.dart';
import 'playback_planner.dart';
import 'scratch_audio.dart' show MethodChannelScratchAudio;

int _byCapturedEnd(AmplitudePoint a, AmplitudePoint b) =>
    a.capturedEndMs.compareTo(b.capturedEndMs);

/// 波形来源；测试注入固定点集。
abstract interface class PlaybackWaveformSource {
  /// 单次加载围绕 priorityMs 覆盖的有限窗口半径（毫秒）。
  static const int loadWindowMs = 120000;

  /// 加载播放位置附近的有限窗口波形；当前 priorityMs 所在块先解码，
  /// 其余按距离由近及远。shouldCancel 在每块开始前与解码返回后检查。
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  });
}

/// 原生解码失败；波形缺失不阻塞播放，但会作为可见失败交给页面。
final class PlaybackWaveformException implements Exception {
  const PlaybackWaveformException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PlaybackWaveformException($code): $message';
}

/// 生产实现：按块解码并拼接原始采音毫秒。
final class NativePlaybackWaveformSource implements PlaybackWaveformSource {
  NativePlaybackWaveformSource({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel(MethodChannelScratchAudio.playbackScratchChannel);

  final MethodChannel _channel;
  /// 小块枚举缓存：LinkedHashMap 按访问顺序做小型 LRU。
  static const int _cacheLimit = 24;
  final LinkedHashMap<String, List<_WavePoint>> _cache =
      LinkedHashMap<String, List<_WavePoint>>();

  List<_WavePoint>? _cacheGet(String key) {
    final List<_WavePoint>? cached = _cache.remove(key);
    if (cached != null) _cache[key] = cached;
    return cached;
  }

  void _cachePut(String key, List<_WavePoint> value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > _cacheLimit) {
      _cache.remove(_cache.keys.first);
    }
  }

  @override
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final int center = priorityMs ?? plan.startMs;
    final int windowStart = center - PlaybackWaveformSource.loadWindowMs;
    final int windowEnd = center + PlaybackWaveformSource.loadWindowMs;
    final List<PlaybackClip> ordered = _orderedClips(<PlaybackClip>[
      for (final PlaybackClip clip in plan.clips)
        if (clip.sessionEndMs > windowStart && clip.sessionStartMs < windowEnd)
          clip,
    ], center);
    final List<AmplitudePoint> points = <AmplitudePoint>[];
    PlaybackWaveformException? firstFailure;
    bool cancelled() => shouldCancel?.call() ?? false;

    for (final PlaybackClip clip in ordered) {
      if (cancelled()) break;
      final String key = '${clip.path}#$intervalMs';
      List<_WavePoint>? decoded = _cacheGet(key);
      if (decoded == null) {
        try {
          decoded = await _decodeClip(clip.path, intervalMs, sessionId);
          // 空包络也缓存，避免静音块或已解码块被重复解码。
          _cachePut(key, decoded);
        } on PlaybackWaveformException catch (error) {
          // 单块失败不抹掉后续有效块；只在完全没有有效点时暴露。
          firstFailure ??= error;
          continue;
        }
        if (cancelled()) break;
      }
      final List<AmplitudePoint> clipPoints = _clipPoints(
        decoded,
        clip,
        windowStart,
        windowEnd,
      );
      if (clipPoints.isEmpty) continue;
      points.addAll(clipPoints);
      if (onProgress != null) {
        clipPoints.sort(_byCapturedEnd);
        onProgress(List<AmplitudePoint>.unmodifiable(clipPoints));
      }
    }

    if (points.isEmpty && firstFailure != null) throw firstFailure;
    points.sort(_byCapturedEnd);
    return List<AmplitudePoint>.unmodifiable(points);
  }

  /// 把文件内包络桶映射回会话毫秒，并按片段与加载窗口的真实重叠裁剪。
  List<AmplitudePoint> _clipPoints(
    List<_WavePoint> decoded,
    PlaybackClip clip,
    int windowStart,
    int windowEnd,
  ) {
    final int keepFrom = math.max(clip.sessionStartMs, windowStart);
    final int keepTo = math.min(clip.sessionEndMs, windowEnd);
    if (keepTo <= keepFrom) return const <AmplitudePoint>[];
    final List<AmplitudePoint> result = <AmplitudePoint>[];
    for (final _WavePoint point in decoded) {
      final int fileStart = math.max(point.offsetMs, clip.startMs);
      final int fileEnd = math.min(point.endOffsetMs, clip.endMs);
      if (fileEnd <= fileStart) continue;
      final int capturedStart = math.max(
        clip.sessionStartMs + (fileStart - clip.startMs),
        keepFrom,
      );
      final int capturedEnd = math.min(
        clip.sessionStartMs + (fileEnd - clip.startMs),
        keepTo,
      );
      if (capturedEnd <= capturedStart) continue;
      result.add(
        AmplitudePoint(
          monoNs: 0,
          capturedEndMs: capturedEnd,
          rms: point.rms,
          peak: point.peak,
        ),
      );
    }
    return result;
  }

  /// 播放位置所在块优先，相邻块按距离由近及远。
  List<PlaybackClip> _orderedClips(List<PlaybackClip> clips, int centerMs) {
    if (clips.length < 2) return clips;
    int distance(PlaybackClip clip) {
      if (centerMs < clip.sessionStartMs) return clip.sessionStartMs - centerMs;
      if (centerMs > clip.sessionEndMs) return centerMs - clip.sessionEndMs;
      return 0;
    }

    return List<PlaybackClip>.of(clips)..sort((PlaybackClip a, PlaybackClip b) {
      final int byDistance = distance(a).compareTo(distance(b));
      if (byDistance != 0) return byDistance;
      // 交界处优先取起点等于 center 的右侧块。
      return b.sessionStartMs.compareTo(a.sessionStartMs);
    });
  }

  Future<List<_WavePoint>> _decodeClip(
    String path,
    int intervalMs,
    String? sessionId,
  ) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'waveform.chunk',
        <String, Object?>{
          'path': path,
          'intervalMs': intervalMs,
          'sessionId': sessionId,
        },
      );
      if (raw is! Map) return const <_WavePoint>[];
      final Object? listRaw = raw['points'];
      if (listRaw is! List) return const <_WavePoint>[];
      final List<_WavePoint> points = <_WavePoint>[];
      for (final Object? item in listRaw) {
        if (item is! Map) continue;
        final Object? offset = item['offsetMs'];
        final Object? rms = item['rms'];
        if (offset is! int || rms is! num || !rms.isFinite) continue;
        final Object? endOffset = item['endOffsetMs'];
        final int endOffsetMs = endOffset is int && endOffset > offset
            ? endOffset
            : offset + intervalMs;
        final Object? peak = item['peak'];
        final double rmsValue = rms.toDouble().clamp(0.0, 1.0);
        // 峰值取原生同桶实测值；兼容旧通道无 peak 时退回 rms。
        final double peakValue = peak is num && peak.isFinite
            ? peak.toDouble().clamp(0.0, 1.0)
            : rmsValue;
        points.add(_WavePoint(offset, endOffsetMs, rmsValue, peakValue));
      }
      return points;
    } on PlatformException catch (error) {
      throw PlaybackWaveformException(error.code, error.message ?? '波形解码失败');
    } on MissingPluginException {
      throw const PlaybackWaveformException(
        'WAVEFORM_UNAVAILABLE',
        '当前构建未注册波形解码通道',
      );
    }
  }
}

final class _WavePoint {
  const _WavePoint(this.offsetMs, this.endOffsetMs, this.rms, this.peak);

  final int offsetMs;
  final int endOffsetMs;
  final double rms;
  final double peak;
}
