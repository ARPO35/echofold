/// 回听会话控制器：真实媒体、居中波形、拖动定位与 DJ 搓碟。
///
/// 位置与时长统一使用原录音绝对采音毫秒；切块由播放计划与时间轴映射隐藏。
/// 录音/播放互斥由页面保证：本控制器绝不发送录音命令，也不会自动暂停采集。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../app/app_contract.dart';
import 'playback_engine.dart';
import 'playback_media_source.dart';
import 'playback_planner.dart';
import 'playback_timeline.dart';
import 'playback_waveform_source.dart';
import 'scratch_audio.dart';

/// 播放阶段。
enum PlaybackPhase {
  idle,
  loading,
  ready,
  playing,
  paused,
  scrubbing,
  scratching,
  ended,
  failed,
}

/// 页面直接消费的不可变播放视图。
final class PlaybackUi {
  const PlaybackUi({
    required this.sessionId,
    required this.segmentId,
    required this.phase,
    required this.playing,
    required this.positionMs,
    required this.durationMs,
    required this.speed,
    required this.amplitudes,
    required this.waveformLoading,
    required this.scratch,
    required this.scratchAvailable,
    this.failure,
    this.waveformMessage,
  });

  const PlaybackUi.idle()
    : sessionId = null,
      segmentId = null,
      phase = PlaybackPhase.idle,
      playing = false,
      positionMs = 0,
      durationMs = 0,
      speed = 1,
      amplitudes = const <AmplitudePoint>[],
      waveformLoading = false,
      scratch = const ScratchConfig(),
      scratchAvailable = true,
      failure = null,
      waveformMessage = null;

  final String? sessionId;
  final String? segmentId;
  final PlaybackPhase phase;
  final bool playing;

  /// 原录音绝对采音毫秒。
  final int positionMs;
  final int durationMs;
  final double speed;
  final List<AmplitudePoint> amplitudes;
  final bool waveformLoading;

  /// 搓碟配置（[ScratchConfig.enabled] 只控制缓动/TapeStop，不关闭变调拖动）。
  final ScratchConfig scratch;

  /// 平台是否具备有声搓碟能力；false 时波形拖动退化为静默 seek。
  final bool scratchAvailable;
  final AppFailure? failure;
  final String? waveformMessage;

  bool get active => sessionId != null;

  bool get busy => phase == PlaybackPhase.loading;

  bool get canPlay =>
      active &&
      phase != PlaybackPhase.loading &&
      phase != PlaybackPhase.failed &&
      durationMs > 0;
}

/// 播放控制器；本身就是 [ValueListenable]，供页面局部重建。
final class PlaybackController extends ValueNotifier<PlaybackUi> {
  PlaybackController({
    PlaybackAudioEngine? engine,
    PlaybackMediaSource? source,
    PlaybackWaveformSource? waveformSource,
    ScratchAudioPort? scratch,
    ScratchConfig scratchConfig = const ScratchConfig(),
    ValueListenable<bool>? scratchEnabled,
  }) : _engine = engine ?? JustAudioPlaybackEngine(),
       _source = source ?? NativePlaybackMediaSource(),
       _waveformSource = waveformSource ?? NativePlaybackWaveformSource(),
       _scratch = scratch ?? MethodChannelScratchAudio(),
       _config = scratchEnabled == null
           ? scratchConfig
           : scratchConfig.copyWith(enabled: scratchEnabled.value),
       _scratchEnabledSource = scratchEnabled,
       super(const PlaybackUi.idle()) {
    _positionSubscription = _engine.positionSessionMs.listen(_onEnginePosition);
    _playingSubscription = _engine.playing.listen(_onEnginePlaying);
    scratchEnabled?.addListener(_onScratchEnabledChanged);
  }

  final PlaybackAudioEngine _engine;
  final PlaybackMediaSource _source;
  final PlaybackWaveformSource _waveformSource;
  final ScratchAudioPort _scratch;
  final ValueListenable<bool>? _scratchEnabledSource;

  late final StreamSubscription<int> _positionSubscription;
  late final StreamSubscription<bool> _playingSubscription;

  ScratchConfig _config;
  PlaybackPlan? _plan;
  PlaybackTimeline? _timeline;
  String? _sessionId;
  String? _segmentId;
  PlaybackPhase _phase = PlaybackPhase.idle;
  int _positionMs = 0;
  int _durationMs = 0;
  double _speed = 1;
  List<AmplitudePoint> _amplitudes = const <AmplitudePoint>[];
  bool _waveformLoading = false;
  String? _waveformMessage;
  AppFailure? _failure;
  int _generation = 0;
  bool _disposed = false;

  final Stopwatch _scratchClock = Stopwatch();
  int _lastScratchTickMs = 0;
  Timer? _scratchPoll;
  bool _scratchFallback = false;
  bool _scratchAvailable = true;
  int _scratchWindowStartMs = 0;
  int _scratchWindowEndMs = 0;

  static const int _scratchBackMs = 6000;
  static const int _scratchAheadMs = 15000;

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _scratchPoll?.cancel();
    _scratchEnabledSource?.removeListener(_onScratchEnabledChanged);
    _positionSubscription.cancel();
    _playingSubscription.cancel();
    _scratch.dispose();
    _engine.dispose();
    super.dispose();
  }

  // ---- 打开/退出 ----

  /// 打开全会话（默认从 [startMs] 开始，不自动播放）。
  ///
  /// [startMs] 只是初始定位，不裁剪播放范围；历史波形与块映射仍从会话起点开始。
  Future<void> startSession(
    String sessionId, {
    int? startMs,
    int? endMs,
    bool autoPlay = false,
  }) => _activate(
    sessionId: sessionId,
    segmentId: null,
    planStartMs: null,
    endMs: endMs,
    initialMs: startMs,
    chunkIds: null,
    autoPlay: autoPlay,
  );

  /// 播放一个转写段；调用方提供段范围（来自 SegmentView.segment）。
  Future<void> startSegment(
    String sessionId,
    String segmentId, {
    required int startMs,
    required int endMs,
    List<String>? chunkIds,
    bool autoPlay = true,
  }) => _activate(
    sessionId: sessionId,
    segmentId: segmentId,
    planStartMs: startMs,
    endMs: endMs,
    initialMs: startMs,
    chunkIds: chunkIds,
    autoPlay: autoPlay,
  );

  /// 从会话内某点开始（全会话范围，不自动播放）。
  Future<void> startAt(String sessionId, int startMs) =>
      startSession(sessionId, startMs: startMs);

  Future<void> exit() async {
    _generation++;
    _scratchPoll?.cancel();
    _scratchFallback = false;
    try {
      await _scratch.stop();
    } catch (_) {
      // 无活动搓碟或通道不可用。
    }
    try {
      await _engine.unload();
    } catch (_) {
      // 未加载时忽略。
    }
    _plan = null;
    _timeline = null;
    _sessionId = null;
    _segmentId = null;
    _phase = PlaybackPhase.idle;
    _positionMs = 0;
    _durationMs = 0;
    _amplitudes = const <AmplitudePoint>[];
    _waveformLoading = false;
    _waveformMessage = null;
    _failure = null;
    _emit();
  }

  Future<void> _activate({
    required String sessionId,
    required String? segmentId,
    required int? planStartMs,
    required int? endMs,
    required int? initialMs,
    required List<String>? chunkIds,
    required bool autoPlay,
  }) async {
    final int generation = ++_generation;
    await _teardownMedia();
    if (_disposed || generation != _generation) return;
    _sessionId = sessionId;
    _segmentId = segmentId;
    _plan = null;
    _timeline = null;
    _phase = PlaybackPhase.loading;
    _positionMs = initialMs ?? planStartMs ?? 0;
    _durationMs = 0;
    _amplitudes = const <AmplitudePoint>[];
    _waveformLoading = false;
    _waveformMessage = null;
    _failure = null;
    _emit();
    try {
      final PlaybackPlan plan = await _source.loadPlan(
        sessionId,
        startMs: planStartMs,
        endMs: endMs,
        chunkIds: chunkIds,
      );
      if (_disposed || generation != _generation) return;
      final int initial = (initialMs ?? plan.startMs).clamp(
        plan.startMs,
        plan.endMs,
      );
      final LoadedPlayback loaded = await _engine.load(
        plan,
        initialSessionMs: initial,
      );
      if (_disposed || generation != _generation) return;
      _plan = plan;
      _timeline = loaded.timeline;
      _durationMs = plan.endMs > plan.startMs
          ? plan.endMs
          : loaded.timeline.endMs;
      _positionMs = loaded.timeline.locate(initial).sessionMs;
      _phase = PlaybackPhase.ready;
      _emit();
      unawaited(ensureWaveform());
      if (autoPlay) await play();
    } on PlaybackSourceException catch (error) {
      _fail(error.code, error.message);
    } on PlaybackEngineException catch (error) {
      _fail(error.code, error.message);
    } catch (error) {
      _fail('PLAYBACK_FAILED', '回放启动失败：$error');
    }
  }

  Future<void> _teardownMedia() async {
    _scratchPoll?.cancel();
    _scratchFallback = false;
    try {
      await _scratch.stop();
    } catch (_) {
      // 旧搓碟已停止或不支持；不阻塞切换。
    }
    try {
      await _engine.unload();
    } catch (_) {
      // 未加载时 unload 不是错误。
    }
  }

  // ---- 普通播放 ----

  Future<void> play() async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null ||
        timeline.isEmpty ||
        _phase == PlaybackPhase.failed) {
      return;
    }
    if (_phase == PlaybackPhase.scratching) return;
    if (_phase == PlaybackPhase.ended) {
      await _engine.seekToSessionMs(timeline.firstPlayableMs);
      _positionMs = timeline.firstPlayableMs;
    }
    _phase = PlaybackPhase.playing;
    _emit();
    try {
      await _engine.play();
    } on PlaybackEngineException catch (error) {
      _fail(error.code, error.message);
    }
  }

  Future<void> pause() async {
    if (_phase == PlaybackPhase.scratching ||
        _phase == PlaybackPhase.scrubbing) {
      return;
    }
    await _engine.pause();
    if (_phase == PlaybackPhase.playing) {
      _phase = PlaybackPhase.paused;
      _emit();
    }
  }

  Future<void> togglePlayPause() async {
    if (value.playing) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seek(int positionMs) async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    if (_phase == PlaybackPhase.scratching) return;
    final int target = timeline.clampSeekMs(positionMs);
    _positionMs = target;
    if (_phase == PlaybackPhase.ended) _phase = PlaybackPhase.paused;
    _emit();
    await _engine.seekToSessionMs(target);
  }

  Future<void> setSpeed(double speed) async {
    if (!speed.isFinite) return;
    final double clamped = speed.clamp(0.5, 3.0);
    _speed = clamped;
    _emit();
    await _engine.setSpeed(clamped);
  }

  // ---- 波形拖动（暂停 + 松手只 seek 一次） ----

  Future<void> beginScrub() async {
    if (_timeline == null ||
        _phase == PlaybackPhase.loading ||
        _phase == PlaybackPhase.failed) {
      return;
    }
    if (_phase == PlaybackPhase.scratching) return;
    await _engine.pause();
    _phase = PlaybackPhase.scrubbing;
    _emit();
  }

  void previewSeek(int positionMs) {
    if (_phase != PlaybackPhase.scrubbing) return;
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null) return;
    _positionMs = timeline.clampSeekMs(positionMs);
    _emit();
  }

  Future<void> endScrub({bool resume = false}) async {
    if (_phase != PlaybackPhase.scrubbing) return;
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null) {
      _phase = PlaybackPhase.idle;
      _emit();
      return;
    }
    final int target = timeline.clampSeekMs(_positionMs);
    _positionMs = target;
    _phase = PlaybackPhase.paused;
    _emit();
    await _engine.seekToSessionMs(target);
    if (resume) await play();
  }

  // ---- DJ 搓碟 ----

  Future<void> beginScratch() async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    if (!_scratchAvailable) return;
    if (_phase == PlaybackPhase.scratching || _phase == PlaybackPhase.loading) {
      return;
    }
    final PlaybackLocation location = timeline.locate(
      timeline.clampSeekMs(_positionMs),
    );
    final List<ScratchSegment> segments = _scratchSegmentsFor(location);
    if (segments.isEmpty) return;
    await _engine.pause();
    _scratchPoll?.cancel();
    _scratchFallback = false;
    _lastScratchTickMs = 0;
    _scratchWindowStartMs = location.sessionMs;
    _scratchWindowEndMs = location.sessionMs;
    _scratchClock
      ..reset()
      ..start();
    _phase = PlaybackPhase.scratching;
    _positionMs = location.sessionMs;
    _emit();
    final int generation = _generation;
    try {
      final ScratchSession session = await _scratch.start(
        sessionId: _sessionId ?? '',
        segments: segments,
        positionMs: location.sessionMs,
        rate: 0,
        smoothing: _config.enabled,
      );
      // 退出/换会话后旧 start 迟到：忽略结果，绝不再写入新会话位置。
      if (_disposed ||
          generation != _generation ||
          _phase != PlaybackPhase.scratching) {
        return;
      }
      _scratchWindowStartMs = session.windowStartMs;
      _scratchWindowEndMs = session.windowEndMs;
      _positionMs = session.positionMs.clamp(
        session.windowStartMs,
        session.windowEndMs,
      );
      _startScratchPoll(generation);
      _emit();
    } on ScratchException catch (error) {
      if (_disposed || generation != _generation) return;
      // 平台不可用/解码异常：保留手势为静默拖动，松手 seek 到拖动目标。
      if (error.unavailable) _scratchAvailable = false;
      _scratchFallback = true;
      _emit();
    } catch (_) {
      if (_disposed || generation != _generation) return;
      _scratchFallback = true;
      _emit();
    }
  }

  /// 当前窗口内首尾相接的真实相邻块；真实缺口处停止，不把分块当逻辑终点。
  List<ScratchSegment> _scratchSegmentsFor(PlaybackLocation location) {
    final PlaybackPlan? plan = _plan;
    if (plan == null || plan.clips.isEmpty) return const <ScratchSegment>[];
    final List<PlaybackClip> clips = plan.clips;
    final int anchor = location.clipIndex.clamp(0, clips.length - 1);
    final int windowStart = (location.sessionMs - _scratchBackMs).clamp(
      clips[anchor].sessionStartMs,
      location.sessionMs,
    );
    final int windowEnd = location.sessionMs + _scratchAheadMs;
    int left = anchor;
    while (left > 0 &&
        clips[left - 1].sessionEndMs == clips[left].sessionStartMs &&
        clips[left - 1].sessionEndMs > windowStart) {
      left--;
    }
    int right = anchor;
    while (right + 1 < clips.length &&
        clips[right + 1].sessionStartMs == clips[right].sessionEndMs &&
        clips[right + 1].sessionStartMs < windowEnd) {
      right++;
    }
    return <ScratchSegment>[
      for (int index = left; index <= right; index++)
        ScratchSegment(
          path: clips[index].path,
          sessionStartMs: clips[index].sessionStartMs,
          sessionEndMs: clips[index].sessionEndMs,
        ),
    ];
  }

  void _startScratchPoll(int generation) {
    _scratchPoll?.cancel();
    _scratchPoll = Timer.periodic(const Duration(milliseconds: 60), (
      Timer _,
    ) async {
      if (_disposed ||
          generation != _generation ||
          _phase != PlaybackPhase.scratching ||
          _scratchFallback) {
        return;
      }
      try {
        final int actual = await _scratch.positionMs();
        if (_disposed ||
            generation != _generation ||
            _phase != PlaybackPhase.scratching ||
            _scratchFallback) {
          return;
        }
        _positionMs = actual.clamp(_scratchWindowStartMs, _scratchWindowEndMs);
        _emit();
      } catch (_) {
        // 单次轮询失败保留目标映射；下一次继续校正。
      }
    });
  }

  void updateScratchRate(double rate) {
    if (_phase != PlaybackPhase.scratching) return;
    final double clamped = rate.isFinite ? rate.clamp(-4.0, 4.0) : 0;
    final int now = _scratchClock.elapsedMilliseconds;
    final int delta = _lastScratchTickMs == 0 ? 0 : now - _lastScratchTickMs;
    _lastScratchTickMs = now;
    if (delta > 0 && delta < 200) {
      final PlaybackTimeline? timeline = _timeline;
      final int lower = _scratchFallback
          ? (timeline?.startMs ?? _positionMs)
          : _scratchWindowStartMs;
      final int upper = _scratchFallback
          ? (timeline?.endMs ?? _positionMs)
          : _scratchWindowEndMs;
      _positionMs = (_positionMs + (clamped * delta).round()).clamp(
        lower,
        upper,
      );
    }
    _emit();
    if (!_scratchFallback) unawaited(_setScratchRate(clamped));
  }

  Future<void> _setScratchRate(double rate) async {
    try {
      await _scratch.setRate(rate, smoothing: _config.enabled);
    } catch (_) {
      // 单次速率更新失败不改变 UI；下一次拖动事件会重试。
    }
  }

  Future<void> endScratch() async {
    if (_phase != PlaybackPhase.scratching) return;
    final int generation = _generation;
    _scratchPoll?.cancel();
    _scratchClock.stop();
    final bool fallback = _scratchFallback;
    _scratchFallback = false;
    int finalPosition = _positionMs;
    if (!fallback) {
      try {
        finalPosition = await _scratch.release(
          tapeStopMs: _config.enabled ? _config.tapeStopMs : 0,
          easing: _config.easing,
        );
      } catch (_) {
        // 原生停止失败时保留拖动估算位置，不静默跳到别处。
      }
      if (_disposed || generation != _generation) return;
    }
    final PlaybackTimeline? timeline = _timeline;
    final int lower = fallback
        ? (timeline?.startMs ?? finalPosition)
        : _scratchWindowStartMs;
    final int upper = fallback
        ? (timeline?.endMs ?? finalPosition)
        : _scratchWindowEndMs;
    finalPosition = finalPosition.clamp(lower, upper);
    if (fallback && timeline != null) {
      finalPosition = timeline.clampSeekMs(finalPosition);
    }
    _positionMs = finalPosition;
    _phase = PlaybackPhase.paused;
    _emit();
    if (_disposed || generation != _generation) return;
    // TapeStop/静默回退结束后只同步普通播放器的暂停位置，绝不自动恢复播放。
    await _engine.seekToSessionMs(_positionMs);
  }

  Future<void> cancelScratch() async {
    if (_phase != PlaybackPhase.scratching) return;
    _scratchPoll?.cancel();
    _scratchClock.stop();
    final bool fallback = _scratchFallback;
    _scratchFallback = false;
    if (!fallback) {
      try {
        final int actual = await _scratch.stop();
        _positionMs = actual.clamp(_scratchWindowStartMs, _scratchWindowEndMs);
      } catch (_) {
        // 忽略停止错误；位置保持最后估算。
      }
    }
    _phase = PlaybackPhase.paused;
    _emit();
  }

  // ---- 配置与波形 ----

  void applyScratchConfig(ScratchConfig config) {
    _config = config;
    _emit();
  }

  void applyScratchEnabled(bool enabled) =>
      applyScratchConfig(_config.copyWith(enabled: enabled));

  void _onScratchEnabledChanged() {
    final ValueListenable<bool>? source = _scratchEnabledSource;
    if (source != null) applyScratchEnabled(source.value);
  }

  /// 懒加载真实波形；失败不阻塞播放，仅暴露可见消息。
  Future<void> ensureWaveform() async {
    if (_waveformLoading || _amplitudes.isNotEmpty) return;
    final PlaybackPlan? plan = _plan;
    if (plan == null) return;
    final int generation = _generation;
    _waveformLoading = true;
    _waveformMessage = null;
    _emit();
    try {
      final List<AmplitudePoint> points = await _waveformSource.load(
        plan,
        sessionId: _sessionId,
        priorityMs: _positionMs,
        onProgress: (List<AmplitudePoint> partial) {
          if (_disposed || generation != _generation) return;
          _amplitudes = partial;
          _emit();
        },
        shouldCancel: () => _disposed || generation != _generation,
      );
      if (_disposed || generation != _generation) return;
      _amplitudes = points;
      _waveformLoading = false;
      _emit();
    } catch (error) {
      if (_disposed || generation != _generation) return;
      _waveformLoading = false;
      _waveformMessage = error is PlaybackWaveformException
          ? error.message
          : '波形加载失败：$error';
      _emit();
    }
  }

  // ---- 内部 ----

  void _onEnginePosition(int positionMs) {
    if (_phase == PlaybackPhase.loading ||
        _phase == PlaybackPhase.idle ||
        _phase == PlaybackPhase.scrubbing ||
        _phase == PlaybackPhase.scratching) {
      return;
    }
    if (positionMs == _positionMs) return;
    // 播放中大幅回退只可能来自跨块瞬间的本地游标（position=0）；忽略并等索引追上。
    if (_phase == PlaybackPhase.playing && positionMs < _positionMs - 400) {
      return;
    }
    _positionMs = positionMs;
    _emit();
  }

  void _onEnginePlaying(bool playing) {
    if (_phase == PlaybackPhase.loading ||
        _phase == PlaybackPhase.scrubbing ||
        _phase == PlaybackPhase.scratching ||
        _phase == PlaybackPhase.failed) {
      return;
    }
    final PlaybackPhase next = playing
        ? PlaybackPhase.playing
        : (_phase == PlaybackPhase.ended
              ? PlaybackPhase.ended
              : PlaybackPhase.paused);
    if (next == _phase) return;
    _phase = next;
    _emit();
  }

  void _fail(String code, String message) {
    _phase = PlaybackPhase.failed;
    _failure = AppFailure(code: code, message: message);
    _emit();
  }

  void _emit() {
    if (_disposed) return;
    value = PlaybackUi(
      sessionId: _sessionId,
      segmentId: _segmentId,
      phase: _phase,
      playing: _phase == PlaybackPhase.playing,
      positionMs: _positionMs,
      durationMs: _durationMs,
      speed: _speed,
      amplitudes: _amplitudes,
      waveformLoading: _waveformLoading,
      scratch: _config,
      scratchAvailable: _scratchAvailable,
      failure: _failure,
      waveformMessage: _waveformMessage,
    );
  }
}
