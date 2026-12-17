/// 搓碟（scratch）原生通路与配置：拖动、点击启停与松手交接共用同一个原生采样读头。
/// 有声搓碟把锚点所在全部首尾相接片段交给原生；真实缺口才是边界。
library;

import 'package:flutter/services.dart';

/// 运行时搓碟配置。
/// [dragInertiaMs] 是拖动目标误差换算速度的惯性时长；[tapeStopMs] 是点击启停与
/// 松手恢复播放的过渡时长。
final class ScratchConfig {
  const ScratchConfig({this.dragInertiaMs = 100, this.tapeStopMs = 180});

  final int dragInertiaMs;
  final int tapeStopMs;

  ScratchConfig copyWith({int? dragInertiaMs, int? tapeStopMs}) => ScratchConfig(
    dragInertiaMs: dragInertiaMs ?? this.dragInertiaMs,
    tapeStopMs: tapeStopMs ?? this.tapeStopMs,
  );
}

/// 一段真实相邻音频块；绝对采音毫秒。
final class ScratchSegment {
  const ScratchSegment({
    required this.path,
    required this.sessionStartMs,
    required this.sessionEndMs,
    required this.startMs,
  });

  final String path;
  final int sessionStartMs;
  final int sessionEndMs;
  /// 块内偏移：该片段在文件中的起始毫秒，必须随原生解码一起裁剪。
  final int startMs;

  Map<String, Object?> toMap() => <String, Object?>{
    'path': path,
    'sessionStartMs': sessionStartMs,
    'sessionEndMs': sessionEndMs,
    'startMs': startMs,
  };
}

/// 一次搓碟会话的原生窗口（绝对采音毫秒）。
final class ScratchSession {
  const ScratchSession({required this.positionMs});

  final int positionMs;
}

/// 搓碟音频端口；测试用假实现模拟采样边界。
/// [gestureId] 是每次手势/过渡唯一的身份，旧命令不得污染下一次手势。
abstract interface class ScratchAudioPort {
  Future<ScratchSession> start({
    required int gestureId,
    required String sessionId,
    required List<ScratchSegment> segments,
    required int positionMs,
    required double rate,
  });

  Future<void> drag({
    required int gestureId,
    required int positionMs,
    required int inertiaMs,
  });

  /// 从同一实际速度按音频帧积分的常加速度收敛到 [targetRate]；
  /// 返回目标达成时的绝对采音毫秒，过期/失效返回 -1。
  Future<int> transition({
    required int gestureId,
    required double targetRate,
    required int durationMs,
  });

  /// [gestureId] 为空表示强制停止；非空只停止该手势。
  Future<int> stop({int? gestureId});

  /// 该手势已失效时原生返回 -1，控制器据此降级为静默定位。
  Future<int> positionMs({required int gestureId});

  Future<void> dispose();
}

/// 搓碟通路错误。
final class ScratchException implements Exception {
  const ScratchException(this.code, this.message);

  final String code;
  final String message;

  bool get unavailable =>
      code == 'SCRATCH_UNAVAILABLE' ||
      code == 'PLAYBACK_UNAVAILABLE' ||
      code == 'MissingPluginException';

  @override
  String toString() => 'ScratchException($code): $message';
}

/// 方法通道实现；通道由主 Activity 注册（见 PlaybackScratchBridge）。
final class MethodChannelScratchAudio implements ScratchAudioPort {
  MethodChannelScratchAudio({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(playbackScratchChannel);

  static const String playbackScratchChannel =
      'com.echofold.app/playback_scratch';

  final MethodChannel _channel;

  @override
  Future<ScratchSession> start({
    required int gestureId,
    required String sessionId,
    required List<ScratchSegment> segments,
    required int positionMs,
    required double rate,
  }) async {
    final Map<String, Object?> result = await _call(
      'scratch.start',
      <String, Object?>{
        'gestureId': gestureId,
        'sessionId': sessionId,
        'segments': segments
            .map((ScratchSegment segment) => segment.toMap())
            .toList(growable: false),
        'positionMs': positionMs,
        'rate': rate,
      },
    );
    return ScratchSession(positionMs: _int(result['positionMs']));
  }

  @override
  Future<void> drag({
    required int gestureId,
    required int positionMs,
    required int inertiaMs,
  }) => _call('scratch.drag', <String, Object?>{
    'gestureId': gestureId,
    'positionMs': positionMs,
    'inertiaMs': inertiaMs,
  });

  @override
  Future<int> transition({
    required int gestureId,
    required double targetRate,
    required int durationMs,
  }) async => _int(
    (await _call('scratch.transition', <String, Object?>{
      'gestureId': gestureId,
      'targetRate': targetRate,
      'durationMs': durationMs,
    }))['positionMs'],
  );

  @override
  Future<int> stop({int? gestureId}) async => _int(
    (await _call(
      'scratch.stop',
      gestureId == null ? null : <String, Object?>{'gestureId': gestureId},
    ))['positionMs'],
  );

  @override
  Future<int> positionMs({required int gestureId}) async => _int(
    (await _call('scratch.position', <String, Object?>{
      'gestureId': gestureId,
    }))['positionMs'],
  );

  @override
  Future<void> dispose() async {
    try {
      await _call('scratch.dispose', null);
    } on ScratchException {
      // Activity 已销毁时通道不可用；原生资源由 onDestroy 兜底释放。
    }
  }

  Future<Map<String, Object?>> _call(
    String method,
    Map<String, Object?>? arguments,
  ) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        method,
        arguments,
      );
      if (raw is! Map) return const <String, Object?>{};
      return raw.map(
        (Object? key, Object? value) =>
            MapEntry<String, Object?>(key.toString(), value),
      );
    } on PlatformException catch (error) {
      throw ScratchException(error.code, error.message ?? '搓碟不可用');
    } on MissingPluginException {
      throw const ScratchException('SCRATCH_UNAVAILABLE', '当前构建未注册搓碟原生通道');
    }
  }

  static int _int(Object? value) => value is int ? value : 0;
}
