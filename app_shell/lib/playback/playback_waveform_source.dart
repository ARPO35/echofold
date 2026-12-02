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
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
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
  }) async {
    final List<AmplitudePoint> points = <AmplitudePoint>[];
    for (final PlaybackClip clip in plan.clips) {
      final String key = '${clip.path}#$intervalMs';
      List<_WavePoint> decoded = _cache[key] ?? const <_WavePoint>[];
      if (decoded.isEmpty) {
        decoded = await _decodeClip(clip.path, intervalMs, sessionId);
        if (decoded.isNotEmpty) _cache[key] = decoded;
      }
      for (final _WavePoint point in decoded) {
        final int capturedEndMs = clip.sessionStartMs + point.offsetMs;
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
    }
    points.sort(
      (AmplitudePoint a, AmplitudePoint b) =>
          a.capturedEndMs.compareTo(b.capturedEndMs),
    );
    return List<AmplitudePoint>.unmodifiable(points);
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
