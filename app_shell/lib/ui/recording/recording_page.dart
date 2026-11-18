import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import '../reading/transcript_reader.dart';
import '../settings/llm_settings.dart';
import 'amplitude_strip.dart';
import 'recording_admin.dart';
import 'recording_action_shape.dart';
import 'session_list.dart';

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
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _slide =
      AnimationController.unbounded(vsync: this)..addListener(_rebuildSlide);
  double _dragStart = 0;
  double _dragOffset = 0;
  double _trackWidth = 0;
  double _dragOrigin = 0;
  double _gestureTravel = 0;
  bool _confirming = false;
  bool _dragEnabled = false;
  bool _exporting = false;
  int _destination = 1;
  final Set<int> _visiblePages = <int>{1};
  String? _shownNotice;

  EchoAppController get _app => widget.app;

  RecordingAdmin? get _admin => _app is RecordingAdmin ? _app as RecordingAdmin : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
      _shownNotice = null;
      unawaited(_initialize());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (EchoMotion.of(context).reduceMotion && _slide.isAnimating) {
      _slide.stop();
      _slide.value = 0;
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
    if (mounted) setState(() {});
  }

  void _rebuildSlide() {
    if (mounted) setState(() => _dragOffset = math.max(0, _slide.value));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _app.removeListener(_changed);
    _slide.dispose();
    super.dispose();
  }

  bool get _recordPageActive => _destination == 1 && _visiblePages.contains(1);

  bool get _listPageActive => _destination == 0 && _visiblePages.contains(0);

  Future<void> _importModel() async {
    final RecordingAdmin? admin = _admin;
    if (_confirming || (admin != null && (!admin.canImportModel || admin.modelBusy))) {
      return;
    }
    setState(() => _confirming = true);
    try {
      final bool? confirmed = await showEchoDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: const Text('导入本地模型'),
          content: const Text(
              '请选择包含 model.int8.onnx、tokens.txt、silero_vad.onnx、speaker.onnx 的模型目录。'
              'SenseVoiceSmall INT8 + Silero VAD + ERes2Net 全部在手机本地运行，不上传音频。'
              '将核验固定文件大小和 SHA-256；源目录不变。手动导入不代表发布者签名。'
              'SenseVoice 使用 FunASR Model License 1.1'
              '（https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE），'
              'Silero 使用 MIT，ERes2Net 使用 Apache-2.0；请遵守各模型许可。'
              '旧 X-ASR 包不能用于此路线。'),
          actions: <Widget>[
            EchoPress(
              child: TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
            ),
            EchoPress(
              child: FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认并选择目录'),
              ),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted) await _app.importModel();
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _retryModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin != null) {
      await admin.retryModel();
    } else {
      await _app.retryPlaceholder();
    }
  }

  Future<void> _rollbackModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin == null) return;
    final bool? confirmed = await showEchoDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('回滚模型'),
        content: const Text('回滚到上一个已通过哈希校验的本地权重；当前模型目录会被替换。'),
        actions: <Widget>[
          EchoPress(child: TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消'))),
          EchoPress(child: FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('回滚'))),
        ],
      ),
    );
    if (confirmed == true) await admin.rollbackModel();
  }

  Future<void> _deleteModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin == null) return;
    final bool? confirmed = await showEchoDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('删除本地模型'),
        content: const Text('只删除应用私有目录中的导入权重，不删除系统文件。删除后只能仅录音，直到重新导入。'),
        actions: <Widget>[
          EchoPress(child: TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消'))),
          EchoPress(child: FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('删除'))),
        ],
      ),
    );
    if (confirmed == true) await admin.deleteModel();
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
    _dragStart = details.globalPosition.dx;
    _dragOrigin = _dragOffset;
    _gestureTravel = 0;
    _dragEnabled = enabled;
  }

  void _dragUpdate(DragUpdateDetails details) {
    if (!_dragEnabled) return;
    _gestureTravel = _dragStart - details.globalPosition.dx;
    _slide.value = (_dragOrigin + _gestureTravel).clamp(0, _trackWidth);
  }

  void _dragEnd(DragEndDetails details, bool canStop) {
    final double threshold = math.min(96, _trackWidth * 0.4);
    final bool commit = _dragEnabled && canStop && _gestureTravel >= threshold;
    _dragEnabled = false;
    if (commit) unawaited(_app.endSessionBySwipe());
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
    final bool canStop = admin?.canStopRecording ?? state.canStop;
    final bool recovery = admin?.recoveryRequired ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        EchoPress(
          child: OutlinedButton.icon(
            key: const Key('recording-stop-button'),
            onPressed: canStop ? _app.stopRecording : null,
            icon: const Icon(Icons.stop_rounded),
            label: Text(recovery ? '录音待恢复' : failedToSave ? '重试保存' : '结束并保存'),
          ),
        ),
        _errorPanel(state),
      ],
    );
  }

  bool get _showSessionActions {
    final RecordingUiState state = _app.recording;
    if (state.sessionId != null) return true;
    return state.state != SessionState.idle || state.failure != null;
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

  Widget _listPage(SessionRecord? current, RecordingUiState state) {
    final RecordingAdmin? admin = _admin;
    final TextTheme text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (current != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('当前会话', style: text.titleMedium),
                const SizedBox(height: 6),
                Text('${_statusLabel(state.state)} · ${_duration(state.elapsedMs)}',
                    style: text.titleLarge),
                const SizedBox(height: 4),
                Text(
                  '${(_admin?.onlyRecording ?? false) ? '仅录音' : '录音与本地转写'} · 音频保存在此设备',
                  style: text.bodyMedium,
                ),
              ],
            ),
          ),
        Expanded(
          child: admin == null
              ? _readingPage(
                  key: const PageStorageKey<String>('recording-list-scroll'),
                  children: <Widget>[
                    Text('录音列表', style: text.headlineLarge),
                    const SizedBox(height: 12),
                    Text('会话目录尚不可用。', style: text.bodyLarge),
                  ],
                )
              : SessionListPanel(
                  app: _app,
                  admin: admin,
                  active: _listPageActive,
                ),
        ),
      ],
    );
  }

  Widget _modelSection(RecordingAdmin? admin) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final bool busy = admin?.modelBusy ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('本地转写模型', style: text.titleMedium),
        const SizedBox(height: 8),
        Text(
          admin?.modelMessage ?? '模型状态由原生层提供。',
          key: const Key('recording-model-status'),
          style: text.bodyLarge?.copyWith(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            EchoPress(
              child: OutlinedButton.icon(
                key: const Key('model-import'),
                onPressed: !_confirming && (admin?.canImportModel ?? false) ? _importModel : null,
                icon: const Icon(Icons.folder_open),
                label: const Text('导入本地模型'),
              ),
            ),
            EchoPress(
              child: TextButton.icon(
                key: const Key('model-refresh'),
                onPressed: !_confirming && !busy && admin != null ? admin.refreshModel : null,
                icon: const Icon(Icons.refresh),
                label: const Text('刷新模型状态'),
              ),
            ),
            EchoPress(
              child: TextButton.icon(
                key: const Key('model-retry'),
                onPressed: !_confirming && !busy && admin != null ? _retryModel : null,
                icon: const Icon(Icons.restart_alt),
                label: const Text('重试模型准备'),
              ),
            ),
            EchoPress(
              child: TextButton.icon(
                key: const Key('model-rollback'),
                onPressed: !_confirming && !busy && admin != null ? _rollbackModel : null,
                icon: const Icon(Icons.undo),
                label: const Text('回滚模型'),
              ),
            ),
            EchoPress(
              child: TextButton.icon(
                key: const Key('model-delete'),
                onPressed: !_confirming && !busy && admin != null ? _deleteModel : null,
                icon: const Icon(Icons.delete_outline),
                label: const Text('删除本地模型'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        EchoPress(
          child: OutlinedButton.icon(
            key: const Key('recording-permission-settings'),
            onPressed: busy || admin == null ? null : admin.openPermissionSettings,
            icon: const Icon(Icons.mic_outlined),
            label: const Text('管理系统麦克风权限'),
          ),
        ),
      ],
    );
  }

  Widget _exportSection() {
    final TextTheme text = Theme.of(context).textTheme;
    final String? sessionId = _app.selectedSessionId;
    final RecordingAdmin? admin = _admin;
    final AppFailure? failure = admin?.exportFailure;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('导出', style: text.titleMedium),
        const SizedBox(height: 8),
        Text(
          sessionId == null ? '选择一条会话后可导出文字、JSON 或音频。' : '当前会话：$sessionId',
          style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final (ExportFormat format, String label, String key) entry in const <(ExportFormat, String, String)>[
              (ExportFormat.markdown, 'Markdown', 'export-markdown'),
              (ExportFormat.json, 'JSON', 'export-json'),
              (ExportFormat.audio, '音频 M4A', 'export-audio'),
            ])
              EchoPress(
                child: OutlinedButton(
                  key: Key(entry.$3),
                  onPressed: sessionId == null || _exporting ? null : () => _export(entry.$1),
                  child: Text(entry.$2),
                ),
              ),
          ],
        ),
        if (failure != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            failure.message,
            key: const Key('export-error'),
            style: text.bodyMedium?.copyWith(color: colors.error),
          ),
          if (admin?.exportReencodePending ?? false) ...<Widget>[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: EchoPress(
                child: FilledButton.tonalIcon(
                  key: const Key('export-reencode'),
                  onPressed: () => admin?.retryExportWithReencode(),
                  icon: const Icon(Icons.graphic_eq),
                  label: const Text('重新编码并导出'),
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: admin?.clearExportFailure,
                child: const Text('取消'),
              ),
            ),
          ],
        ],
      ],
    );
  }

  Future<void> _export(ExportFormat format) async {
    final String? sessionId = _app.selectedSessionId;
    final RecordingAdmin? admin = _admin;
    if (sessionId == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      await _app.exportSession(sessionId: sessionId, format: format);
      if (!mounted || admin == null) return;
      final AppFailure? failure = admin.exportFailure;
      if (failure != null && admin.exportReencodePending) {
        final bool? confirmed = await showEchoDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('需要重新编码'),
            content: const Text('源音频与 M4A 目标不兼容。重新编码会生成新的音频文件，不修改原始录音。'),
            actions: <Widget>[
              EchoPress(child: TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消'))),
              EchoPress(
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: const Text('重新编码并导出'),
                ),
              ),
            ],
          ),
        );
        if (confirmed == true) {
          await admin.retryExportWithReencode();
        } else {
          admin.clearExportFailure();
        }
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Widget _diagnosticsSection() {
    final TextTheme text = Theme.of(context).textTheme;
    final DiagnosticsUiState diagnostics = _app.diagnostics;
    final RecordingAdmin? admin = _admin;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('诊断', style: text.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            EchoPress(
              child: OutlinedButton.icon(
                key: const Key('refresh-diagnostics'),
                onPressed: _app.refreshDiagnostics,
                icon: const Icon(Icons.monitor_heart_outlined),
                label: const Text('刷新诊断'),
              ),
            ),
            EchoPress(
              child: TextButton(
                key: const Key('copy-diagnostics-markdown'),
                onPressed: admin == null ? null : () => admin.copyDiagnostics(json: false),
                child: const Text('复制摘要'),
              ),
            ),
            EchoPress(
              child: TextButton(
                key: const Key('copy-diagnostics-json'),
                onPressed: admin == null ? null : () => admin.copyDiagnostics(json: true),
                child: const Text('复制 JSON'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (diagnostics.entries.isEmpty)
          Text('尚未采集诊断。', style: text.bodyMedium)
        else
          for (final String entry in diagnostics.entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(entry, style: text.bodySmall),
            ),
        if (diagnostics.queueRows.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Text('队列', style: text.labelLarge),
          for (final QueueRow row in diagnostics.queueRows)
            Text(
              '${row.name}：容量 ${row.capacity} · 深度 ${row.depth} · '
              '峰值 ${row.highWatermark} · 最旧 ${row.oldestAgeMs} ms',
              style: text.bodySmall,
            ),
        ],
        if (diagnostics.gapRanges.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Text('缺口与损失', style: text.labelLarge),
          for (final String range in diagnostics.gapRanges)
            Text(range, style: text.bodySmall),
        ],
      ],
    );
  }

  Widget _settingsPage() {
    final RecordingAdmin? admin = _admin;
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      key: const PageStorageKey<String>('recording-settings-scroll'),
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('设置', style: text.headlineLarge),
          const SizedBox(height: 24),
          _modelSection(admin),
          const SizedBox(height: 28),
          Text('分层 AI（BYOK）', style: text.titleMedium),
          const SizedBox(height: 8),
          if (admin == null)
            Text('设置实例尚未装配。', style: text.bodyMedium)
          else
            // LlmSettingsPanel 自带 ListView；嵌入页面滚动时必须给出有限高度。
            SizedBox(
              height: 640,
              child: LlmSettingsPanel(settings: admin.llmSettings),
            ),
          const SizedBox(height: 28),
          Text('隐私', style: text.titleMedium),
          const SizedBox(height: 8),
          Text(
            '录音、转写与默认阅读结果保存在本机。只有显式启用 BYOK 并同意主机后，'
            '才会把文字发送到你配置的 HTTPS 端点；音频不会发送。'
            'API Key 保存在系统安全存储，不写入导出、列表或诊断。',
            style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 28),
          _exportSection(),
          const SizedBox(height: 28),
          _diagnosticsSection(),
        ],
      ),
    );
  }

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
    final RecordingUiState state = _app.recording;
    final RecordingAdmin? admin = _admin;
    final bool canStart = admin?.canStartRecording ?? state.canStart;
    final bool canPause = admin?.canPauseRecording ?? state.canPause;
    final bool canResume = admin?.canResumeRecording ?? state.canResume;
    final bool canStop = admin?.canStopRecording ?? state.canStop;
    final bool busy = admin?.modelBusy ?? state.isDispatching;
    final bool canMain = !_confirming && (canStart || canPause || canResume);
    final bool hasSession = state.sessionId != null;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    final EchoMotion motion = EchoMotion.of(context);
    final double phase =
        state.state == SessionState.recording ? 1 : state.state == SessionState.paused ? 2 : 0;
    final bool modelReady = admin?.modelReady ?? false;
    final String startLabel = modelReady ? '开始录音与转写' : '开始仅录音';
    final String actionLabel = state.state == SessionState.recording
        ? '暂停录音；向左拖动结束并保存'
        : state.state == SessionState.paused
            ? '继续录音；向左拖动结束并保存'
            : startLabel;
    final String hint = canStop
        ? '向左拖动按钮，结束并保存'
        : state.state == SessionState.idle
            ? '点击按钮$startLabel'
            : busy
                ? '正在确认录音状态…'
                : '请先处理上方提示';

    final Widget reading = KeyedSubtree(
      key: const PageStorageKey<String>('recording-transcript-scroll'),
      child: TranscriptReader(
        controller: _app,
        active: _recordPageActive,
      ),
    );

    final List<Widget> pages = <Widget>[
      _listPage(
        hasSession
            ? SessionRecord(
                id: state.sessionId!,
                placeholderTitle: state.sessionTitle ?? _duration(state.elapsedMs),
                createdAtUtcMs: DateTime.now().millisecondsSinceEpoch,
                state: state.state,
                durationMs: state.elapsedMs,
              )
            : null,
        state,
      ),
      reading,
      _settingsPage(),
    ];

    return Scaffold(
      body: SafeArea(
        child: Column(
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
                            child: EchoPress(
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
                            right: _dragOffset.clamp(0, _trackWidth),
                            child: GestureDetector(
                              key: const Key('recording-drag-button'),
                              dragStartBehavior: DragStartBehavior.down,
                              behavior: HitTestBehavior.opaque,
                              onHorizontalDragStart: (DragStartDetails details) =>
                                  _dragStartGesture(details, canStop),
                              onHorizontalDragUpdate: _dragUpdate,
                              onHorizontalDragCancel: () {
                                _dragEnabled = false;
                                _animateBack(0);
                              },
                              onHorizontalDragEnd: (DragEndDetails details) =>
                                  _dragEnd(details, canStop),
                              child: Semantics(
                                key: const Key('recording-main-semantics'),
                                excludeSemantics: true,
                                onTap: canMain ? _mainAction : null,
                                button: true,
                                enabled: canMain,
                                focusable: true,
                                label: actionLabel,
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
                                        onPressed: canMain ? _mainAction : null,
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
                    child: _changingText(_statusLabel(state.state),
                        key: const Key('recording-status'), style: text.bodyMedium),
                  ),
                  Text(_duration(state.elapsedMs),
                      key: const Key('recording-duration'),
                      style: text.bodyMedium?.copyWith(
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()])),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _changingText(hint,
                    style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant)),
              ),
            ),
            if (_destination == 1 && _showSessionActions)
              ConstrainedBox(
                constraints:
                    BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.32),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                  child: _sessionActions(state),
                ),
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
                    onDestinationSelected: (int value) => setState(() {
                      if (motion.reduceMotion) _visiblePages.clear();
                      _visiblePages.add(value);
                      _destination = value;
                    }),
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