/// 回听音频引擎边界。
///
/// 生产实现用 just_audio（Android ExoPlayer）。普通倍速走 ExoPlayer 的
/// `PlaybackParameters(speed)`，pitch 保持 1.0，因此 1/1.5/2/3x 只改变时长不改变音高；
/// 真搓碟的变频/倒放由原生 PCM 通路单独负责，二者互斥。
library;

import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';

import 'playback_planner.dart';
import 'playback_timeline.dart';

/// 已加载的播放计划与时间轴。
final class LoadedPlayback {
  const LoadedPlayback(this.plan, this.timeline);

  final PlaybackPlan plan;
  final PlaybackTimeline timeline;
}

/// 可注入的音频引擎；测试用假实现记录调用，不触碰设备音频焦点。
abstract interface class PlaybackAudioEngine {
  /// 原录音绝对毫秒位置流；只在播放/seek 时推送，不按帧轮询。
  Stream<int> get positionSessionMs;

  /// 播放态流。
  Stream<bool> get playing;

  int get positionMs;

  bool get isPlaying;

  /// 载入计划并把位置放到 [initialSessionMs]；不自动播放。
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  });

  Future<void> play();

  Future<void> pause();

  Future<void> seekToSessionMs(int sessionMs);

  Future<void> setSpeed(double speed);

  Future<void> unload();

  Future<void> dispose();
}

/// just_audio 实现；所有位置对外换算为原录音绝对采音毫秒。
final class JustAudioPlaybackEngine implements PlaybackAudioEngine {
  JustAudioPlaybackEngine({AudioPlayer? player})
    : _player = player ?? AudioPlayer();

  final AudioPlayer _player;
  final StreamController<int> _positionController =
      StreamController<int>.broadcast();
  final StreamController<bool> _playingController =
      StreamController<bool>.broadcast();
  final List<StreamSubscription<Object?>> _subscriptions =
      <StreamSubscription<Object?>>[];
  Future<void> _operations = Future<void>.value();
  PlaybackTimeline? _timeline;
  int _currentIndex = 0;
  bool _sessionConfigured = false;
  int _reportedSessionMs = 0;

  @override
  Stream<int> get positionSessionMs => _positionController.stream;

  @override
  Stream<bool> get playing => _playingController.stream;

  @override
  int get positionMs => _reportedSessionMs;

  @override
  bool get isPlaying => _player.playing;

  @override
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) => _enqueue(() => _loadNow(plan, initialSessionMs: initialSessionMs));

  Future<LoadedPlayback> _loadNow(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) async {
    await _configureSession();
    final PlaybackTimeline timeline = PlaybackTimeline(plan);
    final List<AudioSource> sources = <AudioSource>[
      for (final PlaybackClip clip in plan.clips)
        ClippingAudioSource(
          child: AudioSource.file(clip.path),
          start: Duration(milliseconds: clip.startMs),
          end: Duration(milliseconds: clip.endMs),
          tag: clip.chunkId,
        ),
    ];
    if (sources.isEmpty) {
      throw const PlaybackEngineException('NO_AUDIO', '该区间没有可播放的音频证据');
    }
    final PlaybackLocation location = timeline.locate(initialSessionMs);
    _timeline = timeline;
    _currentIndex = location.clipIndex.clamp(0, sources.length - 1);
    _bindPositionStreams();
    try {
      await _player.setAudioSources(
        sources,
        preload: true,
        initialIndex: _currentIndex,
        initialPosition: Duration(milliseconds: location.clipMs),
      );
    } on PlayerException catch (error) {
      throw PlaybackEngineException('DECODE_FAILED', error.message ?? '音频无法解码');
    } on PlayerInterruptedException {
      throw const PlaybackEngineException('INTERRUPTED', '播放已被新的请求打断');
    }
    _reportedSessionMs = location.sessionMs;
    _positionController.add(_reportedSessionMs);
    return LoadedPlayback(plan, timeline);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seekToSessionMs(int sessionMs) async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    final PlaybackLocation location = timeline.locate(sessionMs);
    _currentIndex = location.clipIndex.clamp(0, timeline.plan.clips.length - 1);
    _reportedSessionMs = location.sessionMs;
    _positionController.add(_reportedSessionMs);
    await _player.seek(
      Duration(milliseconds: location.clipMs),
      index: _currentIndex,
    );
  }

  @override
  Future<void> setSpeed(double speed) => _player.setSpeed(speed);

  @override
  Future<void> unload() => _enqueue(_unloadNow);

  Future<void> _unloadNow() async {
    await _player.stop();
    _timeline = null;
    _reportedSessionMs = 0;
  }

  @override
  Future<void> dispose() async {
    await _operations;
    for (final StreamSubscription<Object?> subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _positionController.close();
    await _playingController.close();
    await _player.dispose();
  }

  /// 串行化会替换播放源的载入/卸载：退出或换会话时旧载入绝不能覆盖新会话。
  Future<T> _enqueue<T>(Future<T> Function() action) {
    final Completer<T> completer = Completer<T>();
    _operations = _operations.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  void _bindPositionStreams() {
    for (final StreamSubscription<Object?> subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    _subscriptions.add(_player.positionStream.listen(_onPosition));
    _subscriptions.add(
      _player.currentIndexStream.listen((int? index) {
        if (index != null) _currentIndex = index;
      }),
    );
    _subscriptions.add(
      _player.playerStateStream.listen((PlayerState state) {
        _playingController.add(state.playing);
        if (state.processingState == ProcessingState.completed) {
          final PlaybackTimeline? timeline = _timeline;
          if (timeline != null && !timeline.isEmpty) {
            _reportedSessionMs = timeline.lastPlayableMs;
            _positionController.add(_reportedSessionMs);
          }
        }
      }),
    );
  }

  void _onPosition(Duration position) {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    final int index = _currentIndex;
    final List<PlaybackClip> clips = timeline.plan.clips;
    if (index < 0 || index >= clips.length) return;
    final PlaybackClip clip = clips[index];
    final int within = position.inMilliseconds.clamp(0, clip.durationMs);
    final int sessionMs = (clip.sessionStartMs + within).clamp(
      clip.sessionStartMs,
      clip.sessionEndMs,
    );
    // 跨块瞬间可能先收到新块 position=0 而后才更新 currentIndex；按旧块换算会得到
    // 文件本地起点。播放中大幅回退一律忽略，等索引追上后再接受新位置。
    if (_player.playing && sessionMs < _reportedSessionMs - 400) return;
    if (sessionMs == _reportedSessionMs) return;
    _reportedSessionMs = sessionMs;
    _positionController.add(sessionMs);
  }

  Future<void> _configureSession() async {
    if (_sessionConfigured) return;
    final AudioSession session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.speech());
    _sessionConfigured = true;
  }
}

/// 引擎层稳定错误；控制器转换为用户可读失败。
final class PlaybackEngineException implements Exception {
  const PlaybackEngineException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PlaybackEngineException($code): $message';
}
