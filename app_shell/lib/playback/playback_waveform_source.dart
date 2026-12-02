/// 从真实 M4A/AAC 块解码播放波形。
///
/// 原生侧流式解码每条块并下采样为 RMS 包络，不把整段 PCM 留在内存；Dart 只持有
/// 稀疏包络点。历史会话没有实时振幅，必须由本加载器提供，不能伪造随机波形。
library;

import 'package:flutter/services.dart';

import '../app/app_contract.dart';
import 'playback_planner.dart';
import 'scratch_audio.dart' show MethodChannelScratchAudio;

/// 波形来源；测试注入固定点集。
abstract interface class PlaybackWaveformSource {
  /// [priorityMs] 所在块先解码；首个真正产出点的块通过 [onProgress] 交付一次
  /// 已排序片段，播放位置附近可以先行绘制。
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
  final Map<String, List<_WavePoint>> _cache = <String, List<_WavePoint>>{};

  @override
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final List<PlaybackClip> ordered = _orderedClips(plan.clips, priorityMs);
    final List<AmplitudePoint> points = <AmplitudePoint>[];
    PlaybackWaveformException? firstFailure;
    bool deliveredProgress = false;

    bool cancelled() => shouldCancel?.call() ?? false;

    for (final PlaybackClip clip in ordered) {
      if (cancelled()) break;
      final String key = '${clip.path}#$intervalMs';
      List<_WavePoint> decoded = _cache[key] ?? const <_WavePoint>[];
      if (decoded.isEmpty) {
        try {
          decoded = await _decodeClip(clip.path, intervalMs, sessionId);
          if (decoded.isNotEmpty) _cache[key] = decoded;
        } on PlaybackWaveformException catch (error) {
          // 单块失败不能抹掉后续仍可解码的有效块；只在完全没有有效点时暴露。
          firstFailure ??= error;
          continue;
        }
        if (cancelled()) break;
      }
      final int lengthBefore = points.length;
      for (final _WavePoint point in decoded) {
        // 原生解码 offset 是文件内偏移；clip 可能只取块内一段，先减 clip.startMs
        // 再加回该片段对应的原始采音起始毫秒。
        if (point.offsetMs < clip.startMs || point.offsetMs > clip.endMs) {
          continue;
        }
        final int capturedEndMs =
            clip.sessionStartMs + (point.offsetMs - clip.startMs);
        if (capturedEndMs < clip.sessionStartMs ||
            capturedEndMs > clip.sessionEndMs) {
          continue;
        }
        points.add(
          AmplitudePoint(
            monoNs: 0,
            capturedEndMs: capturedEndMs,
            rms: point.rms,
            peak: point.rms,
          ),
        );
      }
      // 渐进进度只交付首个非空块的一份独立排序快照；后续累积不做重复排序，
      // 由末尾一次 sort/unmodifiable 收口，避免长录音的 O(n²) 复制与排序。
      if (!deliveredProgress &&
          onProgress != null &&
          points.length > lengthBefore) {
        deliveredProgress = true;
        final List<AmplitudePoint> snapshot = List<AmplitudePoint>.of(points)
          ..sort(
            (AmplitudePoint a, AmplitudePoint b) =>
                a.capturedEndMs.compareTo(b.capturedEndMs),
          );
        onProgress(List<AmplitudePoint>.unmodifiable(snapshot));
      }
    }

    if (points.isEmpty && firstFailure != null) throw firstFailure;
    points.sort(
      (AmplitudePoint a, AmplitudePoint b) =>
          a.capturedEndMs.compareTo(b.capturedEndMs),
    );
    return List<AmplitudePoint>.unmodifiable(points);
  }

  /// 播放位置所在块优先，其余块保持计划顺序，让播放附近数据先到。
  List<PlaybackClip> _orderedClips(List<PlaybackClip> clips, int? priorityMs) {
    if (priorityMs == null || clips.length < 2) return clips;
    final int index = clips.indexWhere(
      (PlaybackClip clip) =>
          priorityMs >= clip.sessionStartMs && priorityMs <= clip.sessionEndMs,
    );
    if (index <= 0) return clips;
    return <PlaybackClip>[
      clips[index],
      ...clips.sublist(0, index),
      ...clips.sublist(index + 1),
    ];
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
        points.add(_WavePoint(offset, rms.toDouble().clamp(0.0, 1.0)));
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
  const _WavePoint(this.offsetMs, this.rms);

  final int offsetMs;
  final double rms;
}
