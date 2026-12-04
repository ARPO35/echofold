/// 回听会话控制器：真实媒体、居中波形、拖动定位与 DJ 搓碟。
///
/// 位置与时长统一使用原录音绝对采音毫秒；切块由播放计划与时间轴映射隐藏。
/// 录音/播放互斥由页面保证：本控制器绝不发送录音命令，也不会自动暂停采集。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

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

  /// 当前视口半径内是否有真实包络点。
  ///
  /// 缓存窗口可能因相邻块成功而留有远处旧点；页面据此判断“空白”并及时提示，
  /// 而不是只看整份 [amplitudes] 是否为空。
  bool hasWaveformNear(int positionMs, int radiusMs) {
    if (amplitudes.isEmpty) return false;
    final int from = positionMs - radiusMs;
    int low = 0;
    int high = amplitudes.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (amplitudes[mid].capturedEndMs < from) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low >= amplitudes.length) return false;
    return amplitudes[low].capturedEndMs <= positionMs + radiusMs;
  }
}

/// 回放读头交接状态：集中原生 token/epoch、读头所有权、普通引擎事件资格与交接
/// 落点。各异步路径只与这一处交互，避免重复读取/更新分散的状态。
///
/// 所有权只有两种：原生采样读头持有游标（[token] 有效）时，普通引擎的位置与
/// 播放态事件都不得推进画面；原生让位后普通引擎接管。每次让位/接管递增 [epoch]，
/// 异步续段据此判断自己是否已被新手势/命令取代。
final class _Handoff {
  /// 进程内单调递增的会话身份来源；0 保留为“无读头”。
  static int _seq = 0;

  /// 当前原生会话/过渡身份；0 表示无。所有异步结果只在 token 仍有效时生效。
  int token = 0;

  /// 每次让位/接管都递增；异步续段据此判断自己是否已被取代。
  int epoch = 0;

  bool ready = false;
  bool fallback = false;
  bool dragging = false;

  /// 1× 稳态：沿用同一原生音轨推进，不交接普通引擎，避免断点回跳。
  bool steady = false;

  int windowStartMs = 0;
  int windowEndMs = 0;

  /// 用户意图：true 为播放，false 为暂停。手势与过渡期间与阶段同步，但异步命令
  /// 迟到时只按意图交接，绝不让旧命令改写新意图。
  bool intentPlaying = false;

  /// 已发出普通引擎播放命令但尚未收到 playing=true；期间迟到的旧暂停事件
  /// （例如 fallback 手势开始时停播放器）不得清除本次恢复意图。
  bool awaitingEngineStart = false;

  /// 原生读头是否持有游标（token 有效）。
  bool get nativeOwnsCursor => token != 0;

  /// 为一次新的原生会话分配身份；[dragging] 表示由拖动而非点击开启。
  int claim({required bool dragging}) {
    token = ++_seq;
    ready = false;
    fallback = false;
    steady = false;
    this.dragging = dragging;
    return token;
  }

  /// 放弃当前原生读头并递增 epoch；返回被放弃的 token（0 表示原本无）。
  int surrender() {
    final int previous = token;
    token = 0;
    epoch++;
    ready = false;
    fallback = false;
    dragging = false;
    steady = false;
    windowStartMs = 0;
    windowEndMs = 0;
    return previous;
  }

  /// 一次交接完成：清空身份但不递增 epoch（旧异步已被 token=0 挡下）。
  void release() {
    token = 0;
    ready = false;
    fallback = false;
    steady = false;
  }

  bool isValid(int candidate) => candidate != 0 && candidate == token;

  /// 一次异步回执（settle/seek/暂停收尾）是否仍对应当前操作：epoch 未被新的
  /// 让位/接管取代、手指未开始新拖动、且过渡身份仍是发起时的 [releaseToken]。
  /// 旧回执据此放弃收尾，绝不清理随后开始的新操作。
  bool receiptIsCurrent({required int epoch, int releaseToken = 0}) =>
      !dragging &&
      this.epoch == epoch &&
      (releaseToken == 0 || token == releaseToken);

  /// 普通引擎的位置流是否可推进游标：原生读头持有游标时让位。
  bool engineMayDriveCursor(PlaybackPhase phase) =>
      !nativeOwnsCursor &&
      phase != PlaybackPhase.loading &&
      phase != PlaybackPhase.idle &&
      phase != PlaybackPhase.scratching;

  /// 普通引擎的播放态事件是否可改写阶段。
  bool engineMayDrivePlayback(PlaybackPhase phase) =>
      !nativeOwnsCursor &&
      phase != PlaybackPhase.loading &&
      phase != PlaybackPhase.scratching &&
      phase != PlaybackPhase.failed;

  /// 交接落点：stop 返回的最终已播位置优先，缺失时退回最近已知位置。
  int resolveHandoffPosition(int stopped, int lastKnown) =>
      stopped >= 0 ? stopped : lastKnown;

  /// 过渡结束后是否保留 1× 原生稳态，而不是交接普通引擎。
  bool shouldStayNativeSteady({
    required bool resumePlay,
    required double targetRate,
  }) => resumePlay && targetRate == 1.0 && !fallback;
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

  /// 有限窗口内的真实包络点，按 `capturedEndMs` 排序去重；长会话不整场累积。
  final SplayTreeMap<int, AmplitudePoint> _waveformPoints =
      SplayTreeMap<int, AmplitudePoint>();
  /// 每次窗口请求的令牌；新请求让旧循环在下一块前退出，最多多等正在解码的一块。
  int _waveformRequest = 0;
  int? _waveformLoadedFromMs;
  int? _waveformLoadedToMs;
  int? _waveformInFlightTargetMs;

  bool _scratchFallback = false;
  bool _scratchAvailable = true;
  Timer? _scratchPoll;
  int _scratchWindowStartMs = 0;
  int _scratchWindowEndMs = 0;

  /// 当前手势身份；0 表示无手势。迟到回调只能作用于相同 token。
  static int _scratchTokenSeq = 0;
  int _scratchToken = 0;

  /// 本控制器最近一次 begin 的 token；用于判断迟到的 end/release 是否已被更新手势覆盖。
  int _scratchLatestToken = 0;
  bool _scratchReady = false;
  double _scratchLastRate = 0;

  static const int _scratchBackMs = 3000;
  static const int _scratchAheadMs = 6000;

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _waveformRequest++;
    _scratchToken = 0;
    _scratchReady = false;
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
    _scratchToken = 0;
    _scratchReady = false;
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
    _resetWaveform();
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
    _resetWaveform();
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
    _scratchToken = 0;
    _scratchReady = false;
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
    if (_phase == PlaybackPhase.scratching) return;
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
    final int epoch = _handoff.epoch;
    _positionMs = target;
    if (_phase == PlaybackPhase.ended) _phase = PlaybackPhase.paused;
    _phase = _handoff.intentPlaying
        ? PlaybackPhase.playing
        : PlaybackPhase.paused;
    _emit();
    unawaited(ensureWaveform());
    await _engine.seekToSessionMs(target);
  }

  Future<void> setSpeed(double speed) async {
    if (!speed.isFinite) return;
    final double clamped = speed.clamp(0.5, 3.0);
    _speed = clamped;
    _emit();
    await _engine.setSpeed(clamped);
  }

  // ---- DJ 搓碟 ----

  Future<void> beginScratch() async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || timeline.isEmpty) return;
    // 上一次手势的 TapeStop 仍在原生等待时 token 已为 0，应允许新的拖动立即接管；
    // 只有仍被某个手势占据时才拒绝。
    if (_scratchToken != 0 || _phase == PlaybackPhase.loading) return;
    final PlaybackLocation location = timeline.locate(
      timeline.clampSeekMs(_positionMs),
    );
    final List<ScratchSegment> segments = _scratchSegmentsFor(location);
    if (segments.isEmpty) return;
    final int generation = _generation;

    // 手势开始时同步认领身份：即使 pause/start 尚未返回，松手也能立即失效本次手势。
    final int token = ++_scratchTokenSeq;
    _scratchLatestToken = token;
    _scratchToken = token;
    _scratchReady = false;
    // 设备无有声搓碟能力时直接进入同一手势的静默定位，方向和落点与有声路径一致。
    _scratchFallback = !_scratchAvailable;
    _scratchLastRate = 0;
    _scratchWindowStartMs = location.sessionMs;
    _scratchWindowEndMs = location.sessionMs;
    _phase = PlaybackPhase.scratching;
    _positionMs = location.sessionMs;
    _emit();

    await _engine.pause();
    if (_disposed ||
        generation != _generation ||
        token != _scratchToken ||
        _phase != PlaybackPhase.scratching) {
      return;
    }
    if (_scratchFallback) return;

    try {
      final ScratchSession session = await _scratch.start(
        gestureId: token,
        sessionId: _sessionId ?? '',
        segments: segments,
        positionMs: location.sessionMs,
        rate: 0,
        smoothing: _config.enabled,
      );
      // 迟到的 start 只允许服务仍在进行且仍是当前手势的手势；否则立即停掉静音音轨。
      if (_disposed ||
          token != _scratchToken ||
          _phase != PlaybackPhase.scratching) {
        if (!_disposed && _scratchToken == 0) {
          unawaited(_stopScratchToken(token));
        }
        return;
      }
      _scratchReady = true;
      _scratchWindowStartMs = session.windowStartMs;
      _scratchWindowEndMs = session.windowEndMs;
      _positionMs = _positionMs.clamp(
        session.windowStartMs,
        session.windowEndMs,
      );
      _emit();
      // 原生 start 以 0 速率打开（避免短拖延迟出声）；就绪后先把挂起阶段累计的
      // 绝对位置交接给采样游标，再只补发本手势最新速率，避免首个 poll 回跳。
      if (_positionMs != session.positionMs) {
        await _scratch.seek(gestureId: token, positionMs: _positionMs);
        if (_disposed || token != _scratchToken) return;
      }
      if (_scratchLastRate != 0) {
        await _setScratchRate(token, _scratchLastRate);
        if (_disposed || token != _scratchToken) return;
      }
      _startScratchPoll(token);
    } on ScratchException catch (error) {
      if (_disposed || token != _scratchToken) return;
      // 平台不可用/解码异常：保留手势为静默拖动，松手 seek 到拖动目标。
      if (error.unavailable) _scratchAvailable = false;
      _scratchReady = false;
      _scratchFallback = true;
      _emit();
    } catch (_) {
      if (_disposed || token != _scratchToken) return;
      _scratchReady = false;
      _scratchFallback = true;
      _emit();
    }
  }

  /// 当前窗口内首尾相接的真实相邻块；真实缺口处停止，不把分块当逻辑终点。
  ///
  /// 向左跨块用绝对下界而不是锚点块起点判断，否则从块头附近向左拖会因等于边界
  /// 而永远进不了上一块。
  List<ScratchSegment> _scratchSegmentsFor(PlaybackLocation location) {
    final PlaybackPlan? plan = _plan;
    if (plan == null || plan.clips.isEmpty) return const <ScratchSegment>[];
    final List<PlaybackClip> clips = plan.clips;
    final int anchor = location.clipIndex.clamp(0, clips.length - 1);
    final int lowerBound = location.sessionMs - _scratchBackMs;
    final int windowEnd = location.sessionMs + _scratchAheadMs;
    int left = anchor;
    while (left > 0 &&
        clips[left - 1].sessionEndMs == clips[left].sessionStartMs &&
        clips[left - 1].sessionEndMs > lowerBound) {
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
          startMs: clips[index].startMs,
        ),
    ];
  }

  void _startScratchPoll(int token) {
    _scratchPoll?.cancel();
    _scratchPoll = Timer.periodic(const Duration(milliseconds: 60), (
      Timer _,
    ) async {
      if (_disposed ||
          token != _scratchToken ||
          _phase != PlaybackPhase.scratching ||
          !_scratchReady ||
          _scratchFallback) {
        return;
      }
      try {
        final int actual = await _scratch.positionMs(gestureId: token);
        if (_disposed ||
            token != _scratchToken ||
            _phase != PlaybackPhase.scratching ||
            !_scratchReady ||
            _scratchFallback) {
          return;
        }
        if (actual < 0) {
          // 音轨已失效：立即降级静默定位，避免游标被坏音轨锁在最后位置。
          _scratchFallback = true;
          _scratchReady = false;
          _scratchAvailable = false;
          _scratchPoll?.cancel();
          _emit();
          return;
        }
        // 手势进行中，画面位置只来自手指累计位移；原生读头仅用于探测音轨健康，
        // 绝不回写 _positionMs，避免后台读头与手势争夺位置造成逐帧抖动。

      } catch (_) {
        // 单次轮询失败保留目标映射；下一次继续校正。
      }
    });
  }

  /// 手势位移（时间轴毫秒，正向推进为正值）；一次事件只推进一次绝对位置。
  ///
  /// 画面采用“内容跟随手指”的直接操作：指尖右移会让包络右移，对应位置后退，
  /// 因此波形会在右移时传入负值。速率只驱动原生音高，位置不再按速率二次积分，
  /// 所以单事件短拖也能立即落到真实拖动目标，而不是因首个时间差为 0 留在起手处。
  void updateScratchDisplacement(int deltaMs) {
    if (_phase != PlaybackPhase.scratching) return;
    if (_scratchToken == 0 || deltaMs == 0) return;
    final PlaybackTimeline? timeline = _timeline;
    final bool nativeWindow = _scratchReady && !_scratchFallback;
    final int lower = nativeWindow
        ? _scratchWindowStartMs
        : (timeline?.startMs ?? _positionMs);
    final int upper = nativeWindow
        ? _scratchWindowEndMs
        : (timeline?.endMs ?? _positionMs);
    final int next = (_positionMs + deltaMs).clamp(lower, upper);
    if (next == _positionMs) return;
    _positionMs = next;
    _emit();
    unawaited(ensureWaveform());
  }

  void updateScratchRate(double rate) {
    if (_phase != PlaybackPhase.scratching) return;
    final int token = _scratchToken;
    if (token == 0) return;
    final double clamped = rate.isFinite ? rate.clamp(-4.0, 4.0) : 0;
    _scratchLastRate = clamped;
    // 速率只驱动原生音高与采样游标；PlaybackUi 不暴露实时速率，无需重建界面。
    // 启动未就绪前只记录最新速率，绝不提前出声；就绪后由 beginScratch 交接。
    if (_scratchReady && !_scratchFallback) {
      unawaited(_setScratchRate(token, clamped));
    }
  }

  Future<void> _setScratchRate(int token, double rate) async {
    try {
      await _scratch.setRate(
        rate,
        gestureId: token,
        smoothing: _config.enabled,
      );
    } catch (_) {
      // 单次速率更新失败不改变 UI；下一次拖动事件会重试。
    }
  }

  Future<void> endScratch() async {
    if (_phase != PlaybackPhase.scratching) return;
    final int token = _scratchToken;
    // 松手已在进行时 token 已被清零，但 phase 仍是 scratching；重复松手必须幂等，
    // 否则会再发一次 release，或多个 TapeStop 争用同一条音轨。
    if (token == 0) return;
    final int generation = _generation;
    final bool ready = _scratchReady;
    final bool fallback = _scratchFallback;
    // 立即失效当前手势，任何迟到的 start/release 都不得写入之后的手势。
    _scratchToken = 0;
    _scratchReady = false;
    _scratchFallback = false;
    _scratchPoll?.cancel();
    // 落点固定为手指最后累计的位置。TapeStop 仍可有声收尾，但原生读头会滞后于
    // 手势目标，其 release 返回值绝不回写波形，避免松手瞬间回跳。
    int finalPosition = _positionMs;
    if (ready && !fallback) {
      try {
        await _scratch.release(
          gestureId: token,
          tapeStopMs: _config.enabled ? _config.tapeStopMs : 0,
          easing: _config.easing,
        );
      } catch (_) {
        // 原生停止失败也不影响已确定的手指落点。
      }
      if (_disposed || generation != _generation) return;
      if (token != _scratchLatestToken) return; // 已有更新手势，旧结果不得污染。
    } else {
      // 短拖未就绪或后端不可用：静默落到手势目标，不等待、不出声。
      final PlaybackTimeline? timeline = _timeline;
      if (timeline != null) {
        finalPosition = timeline.clampSeekMs(finalPosition);
      }
      unawaited(_stopScratchToken(token));
    final int previous = _handoff.surrender();
    }
    _positionMs = finalPosition;
    _phase = PlaybackPhase.paused;
    _emit();
    unawaited(ensureWaveform());
    if (_disposed || generation != _generation) return;
    if (token != _scratchLatestToken) return;
    // TapeStop/静默回退结束后只同步普通播放器的暂停位置，绝不自动恢复播放。
    await _engine.seekToSessionMs(_positionMs);
  }

  /// 只停止指定手势；原生按 token 忽略已被新手势覆盖的迟到停止。
  Future<void> _stopScratchToken(int token) async {
    try {
      await _scratch.stop(gestureId: token);
    } catch (_) {
      // 通道不可用或手势已结束。
    }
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

  /// 懒加载当前位置附近的真实波形窗口。
  ///
  /// 只解码当前位置所在块及其相邻块（合计约 4 分钟），每块解出即增量交付；离开已
  /// 覆盖范围或跳到别处时用新令牌重发，旧请求最多再等正在解码的一块就停止派发。
  /// 失败不阻塞播放；页面只在当前视口没有真实包络时提示原因。
  Future<void> ensureWaveform({bool force = false}) async {
    final PlaybackPlan? plan = _plan;
    if (plan == null || plan.clips.isEmpty) return;
    final int target = _positionMs.clamp(plan.startMs, plan.endMs);
    final int? inFlight = _waveformInFlightTargetMs;
    if (!force &&
        inFlight != null &&
        (target - inFlight).abs() <= PlaybackWaveformSource.loadWindowMs ~/ 3) {
      return;
    }
    if (!force && _waveformCovers(target, plan)) return;
    await _loadWaveformWindow(plan, target);
  }

  Future<void> _loadWaveformWindow(PlaybackPlan plan, int target) async {
    final int request = ++_waveformRequest;
    final int generation = _generation;
    _waveformInFlightTargetMs = target;
    final int from = math.max(
      plan.startMs,
      target - PlaybackWaveformSource.loadWindowMs,
    );
    final int to = math.min(
      plan.endMs,
      target + PlaybackWaveformSource.loadWindowMs,
    );
    bool changed = false;
    if (!_waveformLoading) {
      _waveformLoading = true;
      changed = true;
    }
    if (_waveformMessage != null) {
      _waveformMessage = null;
      changed = true;
    }
    if (changed) _emit();
    try {
      final List<AmplitudePoint> points = await _waveformSource.load(
        plan,
        sessionId: _sessionId,
        priorityMs: target,
        onProgress: (List<AmplitudePoint> partial) {
          if (_disposed ||
              generation != _generation ||
              request != _waveformRequest) {
            return;
          }
          _mergeWaveform(partial, target);
          _emit();
        },
        shouldCancel: () =>
            _disposed ||
            generation != _generation ||
            request != _waveformRequest,
      );
      if (_disposed ||
          generation != _generation ||
          request != _waveformRequest) {
        return;
      }
      _mergeWaveform(points, target);
      _waveformLoadedFromMs = from;
      _waveformLoadedToMs = to;
      _waveformInFlightTargetMs = null;
      _waveformLoading = false;
      _emit();
    } catch (error) {
      if (_disposed ||
          generation != _generation ||
          request != _waveformRequest) {
        return;
      }
      // 失败也记录覆盖范围：避免播放位置每帧重试同一段坏块。
      _waveformLoadedFromMs = from;
      _waveformLoadedToMs = to;
      _waveformInFlightTargetMs = null;
      _waveformLoading = false;
      // 记录失败原因；页面只在当前视口仍无数据时展示，视口外的旧波形不误报。
      _waveformMessage = error is PlaybackWaveformException
          ? error.message
          : '波形加载失败：$error';
      _emit();
    }
  }

  /// 当前位置是否仍在已加载窗口内，且离边缘还有预取距离。
  bool _waveformCovers(int target, PlaybackPlan plan) {
    final int? from = _waveformLoadedFromMs;
    final int? to = _waveformLoadedToMs;
    if (from == null || to == null) return false;
    final int prefetch = math.min(
      PlaybackWaveformSource.loadWindowMs ~/ 2,
      math.max(1, (to - from) ~/ 4),
    );
    final bool needLeft = target - prefetch < from && from > plan.startMs;
    final bool needRight = target + prefetch > to && to < plan.endMs;
    return !needLeft && !needRight;
  }

  /// 合入一块真实包络并丢弃离当前播放点过远的旧点，保持窗口有界。
  void _mergeWaveform(List<AmplitudePoint> points, int target) {
    if (points.isEmpty) return;
    final int retain = PlaybackWaveformSource.loadWindowMs + 30000;
    final int lower = target - retain;
    final int upper = target + retain;
    _waveformPoints.removeWhere(
      (int ms, AmplitudePoint _) => ms < lower || ms > upper,
    );
    for (final AmplitudePoint point in points) {
      _waveformPoints[point.capturedEndMs] = point;
    }
    _amplitudes = _waveformPoints.isEmpty
        ? const <AmplitudePoint>[]
        : List<AmplitudePoint>.unmodifiable(_waveformPoints.values);
  }

  void _resetWaveform() {
    _waveformRequest++;
    _waveformPoints.clear();
    _waveformLoadedFromMs = null;
    _waveformLoadedToMs = null;
    _waveformInFlightTargetMs = null;
    _amplitudes = const <AmplitudePoint>[];
    _waveformLoading = false;
    _waveformMessage = null;
  }

  // ---- 内部 ----

  void _onEnginePosition(int positionMs) {
    if (_phase == PlaybackPhase.loading ||
        _phase == PlaybackPhase.idle ||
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
    unawaited(ensureWaveform());
  }

  void _onEnginePlaying(bool playing) {
    if (_phase == PlaybackPhase.loading ||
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
