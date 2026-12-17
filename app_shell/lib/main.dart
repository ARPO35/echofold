import 'dart:async';

import 'package:flutter/material.dart';

import 'app/app_contract.dart';
import 'playback/playback_controller.dart' show PlaybackUi;
import 'ui/diagnostics/debug_log.dart';
import 'ui/diagnostics/debug_log_overlay.dart';
import 'ui/recording/app_composition.dart';
import 'ui/recording/recording_app_controller.dart';
import 'ui/recording/recording_page.dart';
import 'ui/theme/echo_theme.dart';

void main() {
  runApp(const EchoFoldApp());
}

/// 应用根：数据库、转写投影、分层处理器、播放/导出、设置与录音控制器只创建一次。
class EchoFoldApp extends StatefulWidget {
  const EchoFoldApp({super.key, this.controller});

  /// 测试注入的已装配控制器；为空时构造生产组合，并由本 widget 负责关闭。
  final EchoAppController? controller;

  @override
  State<EchoFoldApp> createState() => _EchoFoldAppState();
}

class _EchoFoldAppState extends State<EchoFoldApp> with WidgetsBindingObserver {
  late final EchoAppController _controller = widget.controller ?? buildProductionAppController();
  late final bool _ownsController = widget.controller == null;

  /// 仅在真实组合上存在的可监听引用；测试注入的普通契约实现可为空。
  RecordingAppController? _production;
  String? _lastRecordingState;
  String? _lastPlaybackSignature;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final EchoAppController controller = _controller;
    if (controller is RecordingAppController) {
      _production = controller;
      _lastRecordingState = controller.recording.state.name;
      controller.recordingLive.addListener(_onRecordingChanged);
      final playback = controller.playback;
      if (playback != null) {
        _lastPlaybackSignature = _playbackSignature(playback.value);
        playback.addListener(_onPlaybackChanged);
      }
      unawaited(controller.initialize());
    }
    // 日志默认关闭，此处只在用户已开启时可见；不携带任何路径或会话标识。
    DebugLog.instance.write(DebugLogCategory.app, DebugLogLevel.info, 'app.start');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    DebugLog.instance.write(DebugLogCategory.app, DebugLogLevel.info, 'app.lifecycle=${state.name}');
  }

  /// 只记录录音状态变化，不逐帧记录波形或时长。
  void _onRecordingChanged() {
    final RecordingAppController? production = _production;
    if (production == null) return;
    final String state = production.recording.state.name;
    if (state == _lastRecordingState) return;
    _lastRecordingState = state;
    DebugLog.instance.write(DebugLogCategory.recording, DebugLogLevel.info, 'recording.state=$state');
  }

  /// 只在阶段/播放标志变化时记录；位置更新不产生日志，避免高频刷屏。
  void _onPlaybackChanged() {
    final playback = _production?.playback;
    if (playback == null) return;
    final String signature = _playbackSignature(playback.value);
    if (signature == _lastPlaybackSignature) return;
    _lastPlaybackSignature = signature;
    DebugLog.instance.write(DebugLogCategory.playback, DebugLogLevel.info, 'playback.state=$signature');
  }

  String _playbackSignature(PlaybackUi value) =>
      '${value.phase.name}/${value.playing ? 'playing' : 'idle'}';

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final RecordingAppController? production = _production;
    if (production != null) {
      production.recordingLive.removeListener(_onRecordingChanged);
      production.playback?.removeListener(_onPlaybackChanged);
    }
    // 关闭只能异步进行；控制器先标记自身已释放，不会再向上冒泡通知。
    if (_ownsController) unawaited(_controller.disposeController());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'EchoFold',
        theme: EchoTheme.dark,
        // builder 包住 Navigator：日志浮层覆盖所有路由，而不是只覆盖首页。
        builder: (BuildContext context, Widget? child) =>
            DebugLogOverlay(child: child ?? const SizedBox.shrink()),
        home: RecordingPage(app: _controller),
      );
}
