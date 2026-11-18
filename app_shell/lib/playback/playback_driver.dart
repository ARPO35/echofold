/// 回听播放的可注入边界。
///
/// 生产默认使用 [SessionPlaybackService]（just_audio/audio_session）；测试用假驱动记录计划，
/// 不触碰设备音频焦点。计划本身由 [PlaybackPlanner] 生成，绝不在块之间插入暂停静音。
library;

import 'playback_planner.dart';
import 'session_playback_service.dart';

/// 播放一个已生成的跨块计划。
abstract interface class PlaybackDriver {
  Future<void> play(PlaybackPlan plan);

  Future<void> stop();

  Future<void> dispose();
}

/// 默认实现：委托给现有跨块播放器。
final class JustAudioPlaybackDriver implements PlaybackDriver {
  JustAudioPlaybackDriver({SessionPlaybackService? service})
      : _service = service ?? SessionPlaybackService();

  final SessionPlaybackService _service;

  @override
  Future<void> play(PlaybackPlan plan) => _service.play(plan);

  @override
  Future<void> stop() => _service.stop();

  @override
  Future<void> dispose() => _service.dispose();
}