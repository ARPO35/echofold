import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
import '../diagnostics/debug_log.dart';
import '../floating_capsule_metrics.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import '../playback/playback_waveform.dart';
import '../reading/transcript_reader.dart';
import '../settings/app_settings.dart';
import '../settings/settings_surface.dart';
import 'amplitude_strip.dart';
import 'playback_speed_capsule.dart';
import 'recording_admin.dart';
import 'recording_action_shape.dart';
import 'session_list.dart';

/// 读屏自定义动作标签；与左滑共用同一结束业务命令。
const CustomSemanticsAction _endAndSaveAction = CustomSemanticsAction(label: '结束并保存');

/// 录音壳：顶部唯一开始/暂停/继续与左滑结束，中部阅读页、列表页和设置页保活。
class RecordingPage extends StatefulWidget {
  const RecordingPage({super.key, required this.app});

  final EchoAppController app;

  @override
  State<RecordingPage> createState() => _RecordingPageState();
}

class _RecordingPageState extends State<RecordingPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _slide =
      AnimationController.unbounded(vsync: this)..addListener(_rebuildSlide);

  /// 左滑结束保存时展示区的自上而下退出遮罩；仅在提交结束手势时推进到底。
  late final AnimationController _exitFade = AnimationController(
    vsync: this,
    lowerBound: 0,
    upperBound: 1,
    duration: const Duration(milliseconds: 240),
  )..addListener(_rebuildExit);
  bool _exiting = false;
  double _dragStart = 0;
  double _dragOffset = 0;
  double _trackWidth = 0;
  double _dragOrigin = 0;
  double _gestureTravel = 0;
  bool _confirming = false;
  bool _dragEnabled = false;
  int _destination = 1;
  final Set<int> _visiblePages = <int>{1};
  String? _shownNotice;

  /// 稳定父级识别器的位移换算；与回放波形共用同一 px/ms 与方向逻辑。
  final WaveformDragTracker _waveformDrag = WaveformDragTracker();

  /// 每次按下自增；异步续体、监听回调只服务同一 id，旧手势迟到结果直接丢弃。
  int _waveformGestureSeq = 0;
  bool _waveformGestureActive = false;
  bool _waveformGestureEnded = false;
  bool _waveformGestureScratchStarted = false;
  bool _waveformGestureScratchStarting = false;
  bool _waveformGestureOwnsPlayback = false;
  String? _waveformGestureSessionId;
  int _waveformPendingDeltaMs = 0;

  /// 当前监听的录音高频视图与播放控制器；换 app 时重绑，避免旧监听残留。
  ValueListenable<RecordingUiState>? _observedRecording;
  PlaybackController? _observedPlayback;

  /// 阅读区选段（常用）胶囊是否可见；由阅读组件帧末真实可见性回调驱动。
  bool _commonCapsuleVisible = false;

  EchoAppController get _app => widget.app;
  RecordingAdmin get _admin => _app as RecordingAdmin;
  AppSettings get _appSettings => _admin.appSettings;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _app.addListener(_changed);
    _bindLiveSources();
    unawaited(_admin.initialize());
  }

  @override
  void didUpdateWidget(covariant RecordingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.app != widget.app) {
      oldWidget.app.removeListener(_changed);
      widget.app.addListener(_changed);
      _shownNotice = null;
      _resetWaveformGesture();
      _bindLiveSources();
      unawaited(_admin.initialize());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final EchoMotion motion = EchoMotion.of(context);
    if (motion.reduceMotion && _slide.isAnimating) {
      _slide.stop();
      _slide.value = 0;
    }
    if (motion.reduceMotion && _exitFade.isAnimating) {
      _exitFade.stop();
      _exitFade.value = _exitFade.value < 0.5 ? 0 : 1;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_admin.initialize());
      unawaited(_admin.refreshModel());
    }
  }

  void _changed() {
    if (_admin.notice == null) _shownNotice = null;
    if (mounted) setState(() {});
  }

  /// 录音页头部唯一数据源：录音页只服务带高频视图的 [RecordingAdmin]。
  ValueListenable<RecordingUiState> get _recordingSource => _admin.recordingLive;

  void _rebuildSlide() {
    if (mounted) setState(() => _dragOffset = math.max(0, _slide.value));
  }

  void _rebuildExit() {
    if (mounted) setState(() {});
  }

  // ---- 波形水平拖动：录音暂停进入回放 / 已有回放搓碟共用同一手势 ----

  /// 重新绑定录音高频视图与播放控制器监听；同一实例不重复挂。
  void _bindLiveSources() {
    final ValueListenable<RecordingUiState> source = _recordingSource;
    if (!identical(source, _observedRecording)) {
      _observedRecording?.removeListener(_onRecordingLiveChanged);
      _observedRecording = source;
      source.addListener(_onRecordingLiveChanged);
    }
    final PlaybackController? playback = _admin.playback;
    if (!identical(playback, _observedPlayback)) {
      _observedPlayback?.removeListener(_onPlaybackChanged);
      _observedPlayback = playback;
      playback?.addListener(_onPlaybackChanged);
    }
  }

  /// 允许从波形起手进入回放的录音态：暂停与存储不足暂停都还有已封存音频。
  static bool _isPausedScrubState(RecordingUiState state) =>
      state.state == SessionState.paused || state.state == SessionState.lowStoragePaused;

  void _onWaveformDragStart(DragStartDetails details) {
    _waveformDrag.start(details.localPosition.dx);
    _resetWaveformGesture();
    final int id = _waveformGestureSeq;
    _waveformGestureActive = true;

    final PlaybackController? playback = _admin.playback;
    if (playback == null) {
      _waveformGestureActive = false;
      return;
    }
    if (playback.value.active) {
      // 已有回放：同一手势直接搓碟，不改会话。
      _waveformGestureSessionId = playback.value.sessionId;
      unawaited(_ensureWaveformScratch(playback, id));
      return;
    }
    final RecordingUiState state = _recordingSource.value;
    final String? sessionId = state.sessionId;
    if (!_isPausedScrubState(state) || sessionId == null) {
      // 录制中、保存中或空闲：不抢手势，也不改任何播放状态。
      _waveformGestureActive = false;
      return;
    }
    // 录音暂停且已有已封存会话：从现有原始采音绝对终点进入回放，不自动播放。
    _waveformGestureSessionId = sessionId;
    _waveformGestureOwnsPlayback = true;
    DebugLog.instance.write(
      DebugLogCategory.recording,
      DebugLogLevel.debug,
      '暂停态拖动波形进入回放',
    );
    unawaited(_startWaveformPlayback(playback, id, sessionId, state.elapsedMs));
  }

  void _onWaveformDragUpdate(DragUpdateDetails details, double width) {
    if (!_waveformGestureActive) return;
    final int delta = _waveformDrag.update(details.localPosition.dx, width);
    if (delta == 0) return;
    final PlaybackController? playback = _admin.playback;
    if (playback == null) {
      _invalidateWaveformGesture();
      return;
    }
    final PlaybackUi ui = playback.value;
    if (_waveformGestureSessionId != null &&
        ui.sessionId != null &&
        ui.sessionId != _waveformGestureSessionId) {
      // 会话被切换：旧手势失效，不把位移写进新会话。
      _invalidateWaveformGesture();
      return;
    }
    if (!_waveformGestureScratchStarted) {
      // 加载/开轨中先累计，待 beginScratch 就绪后一次性重放，避免首段位移丢失。
      _waveformPendingDeltaMs += delta;
      return;
    }
    playback.updateScratchDisplacement(delta);
  }

  void _endWaveformPointer() {
    if (!_waveformGestureActive) return;
    _waveformGestureActive = false;
    _waveformGestureEnded = true;
    final PlaybackController? playback = _admin.playback;
    if (playback == null) {
      _resetWaveformGesture();
      return;
    }
    if (_waveformGestureScratchStarted) {
      unawaited(_finishWaveformGesture(playback, _waveformGestureSeq));
    }
    // 未开轨时不在这里结束：startSession/beginScratch 的异步续体会在就绪后补发，
    // 保证快速松手也把落点写入控制器。
  }

  /// 录音暂停起手后：等控制器真正 ready 再开搓碟，期间累计的位移一次重放。
  Future<void> _startWaveformPlayback(
    PlaybackController playback,
    int id,
    String sessionId,
    int startMs,
  ) async {
    try {
      await playback.startSession(sessionId, startMs: startMs, autoPlay: false);
    } catch (_) {
      // 控制器已在 value 暴露失败；本次手势结束即可，不重复弹错。
    }
    if (!mounted || _waveformGestureSeq != id) return;
    // 加载期间若录音已恢复/切会话，回滚刚拉起的回放，绝不留后台播放。
    final RecordingUiState now = _recordingSource.value;
    if (!_isPausedScrubState(now) || now.sessionId != sessionId) {
      _invalidateWaveformGesture(exitPlayback: true);
      return;
    }
    if (!playback.value.active || playback.value.phase == PlaybackPhase.failed) {
      _resetWaveformGesture();
      return;
    }
    await _ensureWaveformScratch(playback, id);
  }

  /// 确保进入搓碟：未 ready 时先不动，由播放监听在就绪后重试。
  Future<void> _ensureWaveformScratch(PlaybackController playback, int id) async {
    if (_waveformGestureScratchStarted || _waveformGestureScratchStarting) return;
    if (_waveformGestureSeq != id) return;
    final PlaybackUi ui = playback.value;
    if (!ui.active || !ui.canPlay) return;
    _waveformGestureScratchStarting = true;
    try {
      await playback.beginScratch();
    } finally {
      _waveformGestureScratchStarting = false;
    }
    if (!mounted || _waveformGestureSeq != id) return;
    if (playback.value.phase != PlaybackPhase.scratching) return;
    _waveformGestureScratchStarted = true;
    final int pending = _waveformPendingDeltaMs;
    _waveformPendingDeltaMs = 0;
    if (pending != 0) playback.updateScratchDisplacement(pending);
    if (_waveformGestureEnded) {
      unawaited(_finishWaveformGesture(playback, id));
    }
  }

  Future<void> _finishWaveformGesture(PlaybackController playback, int id) async {
    if (_waveformGestureSeq != id) return; // 已被新手势接管
    _clearWaveformGesture();
    await playback.endScratch();
    // endScratch 已把回放停在手指落点；保持回放视图（录音仍暂停），不自动播放。
  }

  void _onRecordingLiveChanged() {
    if (!_waveformGestureActive && !_waveformGestureEnded) return;
    final RecordingUiState state = _observedRecording?.value ?? _recordingSource.value;
    final bool sameSession = state.sessionId == _waveformGestureSessionId;
    if (!_isPausedScrubState(state) || !sameSession) {
      // 恢复录制/切会话/会话清除：旧拖动失效；由本手势拉起的回放一并退出。
      _invalidateWaveformGesture(exitPlayback: _waveformGestureOwnsPlayback);
    }
  }

  void _onPlaybackChanged() {
    if (!_waveformGestureActive && !_waveformGestureEnded) return;
    final PlaybackController? playback = _admin.playback;
    if (playback == null) return;
    final PlaybackUi ui = playback.value;
    if (_waveformGestureSessionId != null &&
        ui.sessionId != null &&
        ui.sessionId != _waveformGestureSessionId) {
      _invalidateWaveformGesture();
      return;
    }
    if (!_waveformGestureOwnsPlayback && !ui.active) {
      // 原本已在回放却被退出：旧手势失效。
      _invalidateWaveformGesture();
      return;
    }
    if (!_waveformGestureScratchStarted &&
        !_waveformGestureScratchStarting &&
        ui.active &&
        ui.canPlay) {
      // 加载完成：补一次开轨；快速松手时由续体在就绪后补发落点。
      unawaited(_ensureWaveformScratch(playback, _waveformGestureSeq));
    }
  }

  void _invalidateWaveformGesture({bool exitPlayback = false}) {
    final PlaybackController? playback = _admin.playback;
    final bool scratchStarted = _waveformGestureScratchStarted;
    final bool owns = _waveformGestureOwnsPlayback;
    _resetWaveformGesture();
    if (playback == null) return;
    if (exitPlayback && owns) {
      unawaited(playback.exit());
    } else if (scratchStarted) {
      unawaited(playback.endScratch());
    }
  }

  void _clearWaveformGesture() {
    _waveformGestureActive = false;
    _waveformGestureEnded = false;
    _waveformGestureScratchStarted = false;
    _waveformGestureScratchStarting = false;
    _waveformGestureOwnsPlayback = false;
    _waveformGestureSessionId = null;
    _waveformPendingDeltaMs = 0;
  }

  void _resetWaveformGesture() {
    _waveformGestureSeq++;
    _clearWaveformGesture();
  }

  /// 让退出遮罩平滑推进；减少动态效果时直接落位。
  Future<void> _animateExitTo(double target, EchoMotion motion) async {
    if (!mounted) return;
    if (motion.reduceMotion) {
      _exitFade.value = target;
      return;
    }
    try {
      await _exitFade.animateTo(target, duration: motion.base, curve: motion.fadeCurve).orCancel;
    } on TickerCanceled {
      // 页面已释放或手势重新接管；保留当前呈现值，不强制归零。
    }
  }

  /// 左滑未达标或取消：从当前遮罩位置平滑恢复到可见。
  void _restoreExit() {
    if (_exiting || !mounted) return;
    if (_exitFade.value == 0) return;
    unawaited(_animateExitTo(0, EchoMotion.of(context)));
  }

  /// 左滑达标：先把剩余退出遮罩播完（期间保留当前视图），再提交录音保存。
  Future<void> _beginExit() async {
    if (_exiting || !mounted) return;
    setState(() => _exiting = true);
    final EchoMotion motion = EchoMotion.of(context);
    await _animateExitTo(1, motion);
    if (!mounted) {
      _exiting = false;
      return;
    }
    await _app.endSessionBySwipe();
    if (!mounted) {
      _exiting = false;
      return;
    }
    final RecordingUiState state = _app.recording;
    final bool failed =
        state.state != SessionState.idle || _admin.recoveryRequired;
    if (failed) {
      await _animateExitTo(0, motion);
      if (mounted) setState(() => _exiting = false);
      return;
    }
    if (mounted) {
      setState(() {
        _exitFade.value = 0;
        _exiting = false;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _invalidateWaveformGesture(exitPlayback: _waveformGestureOwnsPlayback);
    _observedRecording?.removeListener(_onRecordingLiveChanged);
    _observedPlayback?.removeListener(_onPlaybackChanged);
    _app.removeListener(_changed);
    _slide.dispose();
    _exitFade.dispose();
    super.dispose();
  }

  bool get _recordPageActive => _destination == 1 && _visiblePages.contains(1);

  /// 唯一的 Tab 切换入口：底栏点击与列表显式打开会话共用，保持动画/保活语义。
  void _selectDestination(int value) {
    final EchoMotion motion = EchoMotion.of(context);
    setState(() {
      if (motion.reduceMotion) _visiblePages.clear();
      _visiblePages.add(value);
      _destination = value;
    });
  }

  /// 列表用户点开某条会话后，只在控制器确实接受该 ID 时切到阅读页。
  void _openSessionFromList(String sessionId) {
    if (!mounted || _app.selectedSessionId != sessionId) return;
    if (_destination == 1) return;
    _selectDestination(1);
  }

  Future<void> _start() async {
    final RecordingAdmin admin = _admin;
    if (_confirming || !admin.canStartRecording) return;
    if (admin.modelReady) {
      await _app.toggleRecording();
      return;
    }
    setState(() => _confirming = true);
    try {
      final bool? confirmed = await showEchoDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('仅录音'),
          content: const Text('本地转写模型尚不可用。开始后只采集并保存音频，不生成转写。'),
          actions: <Widget>[
            EchoPress(
              child: TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
            ),
            EchoPress(
              child: FilledButton.icon(
                onPressed: () => Navigator.pop(context, true),
                icon: const Icon(Icons.mic),
                label: const Text('开始仅录音'),
              ),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) await admin.startOnlyRecording();
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _mainAction() async {
    final RecordingAdmin admin = _admin;
    if (admin.canStartRecording) return _start();
    if (admin.canPauseRecording || admin.canResumeRecording) await _app.toggleRecording();
  }

  void _animateBack(double velocity) {
    if (!mounted) return;
    final EchoMotion motion = EchoMotion.of(context);
    _slide.stop();
    if (motion.reduceMotion) {
      _slide.value = 0;
      return;
    }
    _slide.value = _dragOffset;
    _slide.animateWith(SpringSimulation(motion.swipeSpring, _dragOffset, 0, velocity));
  }

  void _dragStartGesture(DragStartDetails details, bool enabled) {
    _slide.stop();
    if (!_exiting) _exitFade.stop();
    _dragStart = details.globalPosition.dx;
    _dragOrigin = _dragOffset;
    _gestureTravel = 0;
    _dragEnabled = enabled;
  }

  void _dragUpdate(DragUpdateDetails details) {
    if (!_dragEnabled || _exiting) return;
    _gestureTravel = _dragStart - details.globalPosition.dx;
    _slide.value = (_dragOrigin + _gestureTravel).clamp(0, _trackWidth);
    // 展示区退出进度与手指位移同归一化，越过阈值提交时继续推进到底。
    _exitFade.value = _trackWidth <= 0 ? 0 : (_slide.value / _trackWidth).clamp(0.0, 1.0);
  }

  void _dragEnd(DragEndDetails details, bool canStop) {
    final double threshold = math.min(96, _trackWidth * 0.4);
    final bool commit = _dragEnabled && canStop && _gestureTravel >= threshold;
    _dragEnabled = false;
    if (commit) {
      unawaited(_beginExit());
    } else {
      _restoreExit();
    }
    _animateBack(-details.velocity.pixelsPerSecond.dx);
  }

  String _statusLabel(SessionState state) => switch (state) {
        SessionState.idle => '准备录音',
        SessionState.recording => _admin.onlyRecording ? '正在录音' : '正在录音与转写',
        SessionState.paused => '已暂停',
        SessionState.stopping => '正在保存',
        SessionState.lowStoragePaused => '存储不足，录音已暂停',
        SessionState.failed => '录音未能保存',
      };

  /// 从转写胶囊“播放”：从该段真实音频区间进入独立播放模式。
  Future<void> _playTranscriptSegment(SegmentView segment) async {
    final PlaybackController? playback = _admin.playback;
    final String? sessionId = _app.selectedSessionId;
    if (playback == null || sessionId == null) return;
    final SessionState state = _app.recording.state;
    if (state == SessionState.recording || state == SessionState.stopping) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先手动暂停当前录音，再回听音频。')),
      );
      return;
    }
    await playback.startSession(
      sessionId,
      startMs: segment.segment.capturedStartMs,
      autoPlay: true,
    );
  }

  /// 阅读区常用胶囊真实可见性：帧末回调，更新倍速胶囊的底部位置。
  void _onCommonCapsuleVisibilityChanged(bool visible) {
    if (!mounted || _commonCapsuleVisible == visible) return;
    setState(() => _commonCapsuleVisible = visible);
  }

  /// 转写区挂载点：播放模式把绝对采音毫秒位置透传给阅读组件。
  Widget _buildTranscriptSurface() {
    final PlaybackController? playback = _admin.playback;
    Widget build({int? positionMs}) => KeyedSubtree(
          key: const PageStorageKey<String>('recording-transcript-scroll'),
          child: TranscriptReader(
            controller: _app,
            active: _recordPageActive,
            playbackPositionMs: positionMs,
            onCapsuleVisibilityChanged: _onCommonCapsuleVisibilityChanged,
            onPlaySegment: playback == null
                ? null
                : (SegmentView segment) => unawaited(_playTranscriptSegment(segment)),
          ),
        );
    if (playback == null) return build();
    return ValueListenableBuilder<PlaybackUi>(
      valueListenable: playback,
      builder: (BuildContext context, PlaybackUi p, Widget? _) =>
          build(positionMs: p.active ? p.positionMs : null),
    );
  }

  Widget _changingText(String text, {Key? key, TextStyle? style}) {
    final EchoMotion motion = EchoMotion.of(context);
    if (motion.reduceMotion) return Text(text, key: key, style: style);
    return KeyedSubtree(
      key: key,
      child: AnimatedSize(
        duration: motion.base,
        curve: motion.geometryCurve,
        alignment: Alignment.centerLeft,
        child: AnimatedSwitcher(
          duration: motion.fade,
          switchInCurve: motion.fadeCurve,
          switchOutCurve: motion.fadeCurve,
          child: Text(text, key: ValueKey<String>(text), style: style),
        ),
      ),
    );
  }

  Widget _errorPanel(RecordingUiState state) {
    final RecordingAdmin admin = _admin;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final EchoMotion motion = EchoMotion.of(context);
    final AppFailure? failure = state.failure;
    final Widget panel = failure == null && state.storageWarning == null
        ? const SizedBox.shrink(key: ValueKey<String>('no-error'))
        : AnimatedContainer(
            key: ValueKey<String>('${failure?.code}:${state.storageWarning}'),
            duration: motion.base,
            padding: const EdgeInsets.all(16),
            margin: const EdgeInsets.only(top: 12),
            decoration: BoxDecoration(
              color: colors.errorContainer,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (state.storageWarning case final String warning)
                  Text(warning, style: TextStyle(color: colors.onErrorContainer)),
                if (failure != null)
                  Text(
                    failure.message,
                    key: const Key('recording-error'),
                    style: TextStyle(color: colors.onErrorContainer),
                  ),
                if (admin.permanentlyDenied)
                  EchoPress(
                    child: TextButton.icon(
                      onPressed: admin.modelBusy ? null : admin.openPermissionSettings,
                      icon: const Icon(Icons.settings),
                      label: const Text('打开系统设置'),
                    ),
                  ),
                if (!admin.connected)
                  EchoPress(
                    child: TextButton.icon(
                      onPressed: admin.modelBusy ? null : () => unawaited(admin.initialize()),
                      icon: const Icon(Icons.sync),
                      label: const Text('重新连接'),
                    ),
                  ),
              ],
            ),
          );
    if (motion.reduceMotion) return panel;
    return AnimatedSize(
      duration: motion.base,
      curve: motion.geometryCurve,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(duration: motion.fade, child: panel),
    );
  }

  Widget _sessionActions(RecordingUiState state) {
    final RecordingAdmin admin = _admin;
    final bool recovery = admin.recoveryRequired;
    final bool failedToSave = state.state == SessionState.failed && state.sessionId != null;
    final bool canStop = admin.canStopRecording;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        // 普通「结束并保存」第二入口已移除，结束只保留左滑与主控语义；
        // 这里只保留失败后的重试保存与待恢复提示，不丢恢复能力。
        if (failedToSave || recovery)
          EchoPress(
            child: OutlinedButton.icon(
              key: const Key('recording-stop-button'),
              onPressed: canStop ? _app.stopRecording : null,
              icon: const Icon(Icons.stop_rounded),
              label: Text(recovery ? '录音待恢复' : '重试保存'),
            ),
          ),
        _errorPanel(state),
      ],
    );
  }

  bool _hasSessionActions(RecordingUiState state) {
    return (state.state == SessionState.failed && state.sessionId != null) ||
        _admin.recoveryRequired ||
        state.failure != null ||
        state.storageWarning != null;
  }

  Widget _listPage() =>
      SessionListPanel(app: _app, admin: _admin, onOpenSession: _openSessionFromList);

  Widget _settingsPage() => SettingsSurface(app: _app, admin: _admin, settings: _appSettings);

  void _maybeShowNotice() {
    final RecordingAdmin admin = _admin;
    final String? notice = admin.notice;
    if (notice == null || notice == _shownNotice) return;
    _shownNotice = notice;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
      unawaited(admin.clearNotice());
    });
  }

  Widget _buildHeader(ColorScheme colors, EchoMotion motion) {
    final RecordingAdmin admin = _admin;
    final PlaybackController? playbackController = admin.playback;
    return _HeaderStructureBuilder(
      recording: _recordingSource,
      playback: playbackController,
      builder: (BuildContext context, RecordingUiState state, PlaybackUi playback) {
        final bool playbackMode = playback.active;
        final bool canStart = admin.canStartRecording;
        final bool canPause = admin.canPauseRecording;
        final bool canResume = admin.canResumeRecording;
        final bool canStop = admin.canStopRecording;
        final bool busy = admin.modelBusy;
        final bool canMain = !_exiting &&
            (playbackMode
                ? (!playback.busy && playback.canPlay)
                : (!_confirming && (canStart || canPause || canResume)));
        // 只有正常录音允许结束时才暴露可执行的自定义语义动作；失败重试保存仍走可见按钮。
        final bool canEnd = !_exiting && !playbackMode && canStop && state.canStop;
        final TextTheme text = Theme.of(context).textTheme;
        final double phase = playbackMode
            ? (playback.playing ? 1 : 2)
            : switch (state.state) {
                SessionState.recording => 1,
                SessionState.paused => 2,
                _ => 0,
              };
        final String startLabel = admin.modelReady ? '开始录音与转写' : '开始仅录音';
        final String actionLabel = _exiting
            ? '正在保存'
            : playbackMode
                ? (playback.playing ? '暂停回放' : '继续回放')
                : switch (state.state) {
                    SessionState.recording => '暂停录音；向左拖动结束并保存',
                    SessionState.paused => '继续录音；向左拖动结束并保存',
                    _ => startLabel,
                  };
        final String hint = playbackMode
            ? (playback.failure?.message ?? '')
            : canStop
                ? ''
                : switch (state.state) {
                    SessionState.idle => '点击按钮$startLabel',
                    _ => busy ? '正在确认录音状态…' : '请先处理上方提示',
                  };
        final VoidCallback? mainTap = playbackMode
            ? (canMain ? () => unawaited(playbackController!.togglePlayPause()) : null)
            : (canMain ? _mainAction : null);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
              child: Material(
                color: colors.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(44),
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: LayoutBuilder(builder: (BuildContext context, BoxConstraints box) {
                    const double buttonSize = 64;
                    _trackWidth = math.max(0, box.maxWidth - buttonSize);
                    final double waveformWidth = math.max(0, box.maxWidth - buttonSize - 20);
                    return SizedBox(
                      height: buttonSize,
                      child: Stack(
                        alignment: Alignment.center,
                        children: <Widget>[
                          Positioned(
                            left: 8,
                            right: buttonSize + 12,
                            // 识别器固定在稳定父级：AmplitudeStrip 与
                            // PlaybackWaveform 互换时同一 pointer stream 不被拆掉。
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              dragStartBehavior: DragStartBehavior.down,
                              onHorizontalDragStart: _onWaveformDragStart,
                              onHorizontalDragUpdate: (DragUpdateDetails details) =>
                                  _onWaveformDragUpdate(details, waveformWidth),
                              onHorizontalDragEnd: (_) => _endWaveformPointer(),
                              onHorizontalDragCancel: _endWaveformPointer,
                              child: playbackMode
                                  ? _PlaybackWaveformLeaf(playback: playbackController!)
                                  // 不加 EchoPress：切换时卸载 RenderPointerListener 会中断同一手势。
                                  : _RecordingAmplitudeLeaf(recording: _recordingSource),
                            ),
                          ),
                          Positioned(
                            right: playbackMode ? 0.0 : _dragOffset.clamp(0, _trackWidth),
                            child: GestureDetector(
                              key: const Key('recording-drag-button'),
                              dragStartBehavior: DragStartBehavior.down,
                              behavior: HitTestBehavior.opaque,
                              onHorizontalDragStart: (DragStartDetails details) => _dragStartGesture(
                                  details, !_exiting && !playbackMode && canStop),
                              onHorizontalDragUpdate: _dragUpdate,
                              onHorizontalDragCancel: () {
                                _dragEnabled = false;
                                _restoreExit();
                                _animateBack(0);
                              },
                              onHorizontalDragEnd: (DragEndDetails details) =>
                                  _dragEnd(details, !_exiting && !playbackMode && canStop),
                              child: Semantics(
                                key: const Key('recording-main-semantics'),
                                excludeSemantics: true,
                                onTap: mainTap,
                                button: true,
                                enabled: canMain,
                                focusable: true,
                                label: actionLabel,
                                customSemanticsActions: canEnd
                                    ? <CustomSemanticsAction, VoidCallback>{
                                        _endAndSaveAction: () => unawaited(_beginExit()),
                                      }
                                    : null,
                                child: EchoPress(
                                  borderRadius: BorderRadius.circular(32),
                                  child: TweenAnimationBuilder<double>(
                                    tween: Tween<double>(end: phase == 1 ? 22 : 32),
                                    duration: motion.base,
                                    curve: motion.geometryCurve,
                                    builder: (BuildContext context, double radius, Widget? child) =>
                                        SizedBox.square(
                                      dimension: buttonSize,
                                      child: FilledButton(
                                        key: const Key('recording-main-action'),
                                        style: FilledButton.styleFrom(
                                          padding: EdgeInsets.zero,
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(radius),
                                          ),
                                        ),
                                        onPressed: mainTap,
                                        child: child!,
                                      ),
                                    ),
                                    child: RepaintBoundary(
                                      key: const Key('recording-shape-image'),
                                      child: RecordingActionShape(
                                        phase: phase,
                                        color: canMain
                                            ? colors.onPrimary
                                            : colors.onSurface.withValues(alpha: 0.38),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 20,
                runSpacing: 4,
                children: <Widget>[
                  Semantics(
                    liveRegion: true,
                    child: _changingText(
                      playbackMode
                          ? (playback.playing ? '正在回放' : '已暂停回放')
                          : _statusLabel(state.state),
                      key: const Key('recording-status'),
                      style: text.bodyMedium,
                    ),
                  ),
                  _HeaderDurationText(
                    recording: _recordingSource,
                    playback: playbackController,
                    playbackMode: playbackMode,
                    style: text.bodyMedium?.copyWith(
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]),
                  ),
                ],
              ),
            ),
            if (hint.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _changingText(
                    hint,
                    style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ),
              ),
            if (!playbackMode && _hasSessionActions(state))
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.32),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                  child: _sessionActions(state),
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    _maybeShowNotice();
    final ColorScheme colors = Theme.of(context).colorScheme;
    final EchoMotion motion = EchoMotion.of(context);
    final PlaybackController? playback = _admin.playback;

    final Widget reading = TranscriptExitMask(
      progress: _exitFade.value,
      child: _buildTranscriptSurface(),
    );
    final List<Widget> pages = <Widget>[
      _listPage(),
      reading,
      _settingsPage(),
    ];

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: <Widget>[
            if (_destination == 1) _buildHeader(colors, motion),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  for (int i = 0; i < pages.length; i++)
                    Offstage(
                      offstage: !_visiblePages.contains(i),
                      child: IgnorePointer(
                        ignoring: i != _destination,
                        child: ExcludeSemantics(
                          excluding: i != _destination,
                          child: TickerMode(
                            enabled: _visiblePages.contains(i),
                            child: AnimatedOpacity(
                              opacity: i == _destination ? 1 : 0,
                              duration: motion.fade,
                              curve: motion.fadeCurve,
                              onEnd: () {
                                if (mounted && i != _destination) {
                                  setState(() => _visiblePages.remove(i));
                                }
                              },
                              child: AnimatedSlide(
                                offset: i == _destination || motion.reduceMotion
                                    ? Offset.zero
                                    : Offset(i < _destination ? -0.035 : 0.035, 0),
                                duration: motion.base,
                                curve: motion.geometryCurve,
                                child: pages[i],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (playback != null)
                    _PlaybackSpeedOverlay(
                      playback: playback,
                      showOnPage: _destination == 1,
                      bottom: FloatingCapsuleMetrics.speedCapsuleBottom(
                        commonCapsuleVisible: _commonCapsuleVisible,
                      ),
                      motion: motion,
                    ),
                  PerformanceChartOverlay(settings: _appSettings),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(40),
                child: EchoPress(
                  scale: 0.99,
                  child: NavigationBar(
                    selectedIndex: _destination,
                    onDestinationSelected: _selectDestination,
                    animationDuration: motion.base,
                    destinations: const <Widget>[
                      NavigationDestination(
                        key: Key('recording-nav-list'),
                        icon: Icon(Icons.view_list_outlined),
                        selectedIcon: Icon(Icons.view_list_rounded),
                        label: '列表',
                      ),
                      NavigationDestination(
                        key: Key('recording-nav-record'),
                        icon: Icon(Icons.mic_none_rounded),
                        selectedIcon: Icon(Icons.mic_rounded),
                        label: '录音',
                      ),
                      NavigationDestination(
                        key: Key('recording-nav-settings'),
                        icon: Icon(Icons.settings_outlined),
                        selectedIcon: Icon(Icons.settings_rounded),
                        label: '设置',
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatDuration(int milliseconds) {
  final int seconds = milliseconds ~/ 1000;
  final String hours = (seconds ~/ 3600).toString().padLeft(2, '0');
  final String minutes = (seconds ~/ 60 % 60).toString().padLeft(2, '0');
  final String remainder = (seconds % 60).toString().padLeft(2, '0');
  return '$hours:$minutes:$remainder';
}

/// header 结构只关心参与布局/文案结构的低频字段；高频位置与振幅被排除。
typedef _HeaderStructureKey = ({
  SessionState state,
  String? sessionId,
  String? storageWarning,
  bool isDispatching,
  String? failureCode,
  String? failureMessage,
  bool playbackActive,
  String? playbackSessionId,
  bool playbackPlaying,
  bool playbackBusy,
  bool playbackCanPlay,
  bool scratchAvailable,
  bool waveformLoading,
  String? waveformMessage,
  String? playbackFailureCode,
  String? playbackFailureMessage,
});

_HeaderStructureKey _headerStructureKey(RecordingUiState state, PlaybackUi playback) => (
      state: state.state,
      sessionId: state.sessionId,
      storageWarning: state.storageWarning,
      isDispatching: state.isDispatching,
      failureCode: state.failure?.code,
      failureMessage: state.failure?.message,
      playbackActive: playback.active,
      playbackSessionId: playback.sessionId,
      playbackPlaying: playback.playing,
      playbackBusy: playback.busy,
      playbackCanPlay: playback.canPlay,
      scratchAvailable: playback.scratchAvailable,
      waveformLoading: playback.waveformLoading,
      waveformMessage: playback.waveformMessage,
      playbackFailureCode: playback.failure?.code,
      playbackFailureMessage: playback.failure?.message,
    );

/// 只在低频结构字段变化时重建 header；位置/振幅/时长推进不触发整块重建。
final class _HeaderStructureBuilder extends StatefulWidget {
  const _HeaderStructureBuilder({
    required this.recording,
    required this.playback,
    required this.builder,
  });

  final ValueListenable<RecordingUiState> recording;
  final ValueListenable<PlaybackUi>? playback;
  final Widget Function(BuildContext context, RecordingUiState state, PlaybackUi playback)
      builder;

  @override
  State<_HeaderStructureBuilder> createState() => _HeaderStructureBuilderState();
}

final class _HeaderStructureBuilderState extends State<_HeaderStructureBuilder> {
  late _HeaderStructureKey _key;

  @override
  void initState() {
    super.initState();
    _key = _currentKey();
    widget.recording.addListener(_onSourceChanged);
    widget.playback?.addListener(_onSourceChanged);
  }

  _HeaderStructureKey _currentKey() => _headerStructureKey(
        widget.recording.value,
        widget.playback?.value ?? const PlaybackUi.idle(),
      );

  void _onSourceChanged() {
    final _HeaderStructureKey next = _currentKey();
    if (next != _key && mounted) setState(() => _key = next);
  }

  @override
  void didUpdateWidget(covariant _HeaderStructureBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recording != widget.recording) {
      oldWidget.recording.removeListener(_onSourceChanged);
      widget.recording.addListener(_onSourceChanged);
    }
    if (oldWidget.playback != widget.playback) {
      oldWidget.playback?.removeListener(_onSourceChanged);
      widget.playback?.addListener(_onSourceChanged);
    }
    _key = _currentKey();
  }

  @override
  void dispose() {
    widget.recording.removeListener(_onSourceChanged);
    widget.playback?.removeListener(_onSourceChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(
        context,
        widget.recording.value,
        widget.playback?.value ?? const PlaybackUi.idle(),
      );
}

/// 时长文本独立监听；只有格式化后的字符串变化才重建 Text。
final class _HeaderDurationText extends StatefulWidget {
  const _HeaderDurationText({
    required this.recording,
    required this.playback,
    required this.playbackMode,
    required this.style,
  });

  final ValueListenable<RecordingUiState> recording;
  final ValueListenable<PlaybackUi>? playback;
  final bool playbackMode;
  final TextStyle? style;

  @override
  State<_HeaderDurationText> createState() => _HeaderDurationTextState();
}

final class _HeaderDurationTextState extends State<_HeaderDurationText> {
  late String _text;
  ValueListenable<RecordingUiState>? _recording;
  ValueListenable<PlaybackUi>? _playback;

  @override
  void initState() {
    super.initState();
    _text = _currentText();
    _attach();
  }

  String _currentText() {
    final int ms = widget.playbackMode
        ? (widget.playback?.value.positionMs ?? 0)
        : widget.recording.value.elapsedMs;
    return _formatDuration(ms);
  }

  void _attach() {
    if (widget.playbackMode) {
      _playback = widget.playback;
      _playback?.addListener(_onSourceChanged);
    } else {
      _recording = widget.recording;
      _recording!.addListener(_onSourceChanged);
    }
  }

  void _detach() {
    _recording?.removeListener(_onSourceChanged);
    _recording = null;
    _playback?.removeListener(_onSourceChanged);
    _playback = null;
  }

  void _onSourceChanged() {
    final String next = _currentText();
    if (next != _text && mounted) setState(() => _text = next);
  }

  @override
  void didUpdateWidget(covariant _HeaderDurationText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playbackMode != widget.playbackMode ||
        oldWidget.recording != widget.recording ||
        oldWidget.playback != widget.playback) {
      _detach();
      _attach();
    }
    _text = _currentText();
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(
        _text,
        key: const Key('recording-duration'),
        style: widget.style,
      );
}

/// 实时振幅条独立监听；header 结构不跟随振幅/时钟重建。
final class _RecordingAmplitudeLeaf extends StatelessWidget {
  const _RecordingAmplitudeLeaf({required this.recording});

  final ValueListenable<RecordingUiState> recording;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<RecordingUiState>(
        valueListenable: recording,
        builder: (BuildContext context, RecordingUiState state, Widget? _) => AmplitudeStrip(
          key: ValueKey<String?>(state.sessionId),
          amplitudes: state.amplitudes,
          frozen: state.waveformFrozen,
          height: 48,
        ),
      );
}

/// 回放波形与空视口提示独立监听；位置/振幅推进只重建这一叶子。
final class _PlaybackWaveformLeaf extends StatelessWidget {
  const _PlaybackWaveformLeaf({required this.playback});

  final ValueListenable<PlaybackUi> playback;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<PlaybackUi>(
        valueListenable: playback,
        builder: (BuildContext context, PlaybackUi ui, Widget? _) {
          final ColorScheme colors = Theme.of(context).colorScheme;
          final TextTheme text = Theme.of(context).textTheme;
          return Stack(
            fit: StackFit.passthrough,
            children: <Widget>[
              PlaybackWaveform(
                key: ValueKey<String>('playback-waveform-${ui.sessionId}'),
                amplitudes: ui.amplitudes,
                positionMs: ui.positionMs,
                active: ui.active,
                playing: ui.playing,
                height: 48,
                scratchAvailable: ui.scratchAvailable,
              ),
              // 只有当前视口没有任何真实包络时才提示。
              if (!ui.hasWaveformNear(
                ui.positionMs,
                PlaybackWaveform.defaultWindowMs ~/ 2 + 200,
              ))
                Positioned.fill(
                  child: IgnorePointer(
                    child: Center(
                      child: Text(
                        ui.waveformMessage ??
                            (ui.waveformLoading ? '正在加载波形…' : '此处暂无波形'),
                        key: const Key('playback-waveform-status'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      );
}

/// 速度胶囊只在显示状态或 speed 变化时重建，位置事件不再重建整条定位链。
final class _PlaybackSpeedOverlay extends StatefulWidget {
  const _PlaybackSpeedOverlay({
    required this.playback,
    required this.showOnPage,
    required this.bottom,
    required this.motion,
  });

  final PlaybackController playback;
  final bool showOnPage;
  final double bottom;
  final EchoMotion motion;

  @override
  State<_PlaybackSpeedOverlay> createState() => _PlaybackSpeedOverlayState();
}

final class _PlaybackSpeedOverlayState extends State<_PlaybackSpeedOverlay> {
  bool _shown = false;
  double _speed = 1;

  @override
  void initState() {
    super.initState();
    widget.playback.addListener(_onPlaybackChanged);
    _capture();
  }

  void _capture() {
    final PlaybackUi ui = widget.playback.value;
    _shown = widget.showOnPage && ui.active;
    _speed = ui.speed;
  }

  void _onPlaybackChanged() {
    final PlaybackUi ui = widget.playback.value;
    final bool shown = widget.showOnPage && ui.active;
    if (shown != _shown || ui.speed != _speed) {
      setState(() {
        _shown = shown;
        _speed = ui.speed;
      });
    }
  }

  @override
  void didUpdateWidget(covariant _PlaybackSpeedOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playback != widget.playback) {
      oldWidget.playback.removeListener(_onPlaybackChanged);
      widget.playback.addListener(_onPlaybackChanged);
    }
    _capture();
  }

  @override
  void dispose() {
    widget.playback.removeListener(_onPlaybackChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final PlaybackUi ui = widget.playback.value;
    final EchoMotion motion = widget.motion;
    // 离开录音页或退出回放时保留挂载，让浮层滑出/淡出而不瞬移。
    final bool show = widget.showOnPage && ui.active;
    return AnimatedPositioned(
      left: 0,
      right: 0,
      bottom: widget.bottom,
      duration: motion.reduceMotion ? Duration.zero : motion.base,
      curve: motion.geometryCurve,
      child: SafeArea(
        top: false,
        child: Center(
          child: IgnorePointer(
            ignoring: !show,
            child: ExcludeSemantics(
              excluding: !show,
              child: AnimatedSlide(
                offset: show || motion.reduceMotion
                    ? Offset.zero
                    : const Offset(0, 0.18),
                duration: motion.base,
                curve: motion.geometryCurve,
                child: AnimatedOpacity(
                  opacity: show ? 1 : 0,
                  duration: motion.fade,
                  curve: motion.fadeCurve,
                  child: PlaybackSpeedCapsule(
                    speed: ui.speed,
                    onSpeedSelected: (double value) =>
                        unawaited(widget.playback.setSpeed(value)),
                    onExit: () => unawaited(widget.playback.exit()),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 左滑结束保存时的展示区退出遮罩。
class TranscriptExitMask extends StatelessWidget {
  const TranscriptExitMask({
    super.key,
    required this.progress,
    required this.child,
  });

  final double progress;
  final Widget child;

  static const Key maskKey = Key('transcript-exit-mask');

  @override
  Widget build(BuildContext context) {
    final double p = progress.clamp(0.0, 1.0);
    return ShaderMask(
      key: maskKey,
      blendMode: BlendMode.dstIn,
      shaderCallback: (Rect bounds) => _maskShader(p).createShader(bounds),
      child: child,
    );
  }

  static const Color _clear = Color(0x00000000);
  static const Color _solid = Color(0xFF000000);

  /// 从顶到下的 alpha 带：顶部透明（隐藏），底部不透明（保留）。
  static LinearGradient _maskShader(double p) {
    if (p <= 0) {
      return const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[_solid, _solid],
      );
    }
    if (p >= 1) {
      return const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[_clear, _clear],
      );
    }
    const double band = 0.22;
    final double edge = p * (1 + band) - band / 2;
    final double top = (edge - band / 2).clamp(0.0, 1.0);
    final double bottom = (edge + band / 2).clamp(0.0, 1.0);
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: const <Color>[_clear, _clear, _solid, _solid],
      stops: <double>[0, top, bottom, 1],
    );
  }
}
