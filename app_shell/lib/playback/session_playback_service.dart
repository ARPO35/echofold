/// 使用 just_audio/audio_session 的跨块回听服务。
///
/// 录音中不得调用本服务；由控制器在调用前拦截并提示用户先手动暂停。
/// 交互式播放（位置/倍速/seek）由 [PlaybackEngine] 承担，本类保留旧
/// `PlaybackDriver` 的一次性整段回听入口，不复制媒体加载逻辑。
library;

import 'playback_engine.dart';
import 'playback_planner.dart';

/// 回听失败；`code` 供诊断，`message` 为用户可读原因。
final class PlaybackException implements Exception {
  const PlaybackException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PlaybackException($code): $message';
}

/// 跨块播放器。
final class SessionPlaybackService {
  SessionPlaybackService({PlaybackAudioEngine? engine})
    : _engine = engine ?? JustAudioPlaybackEngine();

  final PlaybackAudioEngine _engine;

  bool get isPlaying => _engine.isPlaying;

  int get positionMs => _engine.positionMs;

  /// 载入并播放一个计划；`complete=false` 时仍播放可验证片段，调用方负责展示缺口。
  Future<void> play(PlaybackPlan plan) async {
    if (plan.clips.isEmpty) {
      throw const PlaybackException('NO_AUDIO', '该区间没有可播放的音频证据');
    }
    try {
      await _engine.load(plan, initialSessionMs: plan.startMs);
      await _engine.play();
    } on PlaybackEngineException catch (error) {
      throw PlaybackException(error.code, error.message);
    }
  }

  Future<void> pause() => _engine.pause();

  Future<void> resume() => _engine.play();

  Future<void> stop() async {
    await _engine.pause();
    await _engine.unload();
  }

  Future<void> dispose() => _engine.dispose();
}
