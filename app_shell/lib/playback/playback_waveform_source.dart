/// 从真实 M4A/AAC 块解码播放波形。
///
/// 原生侧流式解码每条块并下采样为 RMS/峰值包络，不把整段 PCM 留在内存；Dart 只持有
/// 稀疏包络点。历史会话没有实时振幅，必须由本加载器提供，不能伪造随机波形。
///
/// 加载按“当前位置所在的块和相邻块”优先，只覆盖 [_loadWindowMs] 半径的有限窗口；
/// 每解出一块就通过 [PlaybackWaveformSource.load] 的 `onProgress` 增量交付，长会话
/// 不会先把整场累积完才显示。移到新位置时由控制器重新请求该处窗口，旧请求被取消，
/// 不再等与当前播放点无关的旧区间。
library;

import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/services.dart';

import '../app/app_contract.dart';
import 'playback_planner.dart';
import 'scratch_audio.dart' show MethodChannelScratchAudio;

/// 波形来源；测试注入固定点集。
abstract interface class PlaybackWaveformSource {
  /// 单次加载围绕 `priorityMs` 覆盖的有限窗口半径（毫秒）。
  ///
  /// 控制器用同一常量判断当前位置是否已覆盖、何时预取下一窗口；两侧合计约 4 分钟，
  /// 足够覆盖播放器约 12 秒的视口与搓碟 ±15 秒的拖动范围，又不至于整场驻留。
  static const int loadWindowMs = 120000;

  /// 加载播放位置附近的有限窗口波形。
  ///
  /// 当前 [priorityMs] 所在块先解码，其余按到播放点的距离由近及远；每解出一块就把
  /// 该块（已按 `capturedEndMs` 排序）的片段交给 [onProgress]，播放附近可以先行绘制。
  ///
  /// [shouldCancel] 在每块开始前与等待解码返回后检查，命中即停止后续块。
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
  /// 小块枚举缓存：LinkedHashMap 按访问顺序做小型 LRU，避免长会话累积上百块。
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
    final List<PlaybackClip> windowClips = <PlaybackClip>[
      for (final PlaybackClip clip in plan.clips)
        if (clip.sessionEndMs > windowStart && clip.sessionStartMs < windowEnd)
          clip,
    ];
    final List<PlaybackClip> ordered = _orderedClips(windowClips, center);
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
          // 空包络也缓存，避免静音块或已解码块每次移动都被重复解码。
          _cachePut(key, decoded);
        } on PlaybackWaveformException catch (error) {
          // 单块失败不能抹掉后续仍可解码的有效块；只在完全没有有效点时暴露。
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
        clipPoints.sort(
          (AmplitudePoint a, AmplitudePoint b) =>
              a.capturedEndMs.compareTo(b.capturedEndMs),
        );
        onProgress(List<AmplitudePoint>.unmodifiable(clipPoints));
      }
    }

    if (points.isEmpty && firstFailure != null) throw firstFailure;
    points.sort(
      (AmplitudePoint a, AmplitudePoint b) =>
          a.capturedEndMs.compareTo(b.capturedEndMs),
    );
    return List<AmplitudePoint>.unmodifiable(points);
  }

  /// 把文件内包络桶映射回片段对应的会话毫秒，并按块内片段与加载窗口的真实重叠裁剪。
  ///
  /// 非整点的窄裁剪（如转写段从块中段开始/结束）用桶的真实重叠范围保留样本，
  /// 既不因桶起点落在片段外而整段丢空，也不把桶的峰值伪造到别处或跨越真实缺口。
  List<AmplitudePoint> _clipPoints(
    List<_WavePoint> decoded,
    PlaybackClip clip,
    int windowStart,
    int windowEnd,
  ) {
    final int clipSessionStart = clip.sessionStartMs;
    final int clipSessionEnd = clip.sessionEndMs;
    final int keepFrom = math.max(clipSessionStart, windowStart);
    final int keepTo = math.min(clipSessionEnd, windowEnd);
    if (keepTo <= keepFrom) return const <AmplitudePoint>[];
    final List<AmplitudePoint> result = <AmplitudePoint>[];
    for (final _WavePoint point in decoded) {
      // 原生 offset 是块文件内偏移；endOffsetMs 是该桶真实音频结尾。
      final int fileStart = math.max(point.offsetMs, clip.startMs);
      final int fileEnd = math.min(point.endOffsetMs, clip.endMs);
      if (fileEnd <= fileStart) continue;
      final int capturedStart = math.max(
        clipSessionStart + (fileStart - clip.startMs),
        keepFrom,
      );
      final int capturedEnd = math.min(
        clipSessionStart + (fileEnd - clip.startMs),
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

  /// 播放位置所在块优先，相邻块按距离由近及远，让播放附近数据先到。
  List<PlaybackClip> _orderedClips(List<PlaybackClip> clips, int centerMs) {
    if (clips.length < 2) return clips;
    final List<PlaybackClip> ordered = List<PlaybackClip>.of(clips);
    int distance(PlaybackClip clip) {
      if (centerMs < clip.sessionStartMs) return clip.sessionStartMs - centerMs;
      if (centerMs > clip.sessionEndMs) return centerMs - clip.sessionEndMs;
      return 0;
    }

    ordered.sort((PlaybackClip a, PlaybackClip b) {
      final int byDistance = distance(a).compareTo(distance(b));
      if (byDistance != 0) return byDistance;
      // 中心正好落在相邻块交界时，优先取起点等于 center 的右侧块，
      // 让播放从交界继续向前时先拿到真正要播放的那块。
      return b.sessionStartMs.compareTo(a.sessionStartMs);
    });
    return ordered;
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
        // 峰值由原生按同一桶真实样本计算；兼容旧通道无 peak 时退回 rms。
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
