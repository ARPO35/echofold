import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../../playback/playback_controller.dart';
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

/// 读屏自定义动作标签；与左滑共用同一结束业务命令，不做第二套逻辑。
const CustomSemanticsAction _endAndSaveAction =
    CustomSemanticsAction(label: '结束并保存');

/// 录音壳：顶部唯一开始/暂停/继续与左滑结束，中部阅读页、列表页和设置页保活。
///
/// 页面只持有 [EchoAppController]；数据库、录音控制器、处理器与阅读控制器由
/// `EchoFoldApp` 生命周期持有，重建页面或切页不会重连、暂停或重新排队。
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

  /// 阅读区选段（常用）胶囊是否可见；由阅读组件帧末真实可见性回调驱动，
  /// 播放倍速胶囊据此上移或落回同一底线。
  bool _commonCapsuleVisible = false;
  late final ValueNotifier<RecordingUiState> _fallbackRecording;
  AppSettings? _fallbackSettings;

  EchoAppController get _app => widget.app;

  RecordingAdmin? get _admin => _app is RecordingAdmin ? _app as RecordingAdmin : null;

  /// 播放回调只在播放模式（已装配控制器）下触发；缺失即编程错误。
  PlaybackController get _playbackNow =>
      _admin?.playback ?? (throw StateError('播放控制器未装配'));

  /// 设置与性能叠图共用同一实例；生产由组装层持有，缺少时退回内存默认值。
  AppSettings get _appSettings =>
      _admin?.appSettings ?? (_fallbackSettings ??= AppSettings(null));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fallbackRecording = ValueNotifier<RecordingUiState>(_app.recording);
    _app.addListener(_changed);
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    final RecordingAdmin? admin = _admin;
    if (admin == null) return;
    await admin.initialize();
  }

  @override
  void didUpdateWidget(covariant RecordingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.app != widget.app) {
      oldWidget.app.removeListener(_changed);
      widget.app.addListener(_changed);
      _fallbackRecording.value = widget.app.recording;
      _shownNotice = null;
      unawaited(_initialize());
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
      final RecordingAdmin? admin = _admin;
      if (admin != null) {
        unawaited(admin.initialize());
        unawaited(admin.refreshModel());
      }
    }
  }

  void _changed() {
    final RecordingAdmin? admin = _admin;
    if (admin?.notice == null) _shownNotice = null;
    // 非 Admin 控制器没有细粒度录音流，仍用全局监听兜底；Admin 的高频
    // elapsed/amplitudes 只走 recordingLive，不会到这里。
    _fallbackRecording.value = _app.recording;
    if (mounted) setState(() {});
  }

  /// 录音页头部唯一数据源：优先 [RecordingAdmin.recordingLive]，其余控制器兜底。
  ValueListenable<RecordingUiState> get _recordingSource =>
      _admin?.recordingLive ?? _fallbackRecording;

  void _rebuildSlide() {
    if (mounted) setState(() => _dragOffset = math.max(0, _slide.value));
  }

  void _rebuildExit() {
    if (mounted) setState(() {});
  }

  /// 展示区退出进度：0 完全可见，1 完全隐藏；由拖动与提交动画共同归一化。
  double get _exitProgress => _exitFade.value;

  /// 让退出遮罩平滑推进；减少动态效果时直接落位。
  Future<void> _animateExitTo(double target, EchoMotion motion) async {
    if (!mounted) return;
    if (motion.reduceMotion) {
      _exitFade.value = target;
      return;
    }
    try {
      await _exitFade
          .animateTo(target, duration: motion.base, curve: motion.fadeCurve)
          .orCancel;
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
  ///
  /// 保存事务可能很快清空内容，因此不能与遮罩并行；减少动态效果时直接落位。
  /// 保存失败时从全隐位置完整恢复展示区；成功时内容已清空，遮罩直接复位。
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
    final bool failed = state.state != SessionState.idle ||
        (_admin?.recoveryRequired ?? false);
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
    _app.removeListener(_changed);
    _fallbackRecording.dispose();
    _slide.dispose();
    _exitFade.dispose();
    _fallbackSettings?.dispose();
    super.dispose();
  }

  bool get _recordPageActive => _destination == 1 && _visiblePages.contains(1);

  bool get _listPageActive => _destination == 0 && _visiblePages.contains(0);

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
  ///
  /// 控制器后台自动选中（录音开始/标题刷新）不会调用这里，因此不会自行导航。
  void _openSessionFromList(String sessionId) {
    if (!mounted || _app.selectedSessionId != sessionId) return;
    if (_destination == 1) return;
    _selectDestination(1);
  }

  Future<void> _start() async {
    final RecordingAdmin? admin = _admin;
    if (_confirming || (admin != null && !admin.canStartRecording)) return;
    if (admin == null || admin.modelReady) {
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
    final RecordingAdmin? admin = _admin;
    final bool canStart = admin?.canStartRecording ?? _app.recording.canStart;
    if (canStart) return _start();
    final bool canPause = admin?.canPauseRecording ?? _app.recording.canPause;
    final bool canResume = admin?.canResumeRecording ?? _app.recording.canResume;
    if (canPause || canResume) await _app.toggleRecording();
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
    _exitFade.value =
        _trackWidth <= 0 ? 0 : (_slide.value / _trackWidth).clamp(0.0, 1.0);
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
        SessionState.recording =>
          (_admin?.onlyRecording ?? false) ? '正在录音' : '正在录音与转写',
        SessionState.paused => '已暂停',
        SessionState.stopping => '正在保存',
        SessionState.lowStoragePaused => '存储不足，录音已暂停',
        SessionState.failed => '录音未能保存',
      };

  String _duration(int milliseconds) {
    final int seconds = milliseconds ~/ 1000;
    final String hours = (seconds ~/ 3600).toString().padLeft(2, '0');
    final String minutes = (seconds ~/ 60 % 60).toString().padLeft(2, '0');
    final String remainder = (seconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$remainder';
  }

  /// 底部悬浮倍速胶囊：只列真实档位，不占位；播放模式外不显示。
  Widget _playbackSpeedCapsule(PlaybackController playback, double speed) {
    return PlaybackSpeedCapsule(
      speed: speed,
      onSpeedSelected: (double value) => unawaited(playback.setSpeed(value)),
      onExit: () => unawaited(playback.exit()),
    );
  }

  /// 从转写胶囊“播放”：从该段真实音频区间进入独立播放模式。
  Future<void> _playTranscriptSegment(SegmentView segment) async {
    final PlaybackController? playback = _admin?.playback;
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
    final PlaybackController? playback = _admin?.playback;
    Widget build({int? positionMs}) => KeyedSubtree(
          key: const PageStorageKey<String>('recording-transcript-scroll'),
          child: TranscriptReader(
            controller: _app,
            active: _recordPageActive,
            playbackPositionMs: positionMs,
            onCapsuleVisibilityChanged: _onCommonCapsuleVisibilityChanged,
            onPlaySegment: playback == null
                ? null
                : (SegmentView segment) =>
                    unawaited(_playTranscriptSegment(segment)),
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
    final RecordingAdmin? admin = _admin;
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
                  Text(failure.message,
                      key: const Key('recording-error'),
                      style: TextStyle(color: colors.onErrorContainer)),
                if (admin?.permanentlyDenied ?? false)
                  EchoPress(
                    child: TextButton.icon(
                      onPressed: (admin?.modelBusy ?? false) ? null : admin!.openPermissionSettings,
                      icon: const Icon(Icons.settings),
                      label: const Text('打开系统设置'),
                    ),
                  ),
                if (admin != null && !admin.connected)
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
    final RecordingAdmin? admin = _admin;
    final bool failedToSave = state.state == SessionState.failed && state.sessionId != null;
    final bool recovery = admin?.recoveryRequired ?? false;
    final bool canStop = admin?.canStopRecording ?? state.canStop;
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
    final RecordingAdmin? admin = _admin;
    final bool failedToSave = state.state == SessionState.failed && state.sessionId != null;
    final bool recovery = admin?.recoveryRequired ?? false;
    return failedToSave ||
        recovery ||
        state.failure != null ||
        state.storageWarning != null;
  }

  Widget _readingPage({required Key key, required List<Widget> children}) =>
      EchoPress(
        scale: 0.996,
        borderRadius: BorderRadius.circular(24),
        child: SingleChildScrollView(
          key: key,
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      );

  Widget _listPage() {
    final RecordingAdmin? admin = _admin;
    final TextTheme text = Theme.of(context).textTheme;
    if (admin == null) {
      return _readingPage(
        key: const PageStorageKey<String>('recording-list-scroll'),
        children: <Widget>[
          Text('会话目录尚不可用。', style: text.bodyLarge),
        ],
      );
    }
    // 列表标题、说明与「当前会话」摘要由列表自身负责，壳层不再重复状态/时间。
    return SessionListPanel(
      app: _app,
      admin: admin,
      active: _listPageActive,
      onOpenSession: _openSessionFromList,
    );
  }

  Widget _settingsPage() =>
      SettingsSurface(app: _app, admin: _admin, settings: _appSettings);

  void _maybeShowNotice() {
    final RecordingAdmin? admin = _admin;
    final String? notice = admin?.notice;
    if (notice == null || notice == _shownNotice) return;
    _shownNotice = notice;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(notice)));
      unawaited(admin?.clearNotice());
    });
  }

  @override
  Widget build(BuildContext context) {
    _maybeShowNotice();
    final ColorScheme colors = Theme.of(context).colorScheme;
    final EchoMotion motion = EchoMotion.of(context);

    final Widget reading = TranscriptExitMask(
      progress: _exitProgress,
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
            if (_destination == 1)
              ListenableBuilder(
                listenable: Listenable.merge(<Listenable>[
                  _recordingSource,
                  if (_admin?.playback != null) _admin!.playback!,
                ]),
                builder: (BuildContext context, Widget? _) {
                  final RecordingUiState state = _recordingSource.value;
                  final RecordingAdmin? admin = _admin;
                  final PlaybackController? playbackController = admin?.playback;
                  final PlaybackUi playback =
                      playbackController?.value ?? const PlaybackUi.idle();
                  final bool playbackMode = playback.active;
                  final bool canStart = admin?.canStartRecording ?? state.canStart;
                  final bool canPause = admin?.canPauseRecording ?? state.canPause;
                  final bool canResume = admin?.canResumeRecording ?? state.canResume;
                  final bool canStop = admin?.canStopRecording ?? state.canStop;
                  final bool busy = admin?.modelBusy ?? state.isDispatching;
                  final bool canMain = !_exiting &&
                      (playbackMode
                          ? (!playback.busy && playback.canPlay)
                          : (!_confirming && (canStart || canPause || canResume)));
                  // 只有正常录音（录制/暂停/存储不足暂停）允许结束时才暴露
                  // 真实可执行的自定义语义动作；失败重试保存仍走可见按钮。
                  final bool canEnd = !_exiting && !playbackMode && canStop && state.canStop;
                  final TextTheme text = Theme.of(context).textTheme;
                  final double phase = playbackMode
                      ? (playback.playing ? 1 : 2)
                      : state.state == SessionState.recording
                          ? 1
                          : state.state == SessionState.paused
                              ? 2
                              : 0;
                  final bool modelReady = admin?.modelReady ?? false;
                  final String startLabel = modelReady ? '开始录音与转写' : '开始仅录音';
                  final String actionLabel = _exiting
                      ? '正在保存'
                      : playbackMode
                          ? (playback.playing ? '暂停回放' : '继续回放')
                          : state.state == SessionState.recording
                              ? '暂停录音；向左拖动结束并保存'
                              : state.state == SessionState.paused
                                  ? '继续录音；向左拖动结束并保存'
                                  : startLabel;
                  final String hint = playbackMode
                      ? (playback.failure?.message ?? '')
                      : canStop
                          ? ''
                          : state.state == SessionState.idle
                              ? '点击按钮$startLabel'
                              : busy
                                  ? '正在确认录音状态…'
                                  : '请先处理上方提示';
                  final VoidCallback? mainTap = playbackMode
                      ? (canMain
                          ? () => unawaited(playbackController!.togglePlayPause())
                          : null)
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
                    return SizedBox(
                      height: buttonSize,
                      child: Stack(
                        alignment: Alignment.center,
                        children: <Widget>[
                          Positioned(
                            left: 8,
                            right: buttonSize + 12,
                            child: playbackMode
                                ? Stack(
                                    fit: StackFit.passthrough,
                                    children: <Widget>[
                                      PlaybackWaveform(
                                        key: ValueKey<String>(
                                            'playback-waveform-${playback.sessionId}'),
                                        amplitudes: playback.amplitudes,
                                        positionMs: playback.positionMs,
                                        durationMs: playback.durationMs,
                                        active: playback.active,
                                        playing: playback.playing,
                                        height: 48,
                                        scratchEnabled: playback.scratchAvailable,
                                        onScratchStart: () =>
                                            unawaited(_playbackNow.beginScratch()),
                                        onScratchRate: _playbackNow.updateScratchRate,
                                        onScratchDeltaMs:
                                            _playbackNow.updateScratchDisplacement,
                                        onScratchEnd: () =>
                                            unawaited(_playbackNow.endScratch()),
                                      ),
                                      // 只有当前视口没有任何真实包络时才提示；缓存里
                                      // 远处旧点或相邻块成功都不算“有波形”。绝不拿
                                      // 录音实时振幅冒充历史波形，也不阻塞播放。
                                      if (!playback.hasWaveformNear(
                                        playback.positionMs,
                                        PlaybackWaveform.defaultWindowMs ~/ 2 +
                                            200,
                                      ))
                                        Positioned.fill(
                                          child: IgnorePointer(
                                            child: Center(
                                              child: Text(
                                                playback.waveformMessage ??
                                                    (playback.waveformLoading
                                                        ? '正在加载波形…'
                                                        : '此处暂无波形'),
                                                key: const Key(
                                                    'playback-waveform-status'),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: text.bodySmall?.copyWith(
                                                    color:
                                                        colors.onSurfaceVariant),
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  )
                                : EchoPress(
                                    scale: 0.996,
                                    child: AmplitudeStrip(
                                      key: ValueKey<String?>(state.sessionId),
                                      amplitudes: state.amplitudes,
                                      frozen: state.waveformFrozen,
                                      height: 48,
                                    ),
                                  ),
                          ),
                          Positioned(
                            right: playbackMode ? 0.0 : _dragOffset.clamp(0, _trackWidth),
                            child: GestureDetector(
                              key: const Key('recording-drag-button'),
                              dragStartBehavior: DragStartBehavior.down,
                              behavior: HitTestBehavior.opaque,
                              onHorizontalDragStart: (DragStartDetails details) =>
                                  _dragStartGesture(details,
                                      !_exiting && !playbackMode && canStop),
                              onHorizontalDragUpdate: _dragUpdate,
                              onHorizontalDragCancel: () {
                                _dragEnabled = false;
                                _restoreExit();
                                _animateBack(0);
                              },
                              onHorizontalDragEnd: (DragEndDetails details) =>
                                  _dragEnd(details,
                                      !_exiting && !playbackMode && canStop),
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
                                        _endAndSaveAction: () =>
                                            unawaited(_beginExit()),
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
                        key: const Key('recording-status'), style: text.bodyMedium),
                  ),
                  Text(_duration(playbackMode ? playback.positionMs : state.elapsedMs),
                      key: const Key('recording-duration'),
                      style: text.bodyMedium?.copyWith(
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()])),
                ],
              ),
            ),
            if (hint.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _changingText(hint,
                      style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant)),
                ),
              ),
            if (!playbackMode && _hasSessionActions(state))
              ConstrainedBox(
                constraints:
                    BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.32),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                  child: _sessionActions(state),
                ),
              ),
                    ],
                  );
                },
              ),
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
                  if (_admin?.playback != null)
                    ValueListenableBuilder<PlaybackUi>(
                      valueListenable: _admin!.playback!,
                      builder: (BuildContext context, PlaybackUi playback, Widget? _) {
                        // 离开录音页或退出回放时保留挂载，让浮层滑出/淡出而不瞬移；
                        // 常用胶囊可见时整体抬到其上方，隐藏时缓动沉回同一底线。
                        final bool show = _destination == 1 && playback.active;
                        final double bottom =
                            FloatingCapsuleMetrics.speedCapsuleBottom(
                          commonCapsuleVisible: _commonCapsuleVisible,
                        );
                        return AnimatedPositioned(
                          left: 0,
                          right: 0,
                          bottom: bottom,
                          duration: motion.reduceMotion
                              ? Duration.zero
                              : motion.base,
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
                                      child: _playbackSpeedCapsule(
                                        _admin!.playback!,
                                        playback.speed,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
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

/// 左滑结束保存时的展示区退出遮罩。
///
/// [progress] 为手势/提交动画归一化的进度：0 完全可见，1 完全隐藏。遮罩用
/// [BlendMode.dstIn] 的 alpha 渐变从顶部向下推移，使上方文字、段背景与播放光标
/// 先消失、下方仍可见；始终保留子组件挂载，避免取消或失败恢复时重建阅读区。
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