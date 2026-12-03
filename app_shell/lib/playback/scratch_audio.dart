/// 搓碟（scratch）原生通路与配置。
///
/// 普通播放由 just_audio 保音高；本通路直接按 PCM 样本以带符号步长采样，频率随
/// 拖动速度变化，松手可执行 TapeStop 衰减。两条通路由控制器保证互斥。
///
/// 有声搓碟支持真实相邻块：控制器把当前窗口内首尾相接的片段一起交给原生解码，
/// 不把每个文件分块当成逻辑终点；只有真实缺口（时间不连续）才是边界。
library;

import 'package:flutter/services.dart';

/// TapeStop 缓动。
enum TapeStopEasing { linear, easeOutQuad, easeOutCubic }

/// 运行时搓碟配置。
///
/// [enabled] 对应设置页“搓碟缓动”开关：关闭时仍有变调/反向拖动，只关掉原生速率
/// 插值与松手 TapeStop。搓碟能力是否可用由 [PlaybackUi.scratchAvailable] 与原生
/// 通道决定，不受本开关影响。
final class ScratchConfig {
  const ScratchConfig({
    this.enabled = true,
    this.tapeStopMs = 180,
    this.easing = TapeStopEasing.easeOutCubic,
  });

  final bool enabled;
  final int tapeStopMs;
  final TapeStopEasing easing;

  ScratchConfig copyWith({
    bool? enabled,
    int? tapeStopMs,
    TapeStopEasing? easing,
  }) => ScratchConfig(
    enabled: enabled ?? this.enabled,
    tapeStopMs: tapeStopMs ?? this.tapeStopMs,
    easing: easing ?? this.easing,
  );

  String get easingName => switch (easing) {
    TapeStopEasing.linear => 'linear',
    TapeStopEasing.easeOutQuad => 'easeOutQuad',
    TapeStopEasing.easeOutCubic => 'easeOutCubic',
  };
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
  const ScratchSession({
    required this.positionMs,
    required this.windowStartMs,
    required this.windowEndMs,
  });

  final int positionMs;
  final int windowStartMs;
  final int windowEndMs;
}

/// 搓碟音频端口；测试用假实现模拟采样边界。
///
/// [gestureId] 是每次手势唯一的身份；原生只在 token 仍为当前手势时执行速率、
/// 位置与停止命令，杜绝旧 start/release 迟到污染下一次手势。
abstract interface class ScratchAudioPort {
  /// 以 [positionMs]（绝对采音毫秒）打开有界 PCM 窗口。
  ///
  /// [segments] 必须按时间升序且首尾相接；原生跨越相邻块连续采样。
  /// [rate] 为带符号时间轴倍率；[smoothing] 关闭时直接跟随目标速率。
  Future<ScratchSession> start({
    required int gestureId,
    required String sessionId,
    required List<ScratchSegment> segments,
    required int positionMs,
    required double rate,
    bool smoothing = true,
  });

  Future<void> setRate(
    double rate, {
    required int gestureId,
    bool smoothing = true,
  });

  /// 松手执行 TapeStop；返回停止时的绝对采音毫秒。
  Future<int> release({
    required int gestureId,
    required int tapeStopMs,
    required TapeStopEasing easing,
  });

  /// [gestureId] 为空表示强制停止（退出/销毁）；非空只停止该手势。
  Future<int> stop({int? gestureId});

  /// 该手势已失效时原生返回 -1，控制器据此降级为静默定位。
  Future<int> positionMs({required int gestureId});

  /// 就绪后把挂起阶段的拖动估算位置交接给音轨采样游标。
  Future<void> seek({required int gestureId, required int positionMs});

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
    bool smoothing = true,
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
        'smoothing': smoothing,
      },
    );
    return ScratchSession(
      positionMs: _int(result['positionMs']),
      windowStartMs: _int(result['windowStartMs']),
      windowEndMs: _int(result['windowEndMs']),
    );
  }

  @override
  Future<void> setRate(
    double rate, {
    required int gestureId,
    bool smoothing = true,
  }) => _call('scratch.rate', <String, Object?>{
    'gestureId': gestureId,
    'rate': rate,
    'smoothing': smoothing,
  });

  @override
  Future<int> release({
    required int gestureId,
    required int tapeStopMs,
    required TapeStopEasing easing,
  }) async {
    final Map<String, Object?> result = await _call(
      'scratch.release',
      <String, Object?>{
        'gestureId': gestureId,
        'tapeStopMs': tapeStopMs,
        'easing': switch (easing) {
          TapeStopEasing.linear => 'linear',
          TapeStopEasing.easeOutQuad => 'easeOutQuad',
          TapeStopEasing.easeOutCubic => 'easeOutCubic',
        },
      },
    );
    return _int(result['positionMs']);
  }

  @override
  Future<int> stop({int? gestureId}) async => _int(
    (await _call('scratch.stop', gestureId == null
            ? null
            : <String, Object?>{'gestureId': gestureId}))['positionMs'],
  );

  @override
  Future<int> positionMs({required int gestureId}) async => _int(
    (await _call('scratch.position', <String, Object?>{
      'gestureId': gestureId,
    }))['positionMs'],
  );

  @override
  Future<void> seek({required int gestureId, required int positionMs}) =>
      _call('scratch.seek', <String, Object?>{
        'gestureId': gestureId,
        'positionMs': positionMs,
      });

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
