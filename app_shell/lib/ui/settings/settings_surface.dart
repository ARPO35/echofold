/// 分层设置页：按模型、LLM 接口、文本矫正、回放与调试配置组织。
///
/// 只依赖应用动作契约与 [AppSettings]；分类页用 [IndexedStack] 保活，切层不丢未提交输入。
library;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../../playback/scratch_audio.dart' show ScratchConfig;
import '../diagnostics/debug_log.dart';
import '../diagnostics/frame_timing_monitor.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import '../recording/recording_admin.dart';
import 'app_settings.dart';
import 'llm_settings.dart';

enum _SettingsCategory { model, llm, correction, playback, debug }

/// 设置页宿主；由录音壳替换原设置子块。
class SettingsSurface extends StatefulWidget {
  const SettingsSurface({
    super.key,
    required this.app,
    required this.admin,
    required this.settings,
  });

  final EchoAppController app;
  final RecordingAdmin? admin;
  final AppSettings settings;

  @override
  State<SettingsSurface> createState() => _SettingsSurfaceState();
}

class _SettingsSurfaceState extends State<SettingsSurface> {
  static const List<(String, IconData, String, _SettingsCategory)> _categories = <(
    String,
    IconData,
    String,
    _SettingsCategory
  )>[
    ('settings-category-model', Icons.memory, '模型配置', _SettingsCategory.model),
    ('settings-category-llm', Icons.cloud_outlined, 'LLM 配置（API 参数）', _SettingsCategory.llm),
    ('settings-category-correction', Icons.text_fields, '文本矫正', _SettingsCategory.correction),
    ('settings-category-playback', Icons.graphic_eq, '回放', _SettingsCategory.playback),
    ('settings-category-debug', Icons.tune, '调试配置', _SettingsCategory.debug),
  ];

  static const Map<PerformanceMetric, String> _metricTitles = <PerformanceMetric, String>{
    PerformanceMetric.build: '构建耗时',
    PerformanceMetric.raster: '光栅耗时',
    PerformanceMetric.fps: '应用帧率',
    PerformanceMetric.cpu: 'CPU%',
    PerformanceMetric.gpu: 'GPU%',
  };

  _SettingsCategory? _category;
  bool _confirming = false;
  bool _exporting = false;

  RecordingAdmin? get _admin => widget.admin;

  void _open(_SettingsCategory category) => setState(() => _category = category);

  void _back() => setState(() => _category = null);

  Future<bool> _confirm({
    required String title,
    required String content,
    required String confirmLabel,
  }) async {
    final bool? confirmed = await showEchoDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(title),
        content: Text(content),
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
              child: Text(confirmLabel),
            ),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Widget _actionButton({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    bool outlined = false,
  }) {
    final Widget button = outlined
        ? OutlinedButton.icon(
            key: key,
            onPressed: onPressed,
            icon: Icon(icon),
            label: Text(label),
          )
        : TextButton.icon(
            key: key,
            onPressed: onPressed,
            icon: Icon(icon),
            label: Text(label),
          );
    return EchoPress(child: button);
  }

  Widget _textButton({
    required Key key,
    required String label,
    required VoidCallback? onPressed,
    bool outlined = false,
  }) {
    final Widget button = outlined
        ? OutlinedButton(key: key, onPressed: onPressed, child: Text(label))
        : TextButton(key: key, onPressed: onPressed, child: Text(label));
    return EchoPress(child: button);
  }

  Widget _scrubSlider({
    required String label,
    required String valueKey,
    required String sliderKey,
    required int value,
    required int max,
    required ValueChanged<int> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('$label：$value ms', key: Key(valueKey), style: Theme.of(context).textTheme.bodyLarge),
        Slider(
          key: Key(sliderKey),
          value: value.toDouble().clamp(0, max.toDouble()),
          min: 0,
          max: max.toDouble(),
          divisions: max ~/ 5,
          label: '$value ms',
          onChanged: (double v) => onChanged(v.round()),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> pages = <Widget>[
      _homePage(),
      _modelPage(),
      _llmPage(),
      _correctionPage(),
      _playbackPage(),
      _debugPage(),
    ];
    return PopScope(
      canPop: _category == null,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (!didPop && _category != null) _back();
      },
      child: IndexedStack(
        index: _category == null ? 0 : _category!.index + 1,
        children: pages,
      ),
    );
  }

  Widget _homePage() {
    final TextTheme text = Theme.of(context).textTheme;
    return SingleChildScrollView(
      key: const PageStorageKey<String>('settings-home-scroll'),
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('设置', style: text.headlineLarge),
          const SizedBox(height: 16),
          for (final (String key, IconData icon, String title, _SettingsCategory category) in _categories)
            _CategoryTile(
              key: Key(key),
              icon: icon,
              title: title,
              onTap: () => _open(category),
            ),
        ],
      ),
    );
  }

  Widget _subpage({required String title, required List<Widget> children}) {
    return SingleChildScrollView(
      key: PageStorageKey<String>('settings-$title-scroll'),
      padding: const EdgeInsets.fromLTRB(16, 12, 24, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              IconButton(
                key: const Key('settings-back'),
                tooltip: '返回设置',
                onPressed: _back,
                icon: const Icon(Icons.arrow_back),
              ),
              const SizedBox(width: 4),
              Expanded(child: Text(title, style: Theme.of(context).textTheme.titleLarge)),
            ],
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ],
      ),
    );
  }

  Widget _modelPage() {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final RecordingAdmin? admin = _admin;
    final bool busy = admin?.modelBusy ?? false;
    final bool idle = !_confirming && !busy && admin != null;
    final List<(Key, IconData, String, bool, VoidCallback?)> actions =
        <(Key, IconData, String, bool, VoidCallback?)>[
      (
        const Key('model-import'),
        Icons.folder_open,
        '导入本地模型',
        true,
        !_confirming && (admin?.canImportModel ?? false) ? _importModel : null,
      ),
      (const Key('model-refresh'), Icons.refresh, '刷新模型状态', false, idle ? admin.refreshModel : null),
      (const Key('model-retry'), Icons.restart_alt, '重试模型准备', false, idle ? _retryModel : null),
      (const Key('model-rollback'), Icons.undo, '回滚模型', false, idle ? _rollbackModel : null),
      (const Key('model-delete'), Icons.delete_outline, '删除本地模型', false, idle ? _deleteModel : null),
    ];
    return _subpage(
      title: '模型配置',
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
            for (final (Key key, IconData icon, String label, bool outlined, VoidCallback? onPressed)
                in actions)
              _actionButton(
                key: key,
                icon: icon,
                label: label,
                outlined: outlined,
                onPressed: onPressed,
              ),
          ],
        ),
        const SizedBox(height: 16),
        _actionButton(
          key: const Key('recording-permission-settings'),
          icon: Icons.mic_outlined,
          label: '管理系统麦克风权限',
          outlined: true,
          onPressed: busy || admin == null ? null : admin.openPermissionSettings,
        ),
      ],
    );
  }

  Widget _llmPanelPage(String title, LlmSettingsSection section, {List<Widget> tail = const <Widget>[]}) {
    final RecordingAdmin? admin = _admin;
    final ThemeData theme = Theme.of(context);
    return _subpage(
      title: title,
      children: <Widget>[
        if (admin == null)
          Text('设置实例尚未装配。', style: theme.textTheme.bodyMedium)
        else
          LlmSettingsPanel(settings: admin.llmSettings, section: section),
        ...tail,
      ],
    );
  }

  Widget _llmPage() {
    final ThemeData theme = Theme.of(context);
    return _llmPanelPage(
      'LLM 配置（API 参数）',
      LlmSettingsSection.connection,
      tail: <Widget>[
        const SizedBox(height: 8),
        Text(
          '录音、转写与阅读结果保存在本机。只有启用的 HTTPS 端点会收到文字，音频不会发送；'
          'API Key 保存在系统安全存储，不写入导出、列表或诊断。',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _correctionPage() => _llmPanelPage('文本矫正', LlmSettingsSection.correction);

  Widget _playbackPage() => _subpage(title: '回放', children: <Widget>[_scrubSection()]);

  Widget _debugPage() => _subpage(
        title: '调试配置',
        children: <Widget>[
          _debugLogSection(),
          const SizedBox(height: 24),
          _performanceSection(),
          const SizedBox(height: 24),
          _diagnosticsSection(),
          const SizedBox(height: 24),
          _exportSection(),
        ],
      );

  /// 拖动惯性/TapeStop 跟随运行时值：启动加载与调节都通过 [ValueListenable] 即时刷新。
  Widget _scrubSection() {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return ValueListenableBuilder<ScratchConfig>(
      valueListenable: widget.settings.scratchConfigListenable,
      builder: (BuildContext context, ScratchConfig config, Widget? _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('波形拖动与停播', style: text.titleMedium),
          const SizedBox(height: 4),
          Text(
            '拖动惯性决定松手后继续滑行的时长；TapeStop 只控制点击暂停/播放与松手回到播放时的减速效果。',
            style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          _scrubSlider(
            label: '拖动惯性',
            valueKey: 'scratch-drag-inertia-value',
            sliderKey: 'scratch-drag-inertia-slider',
            value: config.dragInertiaMs,
            max: AppSettings.maxDragInertiaMs,
            onChanged: widget.settings.setScratchDragInertiaMs,
          ),
          const SizedBox(height: 8),
          _scrubSlider(
            label: 'TapeStop',
            valueKey: 'scratch-tape-stop-value',
            sliderKey: 'scratch-tape-stop-slider',
            value: config.tapeStopMs,
            max: AppSettings.maxTapeStopMs,
            onChanged: widget.settings.setScratchTapeStopMs,
          ),
        ],
      ),
    );
  }

  /// 日志总开关、分类多选与各分类等级阈值；仅改变本地偏好，不上传。
  Widget _debugLogSection() {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.settings,
      builder: (BuildContext context, Widget? _) {
        final Set<DebugLogCategory> categories = widget.settings.debugLogCategories;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('日志', style: text.titleMedium),
            const SizedBox(height: 4),
            Text(
              '默认关闭。开启后只在选中分类内记录状态与等级，不采集正文、路径或凭据。',
              style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const Key('debug-log-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('调试日志'),
              subtitle: const Text('屏底浮层显示最近日志，点击可穿透'),
              value: widget.settings.debugLogEnabled,
              onChanged: widget.settings.setDebugLogEnabled,
            ),
            for (final DebugLogCategory category in DebugLogCategory.values)
              _debugLogCategory(category, categories, text),
          ],
        );
      },
    );
  }

  Widget _debugLogCategory(
    DebugLogCategory category,
    Set<DebugLogCategory> categories,
    TextTheme text,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        CheckboxListTile(
          key: Key('debug-log-category-${category.name}'),
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(category.label),
          value: categories.contains(category),
          onChanged: (bool? value) {
            if (value != null) widget.settings.setDebugLogCategory(category, value);
          },
        ),
        Padding(
          padding: const EdgeInsets.only(left: 8, bottom: 4),
          child: Row(
            children: <Widget>[
              Text('等级阈值', style: text.bodyMedium),
              const Spacer(),
              DropdownButton<DebugLogLevel>(
                key: Key('debug-log-level-${category.name}'),
                value: widget.settings.debugLogLevel(category),
                onChanged: (DebugLogLevel? level) {
                  if (level != null) widget.settings.setDebugLogLevel(category, level);
                },
                items: <DropdownMenuItem<DebugLogLevel>>[
                  for (final DebugLogLevel level in DebugLogLevel.values)
                    DropdownMenuItem<DebugLogLevel>(
                      value: level,
                      child: Text(level.label),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _performanceSection() {
    return ListenableBuilder(
      listenable: widget.settings,
      builder: (BuildContext context, Widget? _) {
        final Set<PerformanceMetric> metrics = widget.settings.performanceMetrics;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('性能', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            SwitchListTile(
              key: const Key('performance-monitoring-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('性能折线图'),
              value: widget.settings.performanceEnabled,
              onChanged: widget.settings.setPerformanceEnabled,
            ),
            SwitchListTile(
              key: const Key('performance-refresh-60hz-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('60Hz 连续刷新'),
              subtitle: const Text('每 16 ms 只重绘折线画布，平滑滚动时间窗口'),
              value: widget.settings.performanceRefresh60Hz,
              onChanged: widget.settings.setPerformanceRefresh60Hz,
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '时间窗口：${widget.settings.performanceWindowMs ~/ 1000} 秒',
                  key: const Key('performance-window-value'),
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                Slider(
                  key: const Key('performance-window-slider'),
                  value: (widget.settings.performanceWindowMs / 1000).clamp(1.0, 10.0),
                  min: 1,
                  max: 10,
                  divisions: 9,
                  label: '${widget.settings.performanceWindowMs ~/ 1000} 秒',
                  onChanged: (double seconds) =>
                      widget.settings.setPerformanceWindowMs((seconds * 1000).round()),
                ),
              ],
            ),
            for (final PerformanceMetric metric in PerformanceMetric.values)
              SwitchListTile(
                key: Key('performance-metric-${metric.name}'),
                contentPadding: EdgeInsets.zero,
                secondary: Icon(metric.icon),
                title: Text(_metricTitles[metric]!),
                value: metrics.contains(metric),
                onChanged: (bool value) => widget.settings.setPerformanceMetric(metric, value),
              ),
          ],
        );
      },
    );
  }

  Widget _diagnosticsSection() {
    final ThemeData theme = Theme.of(context);
    final TextTheme text = theme.textTheme;
    final DiagnosticsUiState diagnostics = widget.app.diagnostics;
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
            _actionButton(
              key: const Key('refresh-diagnostics'),
              icon: Icons.monitor_heart_outlined,
              label: '刷新诊断',
              outlined: true,
              onPressed: widget.app.refreshDiagnostics,
            ),
            _textButton(
              key: const Key('copy-diagnostics-markdown'),
              label: '复制摘要',
              onPressed: admin == null ? null : () => admin.copyDiagnostics(json: false),
            ),
            _textButton(
              key: const Key('copy-diagnostics-json'),
              label: '复制 JSON',
              onPressed: admin == null ? null : () => admin.copyDiagnostics(json: true),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (diagnostics.entries.isEmpty)
          Text('尚未采集诊断。', style: text.bodyMedium)
        else
          for (final String entry in diagnostics.entries)
            Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(entry, style: text.bodySmall)),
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
          for (final String range in diagnostics.gapRanges) Text(range, style: text.bodySmall),
        ],
      ],
    );
  }

  Widget _exportSection() {
    final ThemeData theme = Theme.of(context);
    final TextTheme text = theme.textTheme;
    final ColorScheme colors = theme.colorScheme;
    final String? sessionId = widget.app.selectedSessionId;
    final RecordingAdmin? admin = _admin;
    final AppFailure? failure = admin?.exportFailure;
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
            for (final (ExportFormat format, String label, String key) entry
                in const <(ExportFormat, String, String)>[
              (ExportFormat.markdown, 'Markdown', 'export-markdown'),
              (ExportFormat.json, 'JSON', 'export-json'),
              (ExportFormat.audio, '音频 M4A', 'export-audio'),
            ])
              _textButton(
                key: Key(entry.$3),
                label: entry.$2,
                outlined: true,
                onPressed: sessionId == null || _exporting ? null : () => _export(entry.$1),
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

  Future<void> _importModel() async {
    final RecordingAdmin? admin = _admin;
    if (_confirming || (admin != null && (!admin.canImportModel || admin.modelBusy))) return;
    setState(() => _confirming = true);
    try {
      final bool confirmed = await _confirm(
        title: '导入本地模型',
        content:
            '请选择包含 artifacts/ 的 X-ASR 模型根目录。固定四文件共约 169 MB，导入另需约 510 MB 暂存空间。'
            '将核验固定文件大小和 SHA-256；源目录保持不变。手动导入不代表发布者签名。'
            'X-ASR 权重使用 Apache-2.0 许可，全部在手机本地运行，不上传音频。',
        confirmLabel: '确认并选择目录',
      );
      if (confirmed && mounted) await widget.app.importModel();
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _retryModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin != null) {
      await admin.retryModel();
    } else {
      await widget.app.retryPlaceholder();
    }
  }

  Future<void> _rollbackModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin == null) return;
    final bool confirmed = await _confirm(
      title: '回滚模型',
      content: '回滚到上一个已通过哈希校验的本地权重；当前模型目录会被替换。',
      confirmLabel: '回滚',
    );
    if (confirmed) await admin.rollbackModel();
  }

  Future<void> _deleteModel() async {
    final RecordingAdmin? admin = _admin;
    if (admin == null) return;
    final bool confirmed = await _confirm(
      title: '删除本地模型',
      content: '只删除应用私有目录中的导入权重，不删除系统文件。删除后只能仅录音，直到重新导入。',
      confirmLabel: '删除',
    );
    if (confirmed) await admin.deleteModel();
  }

  Future<void> _export(ExportFormat format) async {
    final String? sessionId = widget.app.selectedSessionId;
    final RecordingAdmin? admin = _admin;
    if (sessionId == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      await widget.app.exportSession(sessionId: sessionId, format: format);
      if (!mounted || admin == null) return;
      final AppFailure? failure = admin.exportFailure;
      if (failure != null && admin.exportReencodePending) {
        final bool confirmed = await _confirm(
          title: '需要重新编码',
          content: '源音频与 M4A 目标不兼容。重新编码会生成新的音频文件，不修改原始录音。',
          confirmLabel: '重新编码并导出',
        );
        if (confirmed) {
          await admin.retryExportWithReencode();
        } else {
          admin.clearExportFailure();
        }
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }
}

class _CategoryTile extends StatelessWidget {
  const _CategoryTile({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(bottom: 8),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: Icon(icon),
          title: Text(title),
          trailing: const Icon(Icons.chevron_right),
          onTap: onTap,
        ),
      );
}
