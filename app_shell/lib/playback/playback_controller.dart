/// 回听会话控制器：真实媒体、居中波形、拖动定位与 DJ 搓碟。
///
/// 位置与时长统一使用原录音绝对采音毫秒；切块由播放计划与时间轴映射隐藏。
/// 本控制器绝不发送录音命令，也不会自动暂停采集。
/// 拖动只把绝对手指目标交给原生，画面位置只来自实际音频位置（约 16ms 单飞轮询）。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../app/app_contract.dart';
import '../ui/diagnostics/debug_log.dart';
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
  /// 搓碟惯性/过渡时长配置。
  final ScratchConfig scratch;
  /// 平台是否具备有声搓碟能力；false 时波形拖动退化为静默定位。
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

  /// 当前视口半径内是否有真实包络点；远处缓存旧点不算“有波形”。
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
    return low < amplitudes.length &&
        amplitudes[low].capturedEndMs <= positionMs + radiusMs;
  }
}

/// 回放读头交接状态：集中原生 token/epoch、读头所有权、普通引擎事件资格与交接落点。
/// 原生采样读头持有游标（token 有效）时普通引擎不得推进画面；每次让位/接管递增 epoch。
final class _Handoff {
  static int _seq = 0;

  int token = 0;
  int epoch = 0;
  bool ready = false;
  bool fallback = false;
  bool dragging = false;
  /// 1× 稳态：沿用同一原生音轨推进，不交接普通引擎。
  bool steady = false;
  int windowStartMs = 0;
  int windowEndMs = 0;
  /// 用户意图：true 为播放，false 为暂停；旧命令不得改写新意图。
  bool intentPlaying = false;
  /// 已发出普通引擎播放命令但尚未收到 playing=true；迟到的旧暂停事件不得清掉意图。
  bool awaitingEngineStart = false;

  bool get nativeOwnsCursor => token != 0;
  bool get steadyActive => steady && token != 0 && !fallback;

  int claim({required bool dragging}) {
    token = ++_seq;
    ready = false;
    fallback = false;
    steady = false;
    this.dragging = dragging;
    return token;
  }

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

  /// 异步回执仍对应当前操作：epoch 未被取代、手指未开始新拖动、token 匹配。
  bool receiptIsCurrent({required int epoch, int releaseToken = 0}) =>
      !dragging &&
      this.epoch == epoch &&
      (releaseToken == 0 || token == releaseToken);

  bool engineMayDriveCursor(PlaybackPhase phase) =>
      !nativeOwnsCursor &&
      phase != PlaybackPhase.loading &&
      phase != PlaybackPhase.idle &&
      phase != PlaybackPhase.scratching;

  bool engineMayDrivePlayback(PlaybackPhase phase) =>
      !nativeOwnsCursor &&
      phase != PlaybackPhase.loading &&
      phase != PlaybackPhase.scratching &&
      phase != PlaybackPhase.failed;

  /// stop 返回的最终已播位置优先，缺失时退回最近已知位置。
  int resolveHandoffPosition(int stopped, int lastKnown) =>
      stopped >= 0 ? stopped : lastKnown;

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
    ValueListenable<ScratchConfig>? scratchSettings,
  }) : _engine = engine ?? JustAudioPlaybackEngine(),
       _source = source ?? NativePlaybackMediaSource(),
       _waveformSource = waveformSource ?? NativePlaybackWaveformSource(),
       _scratch = scratch ?? MethodChannelScratchAudio(),
       _config = scratchSettings?.value ?? scratchConfig,
       _scratchSettings = scratchSettings,
       super(const PlaybackUi.idle()) {
    _positionSubscription = _engine.positionSessionMs.listen(_onEnginePosition);
    _playingSubscription = _engine.playing.listen(_onEnginePlaying);
    scratchSettings?.addListener(_onScratchSettingsChanged);
  }

  final PlaybackAudioEngine _engine;
  final PlaybackMediaSource _source;
  final PlaybackWaveformSource _waveformSource;
  final ScratchAudioPort _scratch;
  final ValueListenable<ScratchConfig>? _scratchSettings;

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

  /// 有限窗口内的真实包络点，按 `capturedEndMs` 排序去重。
  final SplayTreeMap<int, AmplitudePoint> _waveformPoints =
      SplayTreeMap<int, AmplitudePoint>();
  int _waveformRequest = 0;
  int? _waveformLoadedFromMs;
  int? _waveformLoadedToMs;
  int? _waveformInFlightTargetMs;

  // ---- 原生采样读头 ----
  bool _scratchAvailable = true;
  Timer? _nativePoll;
  bool _pollInFlight = false;
  final _Handoff _handoff = _Handoff();

  /// 手指累计的绝对目标位置；触摸只上报位移，由这里换算成绝对目标。
  int _scratchTargetMs = 0;
  /// 起手前的播放/暂停意图，松手后据此恢复。
  bool _scratchResumePlay = false;
  /// 松手时原生 start 尚未就绪，等 start 返回后静默落到该目标。
  int? _scratchPendingEndTargetMs;

  static const int _pollIntervalMs = 16;
  static const int kSteadyEndMarginMs = 40;

  bool _isStale(int generation) => _disposed || generation != _generation;

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _waveformRequest++;
    _handoff.token = 0;
    _handoff.ready = false;
    _handoff.dragging = false;
    _nativePoll?.cancel();
    _scratchSettings?.removeListener(_onScratchSettingsChanged);
    _positionSubscription.cancel();
    _playingSubscription.cancel();
    _scratch.dispose();
    _engine.dispose();
    super.dispose();
  }

  // ---- 打开/退出 ----

  /// 打开全会话（默认从 [startMs] 开始，不自动播放）；[startMs] 只是初始定位，不裁剪范围。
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
    _handoff.intentPlaying = false;
    await _teardownMedia();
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
    _handoff.intentPlaying = false;
    await _teardownMedia();
    if (_isStale(generation)) return;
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
      if (_isStale(generation)) return;
      final int initial = (initialMs ?? plan.startMs).clamp(
        plan.startMs,
        plan.endMs,
      );
      final LoadedPlayback loaded = await _engine.load(
        plan,
        initialSessionMs: initial,
      );
      if (_isStale(generation)) return;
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
    _invalidateNative(stop: false);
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
        _phase == PlaybackPhase.failed ||
        _phase == PlaybackPhase.loading ||
        _handoff.dragging) {
      return;
    }
    if (_phase == PlaybackPhase.playing && _handoff.intentPlaying) return;
    final int generation = _generation;
    int startAt = timeline.clampSeekMs(_positionMs);
    if (startAt >= timeline.lastPlayableMs) startAt = timeline.firstPlayableMs;
    _handoff.intentPlaying = true;
    _phase = PlaybackPhase.playing;
    _positionMs = startAt;
    _emit();
    unawaited(ensureWaveform());
    _log('play intent positionMs=$startAt');

    if (!_scratchAvailable) {
      _invalidateNative(stop: true);
      final int epoch = _handoff.epoch;
      await _engineSeek(startAt);
      if (_isStale(generation) ||
          !_handoff.receiptIsCurrent(epoch: epoch) ||
          !_handoff.intentPlaying) {
        return;
      }
      _resumeEngine();
      return;
    }
    await _runClickTransition(
      positionMs: startAt,
      startRate: 0,
      resumePlay: true,
    );
  }

  Future<void> pause() async {
    if (_handoff.dragging) return;
    final bool wasPlaying =
        _handoff.intentPlaying ||
        _phase == PlaybackPhase.playing ||
        _engine.isPlaying;
    if (!wasPlaying && _handoff.token == 0) return;
    _handoff.intentPlaying = false;
    _handoff.awaitingEngineStart = false;
    _phase = PlaybackPhase.paused;
    _emit();
    _log('pause intent positionMs=$_positionMs');

    final PlaybackTimeline? timeline = _timeline;
    if (!_scratchAvailable || timeline == null || timeline.isEmpty) {
      _invalidateNative(stop: true);
      await _pauseEngineSafely();
      return;
    }
    if (_handoff.steadyActive) {
      // 1× 稳态：直接让同一原生读头减速，不重启会话、不插断点。
      final int token = _handoff.token;
      _handoff.steady = false;
      await _awaitTransition(
        token: token,
        targetRate: 0,
        durationMs: _config.tapeStopMs,
        resumePlay: false,
      );
      return;
    }
    final int anchor = timeline.clampSeekMs(_positionMs);
    await _runClickTransition(
      positionMs: anchor,
      startRate: _speed,
      resumePlay: false,
    );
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
    if (timeline == null || timeline.isEmpty || _handoff.dragging) return;
    final int target = timeline.clampSeekMs(positionMs);
    _invalidateNative(stop: true);
    final int epoch = _handoff.epoch;
    final int generation = _generation;
    _positionMs = target;
    _phase = _handoff.intentPlaying
        ? PlaybackPhase.playing
        : PlaybackPhase.paused;
    _emit();
    unawaited(ensureWaveform());
    await _engineSeek(target);
    if (_isStale(generation) || !_handoff.receiptIsCurrent(epoch: epoch)) return;
    if (_handoff.intentPlaying) _resumeEngine();
  }

  Future<void> setSpeed(double speed) async {
    if (!speed.isFinite) return;
    final double clamped = speed.clamp(0.5, 3.0);
    _speed = clamped;
    _emit();
    if (_handoff.steady && clamped != 1.0 && _handoff.token != 0) {
      // 非 1× 必须保音高，改用普通引擎；先在当前实际位置无回跳交接。
      final int token = _handoff.token;
      _handoff.steady = false;
      await _engine.setSpeed(clamped);
      if (_disposed || !_nativeValid(token)) return;
      await _handoffToEngine(token, true);
      return;
    }
    await _engine.setSpeed(clamped);
  }

  // ---- DJ 搓碟：手指拖动 ----

  Future<void> beginScratch() async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null ||
        timeline.isEmpty ||
        _phase == PlaybackPhase.loading ||
        _phase == PlaybackPhase.failed ||
        _handoff.dragging) {
      return;
    }
    final int anchor = timeline.clampSeekMs(_positionMs);
    if (_handoff.steadyActive) {
      // 1× 稳态就在同一个原生读头上继续拖动，不重启、不插解码空档。
      _enterScratchGesture(
        anchor: anchor,
        resumePlay: true,
        dragging: true,
        steady: false,
      );
      _log('scratch begin on steady native positionMs=$anchor');
      return;
    }
    final bool resumePlay =
        _handoff.intentPlaying ||
        _phase == PlaybackPhase.playing ||
        _engine.isPlaying;
    _enterScratchGesture(
      anchor: anchor,
      resumePlay: resumePlay,
      dragging: false,
      steady: _handoff.steady,
    );
    _log('scratch begin resumePlay=$resumePlay positionMs=$anchor');

    if (!_scratchAvailable) {
      _invalidateNative(stop: true);
      _fallbackToSilentDrag();
      return;
    }
    final int? token = await _openChecked(
      positionMs: anchor,
      // 先 0 速预热，等原生就绪后再停普通播放器；避免先断音再等解码。
      rate: 0,
      resumePlay: resumePlay,
      dragging: true,
    );
    if (token == null) return;
    if (token == 0) {
      final bool stillDragging = _handoff.dragging;
      _invalidateNative(stop: true);
      if (stillDragging) {
        _fallbackToSilentDrag();
        return;
      }
      await _settleToPosition(_scratchTargetMs, _scratchResumePlay);
      return;
    }
    if (!_handoff.dragging) {
      // 手指在 start 返回前已松开：保证落点，不强行跟指。
      final int? target = _scratchPendingEndTargetMs;
      _scratchPendingEndTargetMs = null;
      if (target != null) await _finishShortGesture(token, target, resumePlay);
      return;
    }
    // 原生已就绪（或已降级），此时才停普通播放器，尽量不留无声等待。
    unawaited(_pauseEngineSafely());
    if (_handoff.fallback) return;
    // start 期间累计的目标在就绪后一次交给读头，避免首个拖动事件丢失。
    if (_scratchTargetMs != anchor) unawaited(_sendDrag(token, _scratchTargetMs));
  }

  void _fallbackToSilentDrag() {
    _handoff
      ..dragging = true
      ..fallback = true
      ..ready = false;
    unawaited(_pauseEngineSafely());
    _emit();
  }

  /// 记录一次搓碟手势的公共起点；调用方负责随后的原生开轨/接管。
  void _enterScratchGesture({
    required int anchor,
    required bool resumePlay,
    required bool dragging,
    required bool steady,
  }) {
    _handoff
      ..steady = steady
      ..dragging = dragging
      ..intentPlaying = resumePlay;
    _scratchResumePlay = resumePlay;
    _scratchTargetMs = anchor;
    _scratchPendingEndTargetMs = null;
    _phase = PlaybackPhase.scratching;
    _positionMs = anchor;
    _emit();
    unawaited(ensureWaveform());
  }

  /// 一次手指事件只推进一次绝对目标；画面位置由原生读头轮询提供。
  void updateScratchDisplacement(int deltaMs) {
    if (!_handoff.dragging || _phase != PlaybackPhase.scratching) return;
    if (deltaMs == 0) return;
    final int next = _clampScratchTarget(_scratchTargetMs + deltaMs);
    if (next == _scratchTargetMs) return;
    _scratchTargetMs = next;
    if (_handoff.fallback || !_scratchAvailable) {
      // 静默定位：没有原生读头，位置只能按手势目标显示，松手再 seek。
      _positionMs = next;
      _emit();
      unawaited(ensureWaveform());
      return;
    }
    final int token = _handoff.token;
    if (_handoff.ready && token != 0) unawaited(_sendDrag(token, next));
    // start 未就绪只记录目标；就绪后由 beginScratch 补发。
  }

  Future<void> endScratch() async {
    if (!_handoff.dragging) return;
    final int target = _scratchTargetMs;
    final bool resumePlay = _scratchResumePlay;
    final int token = _handoff.token;
    final bool fallback = _handoff.fallback || !_scratchAvailable;
    final bool ready = _handoff.ready && !_handoff.fallback;
    _handoff
      ..dragging = false
      ..intentPlaying = resumePlay;
    _phase = resumePlay ? PlaybackPhase.playing : PlaybackPhase.paused;
    _emit();
    _log('scratch end resumePlay=$resumePlay positionMs=$target ready=$ready');

    if (fallback || token == 0) {
      _invalidateNative(stop: true);
      await _settleToPosition(target, resumePlay);
      return;
    }
    if (!ready) {
      // start 仍在路上；beginScratch 的续段会静默落到该目标。
      _scratchPendingEndTargetMs = target;
      return;
    }
    // 松手过渡：原本播放收拢到当前倍速，原本暂停收拢到 0。
    await _awaitTransition(
      token: token,
      targetRate: resumePlay ? _speed : 0,
      durationMs: resumePlay ? _config.tapeStopMs : _config.dragInertiaMs,
      resumePlay: resumePlay,
    );
  }

  /// 手指在 start 返回前松开：停止尚未出声的会话并静默落到手势目标。
  Future<void> _finishShortGesture(
    int token,
    int target,
    bool resumePlay,
  ) async {
    final ({int generation, int epoch})? stop = _prepareNativeStop(token);
    if (stop == null) return;
    // 短拖在 start 返回前从未向原生发送过 drag，读头仍停在开口锚点；stop 返回的
    // 只是起手位置。此时用户真实意图是手指累计的落点，必须静默 seek 到 target。
    await _stopNative(token);
    if (_disposed || _handoff.epoch != stop.epoch || _handoff.token != token) {
      return;
    }
    _log('scratch short gesture settled positionMs=$target');
    await _settleToPosition(
      target,
      resumePlay,
      epoch: stop.epoch,
      releaseToken: token,
    );
  }

  /// 点击启停的过渡；与拖动共用同一个原生变速管线。
  Future<void> _runClickTransition({
    required int positionMs,
    required double startRate,
    required bool resumePlay,
  }) async {
    final int? token = await _openChecked(
      positionMs: positionMs,
      rate: startRate,
      resumePlay: resumePlay,
      dragging: false,
    );
    if (token == null) return;
    if (_handoff.intentPlaying != resumePlay) {
      // 意图在 start 期间已被新手势/相反命令接管；让接管者处理收尾。
      if (_nativeValid(token)) _invalidateNative(stop: true);
      return;
    }
    if (token == 0 || _handoff.fallback) {
      _invalidateNative(stop: true);
      await _settleToPosition(positionMs, resumePlay);
      return;
    }
    if (!resumePlay) {
      // 原生已就绪，此时才停普通播放器，减速收尾期间不留无声等待。
      unawaited(_pauseEngineSafely());
    }
    await _awaitTransition(
      token: token,
      targetRate: resumePlay ? _speed : 0,
      durationMs: _config.tapeStopMs,
      resumePlay: resumePlay,
    );
  }

  Future<void> _awaitTransition({
    required int token,
    required double targetRate,
    required int durationMs,
    required bool resumePlay,
  }) async {
    try {
      await _scratch.transition(
        gestureId: token,
        targetRate: targetRate.isFinite ? targetRate : 0,
        durationMs: durationMs.clamp(0, 6000),
      );
    } catch (error) {
      _log('scratch transition failed ${error.runtimeType}');
    }
    // 过渡进行中轮询持续刷新波形；过期结果不得改写新手势。
    if (!_nativeValid(token)) return;
    if (_handoff.shouldStayNativeSteady(
      resumePlay: resumePlay,
      targetRate: targetRate,
    )) {
      _beginNativeSteady(token);
      return;
    }
    await _handoffToEngine(token, resumePlay);
  }

  void _beginNativeSteady(int token) {
    if (!_nativeValid(token)) return;
    _handoff
      ..steady = true
      ..intentPlaying = true;
    _phase = PlaybackPhase.playing;
    _positionMs = _clampPlan(_positionMs);
    _emit();
    unawaited(ensureWaveform());
    _log('scratch steady native positionMs=$_positionMs');
  }

  /// 停止原生读头并把最终已播位置无回跳地交给普通保音高引擎。
  Future<void> _handoffToEngine(int token, bool resumePlay) async {
    final ({int generation, int epoch})? stop = _prepareNativeStop(token);
    if (stop == null) return;
    _handoff.steady = false;
    // 保留 token 直到普通引擎接管：期间引擎的旧暂停事件不得改写用户意图。
    // stop 返回的是停止时实际已播位置，比过渡结果更接近最新轮询，不能反向覆盖。
    final int stopped = await _stopNative(token);
    if (_isStale(stop.generation) || _handoff.epoch != stop.epoch) return;
    final int finalPosition = _handoff.resolveHandoffPosition(
      stopped,
      _positionMs,
    );
    await _settleToPosition(
      finalPosition,
      resumePlay,
      generation: stop.generation,
      epoch: stop.epoch,
      releaseToken: token,
    );
  }

  ({int generation, int epoch})? _prepareNativeStop(int token) {
    if (!_nativeValid(token)) return null;
    _nativePoll?.cancel();
    _nativePoll = null;
    return (generation: _generation, epoch: _handoff.epoch);
  }

  /// 把普通引擎定位到 [target] 并按意图恢复播放/保持暂停。
  Future<void> _settleToPosition(
    int target,
    bool resumePlay, {
    int? generation,
    int? epoch,
    int releaseToken = 0,
  }) async {
    final int expectedGeneration = generation ?? _generation;
    final int expectedEpoch = epoch ?? _handoff.epoch;
    final PlaybackTimeline? timeline = _timeline;
    final int position = timeline == null ? target : timeline.clampSeekMs(target);
    _positionMs = position;
    _handoff.intentPlaying = resumePlay;
    _phase = resumePlay ? PlaybackPhase.playing : PlaybackPhase.paused;
    _emit();
    unawaited(ensureWaveform());
    await _engineSeek(position);
    if (_isStale(expectedGeneration) ||
        !_handoff.receiptIsCurrent(
          epoch: expectedEpoch,
          releaseToken: releaseToken,
        )) {
      return;
    }
    if (resumePlay && _handoff.intentPlaying) {
      _resumeEngine();
    } else {
      _handoff.awaitingEngineStart = false;
      await _pauseEngineSafely();
    }
    if (_handoff.isValid(releaseToken)) _handoff.release();
  }

  // ---- 原生会话 ----

  /// 打开原生会话并校验 epoch 仍对应本次调用；null 表示已被取代。
  Future<int?> _openChecked({
    required int positionMs,
    required double rate,
    required bool resumePlay,
    required bool dragging,
  }) async {
    final int generation = _generation;
    final int epoch = _handoff.epoch;
    final int token = await _openNativeSession(
      positionMs: positionMs,
      rate: rate,
      resumePlay: resumePlay,
      dragging: dragging,
    );
    if (_isStale(generation) || _handoff.epoch != epoch + 1) return null;
    return token;
  }

  Future<int> _openNativeSession({
    required int positionMs,
    required double rate,
    required bool resumePlay,
    required bool dragging,
  }) async {
    final PlaybackTimeline? timeline = _timeline;
    if (timeline == null || _plan == null) return 0;
    final int generation = _generation;
    _invalidateNative(stop: true);
    final List<ScratchSegment> segments = _scratchSegmentsFor(
      timeline.locate(positionMs),
    );
    if (segments.isEmpty) return 0;
    _handoff.windowStartMs = segments.first.sessionStartMs;
    _handoff.windowEndMs = segments.last.sessionEndMs;
    final int token = _handoff.claim(dragging: dragging);
    _scratchResumePlay = resumePlay;
    try {
      final ScratchSession session = await _scratch.start(
        gestureId: token,
        sessionId: _sessionId ?? '',
        segments: segments,
        positionMs: positionMs,
        rate: rate,
      );
      if (_isStale(generation) || !_nativeValid(token)) {
        unawaited(_stopNative(token));
        return 0;
      }
      _handoff.ready = true;
      // 原生窗口会自行滚动预取；Dart 只用锚点连续片段范围约束手指目标。
      _positionMs = _clampPlan(session.positionMs);
      _startNativePoll(token);
      _emit();
      return token;
    } catch (error) {
      if (_isStale(generation) || !_nativeValid(token)) {
        unawaited(_stopNative(token));
        return 0;
      }
      if (error is ScratchException && error.unavailable) {
        _scratchAvailable = false;
      }
      _handoff
        ..fallback = true
        ..ready = false;
      _nativePoll?.cancel();
      _log(
        error is ScratchException
            ? 'scratch start fallback ${error.code}'
            : 'scratch start fallback ${error.runtimeType}',
      );
      _emit();
      return token;
    }
  }

  /// 当前窗口内首尾相接的全部真实相邻块；真实缺口处停止。
  List<ScratchSegment> _scratchSegmentsFor(PlaybackLocation location) {
    final PlaybackPlan? plan = _plan;
    if (plan == null || plan.clips.isEmpty) return const <ScratchSegment>[];
    final List<PlaybackClip> clips = plan.clips;
    final int anchor = location.clipIndex.clamp(0, clips.length - 1);
    int left = anchor;
    while (left > 0 &&
        clips[left - 1].sessionEndMs == clips[left].sessionStartMs) {
      left--;
    }
    int right = anchor;
    while (right + 1 < clips.length &&
        clips[right + 1].sessionStartMs == clips[right].sessionEndMs) {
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

  int _clampScratchTarget(int target) {
    if (_handoff.ready && !_handoff.fallback) {
      return target.clamp(_handoff.windowStartMs, _handoff.windowEndMs);
    }
    final PlaybackPlan? plan = _plan;
    return plan == null ? target : target.clamp(plan.startMs, plan.endMs);
  }

  int _clampPlan(int positionMs) {
    final PlaybackPlan? plan = _plan;
    return plan == null ? positionMs : positionMs.clamp(plan.startMs, plan.endMs);
  }

  void _startNativePoll(int token) {
    _nativePoll?.cancel();
    _nativePoll = Timer.periodic(
      const Duration(milliseconds: _pollIntervalMs),
      (Timer _) => unawaited(_pollNative(token)),
    );
  }

  /// 约 16ms 的单飞轮询；原生读头的实际位置就是波形与预取的唯一来源。
  Future<void> _pollNative(int token) async {
    if (_pollInFlight || !_nativeValid(token) || _handoff.fallback) return;
    final int generation = _generation;
    final int epoch = _handoff.epoch;
    _pollInFlight = true;
    try {
      final int actual = await _scratch.positionMs(gestureId: token);
      if (!_nativeValid(token) ||
          _handoff.fallback ||
          _isStale(generation) ||
          epoch != _handoff.epoch) {
        return;
      }
      if (actual < 0) {
        _onNativeLost(token);
        return;
      }
      final int position = _clampPlan(actual);
      if (position != _positionMs) {
        _positionMs = position;
        _emit();
        unawaited(ensureWaveform());
      }
      // 连续片段走到真实边界时交给普通引擎处理后续缺口/EOF。
      if (_handoff.steady &&
          position >= _handoff.windowEndMs - kSteadyEndMarginMs) {
        _handoff.steady = false;
        unawaited(_handoffToEngine(token, true));
      }
    } catch (_) {
      // 单次轮询失败保留目标；下一次继续校正。
    } finally {
      _pollInFlight = false;
    }
  }

  void _onNativeLost(int token) {
    if (!_nativeValid(token)) return;
    if (_handoff.steady) {
      // 1× 稳态在窗口尽头自然停止：不标记设备不可用，直接交接剩余播放。
      _handoff.steady = false;
      _log('scratch steady native ended');
      unawaited(_handoffToEngine(token, true));
      return;
    }
    _scratchAvailable = false;
    _handoff
      ..fallback = true
      ..ready = false;
    _nativePoll?.cancel();
    _log('scratch native lost');
    if (_handoff.dragging) {
      // 手指仍在：退化为静默定位，松手由普通引擎 seek。
      _positionMs = _clampScratchTarget(_scratchTargetMs);
      _emit();
      unawaited(ensureWaveform());
      return;
    }
    // 过渡已失效：按当前实际位置立即无回跳交接。
    unawaited(_handoffToEngine(token, _handoff.intentPlaying));
  }

  Future<void> _sendDrag(int token, int positionMs) async {
    try {
      await _scratch.drag(
        gestureId: token,
        positionMs: positionMs,
        inertiaMs: _config.dragInertiaMs,
      );
    } catch (_) {
      // 单次拖动更新失败不改变 UI；下一次事件会重试。
    }
  }

  void _invalidateNative({required bool stop}) {
    _nativePoll?.cancel();
    _nativePoll = null;
    final int previous = _handoff.surrender();
    _scratchPendingEndTargetMs = null;
    if (stop && previous != 0) unawaited(_stopNative(previous));
  }

  bool _nativeValid(int token) => !_disposed && _handoff.isValid(token);

  Future<int> _stopNative(int token) async {
    try {
      return await _scratch.stop(gestureId: token);
    } catch (_) {
      // 通道不可用或手势已结束。
      return -1;
    }
  }

  Future<void> _engineSeek(int positionMs) async {
    try {
      await _engine.seekToSessionMs(positionMs);
    } catch (_) {
      // 定位失败由后续播放/位置流暴露；不在拖动收尾路径上打断状态。
    }
  }

  Future<void> _pauseEngineSafely() async {
    try {
      await _engine.pause();
    } catch (_) {
      // 未加载或已暂停时忽略。
    }
  }

  void _resumeEngine() {
    _handoff.awaitingEngineStart = true;
    _startEnginePlay();
  }

  /// just_audio 的 play() Future 历史上直到停止才 resolve，因此只发出意图。
  void _startEnginePlay() {
    unawaited(_enginePlay());
  }

  Future<void> _enginePlay() async {
    try {
      await _engine.play();
    } on PlaybackEngineException catch (error) {
      if (!_disposed) _fail(error.code, error.message);
    } catch (_) {
      // 播放被新的暂停/卸载打断不是用户可见失败。
    }
  }

  // ---- 配置与波形 ----

  void _onScratchSettingsChanged() {
    final ValueListenable<ScratchConfig>? source = _scratchSettings;
    if (source == null) return;
    _config = source.value;
    _emit();
  }

  /// 懒加载当前位置附近的真实波形窗口；失败不阻塞播放。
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

  bool _waveformRequestStale(int generation, int request) =>
      _isStale(generation) || request != _waveformRequest;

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

    void finish(String? message) {
      _waveformLoadedFromMs = from;
      _waveformLoadedToMs = to;
      _waveformInFlightTargetMs = null;
      _waveformLoading = false;
      _waveformMessage = message;
      _emit();
    }

    try {
      final List<AmplitudePoint> points = await _waveformSource.load(
        plan,
        sessionId: _sessionId,
        priorityMs: target,
        onProgress: (List<AmplitudePoint> partial) {
          if (_waveformRequestStale(generation, request)) return;
          _mergeWaveform(partial, target);
          _emit();
        },
        shouldCancel: () => _waveformRequestStale(generation, request),
      );
      if (_waveformRequestStale(generation, request)) return;
      _mergeWaveform(points, target);
      finish(null);
    } catch (error) {
      if (_waveformRequestStale(generation, request)) return;
      // 失败也记录覆盖范围：避免播放位置每帧重试同一段坏块。
      finish(
        error is PlaybackWaveformException
            ? error.message
            : '波形加载失败：$error',
      );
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
    if (!_handoff.engineMayDriveCursor(_phase)) return;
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
    if (playing) _handoff.awaitingEngineStart = false;
    if (!_handoff.engineMayDrivePlayback(_phase)) return;
    if (playing) {
      if (!_handoff.intentPlaying || _phase == PlaybackPhase.playing) return;
      _phase = PlaybackPhase.playing;
      _emit();
      return;
    }
    // 已发出恢复播放但尚未收到 playing=true 时，忽略手势开始阶段迟到的旧暂停事件。
    if (_handoff.awaitingEngineStart && _handoff.intentPlaying) return;
    // 普通引擎到达 EOF 时也会推送 playing=false；停在真实尾点不应保留“播放中”。
    final PlaybackTimeline? timeline = _timeline;
    final bool atEnd =
        timeline != null &&
        !timeline.isEmpty &&
        _positionMs >= timeline.lastPlayableMs;
    _handoff.intentPlaying = false;
    _phase = atEnd ? PlaybackPhase.ended : PlaybackPhase.paused;
    _emit();
  }

  void _fail(String code, String message) {
    _invalidateNative(stop: true);
    _handoff.intentPlaying = false;
    _phase = PlaybackPhase.failed;
    _failure = AppFailure(code: code, message: message);
    _emit();
  }

  void _log(String message) {
    DebugLog.instance.write(
      DebugLogCategory.playback,
      DebugLogLevel.debug,
      message,
    );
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
