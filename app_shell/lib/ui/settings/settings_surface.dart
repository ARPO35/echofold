/// 分层设置页：顶层按模型、LLM 接口、文本矫正与调试配置组织。
///
/// 只依赖应用动作契约与 [AppSettings]；模型生命周期、导出与诊断动作仍走
/// 既有控制器，不复制业务逻辑。分类页用 [IndexedStack] 保活，切层不丢未提交输入。
library;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../diagnostics/frame_timing_monitor.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import '../recording/recording_admin.dart';
import 'app_settings.dart';
import 'llm_settings.dart';

/// 设置页顶层入口；「回放」与「调试配置」相互独立，搓碟缓动归入回放。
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
  _SettingsCategory? _category;
  bool _confirming = false;
  bool _exporting = false;

  RecordingAdmin? get _admin => widget.admin;

  void _open(_SettingsCategory category) => setState(() => _category = category);

  void _back() => setState(() => _category = null);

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
          _CategoryTile(
            key: const Key('settings-category-model'),
            icon: Icons.memory,
            title: '模型配置',
            onTap: () => _open(_SettingsCategory.model),
          ),
          _CategoryTile(
            key: const Key('settings-category-llm'),
            icon: Icons.cloud_outlined,
            title: 'LLM 配置（API 参数）',
            onTap: () => _open(_SettingsCategory.llm),
          ),
          _CategoryTile(
            key: const Key('settings-category-correction'),
            icon: Icons.text_fields,
            title: '文本矫正',
            onTap: () => _open(_SettingsCategory.correction),
          ),
          _CategoryTile(
            key: const Key('settings-category-playback'),
            icon: Icons.graphic_eq,
            title: '回放',
            onTap: () => _open(_SettingsCategory.playback),
          ),
          _CategoryTile(
            key: const Key('settings-category-debug'),
            icon: Icons.tune,
            title: '调试配置',
            onTap: () => _open(_SettingsCategory.debug),
          ),
        ],
      ),
    );
  }

  Widget _subpage({
    required String title,
    required List<Widget> children,
  }) {
    final TextTheme text = Theme.of(context).textTheme;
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
              Expanded(child: Text(title, style: text.titleLarge)),
            ],
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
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

  Widget _llmPage() {
    final RecordingAdmin? admin = _admin;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    return _subpage(
      title: 'LLM 配置（API 参数）',
      children: <Widget>[
        if (admin == null)
          Text('设置实例尚未装配。', style: text.bodyMedium)
        else
          LlmSettingsPanel(
            settings: admin.llmSettings,
            section: LlmSettingsSection.connection,
          ),
        const SizedBox(height: 8),
        Text(
          '录音、转写与阅读结果保存在本机。只有启用的 HTTPS 端点会收到文字，音频不会发送；'
          'API Key 保存在系统安全存储，不写入导出、列表或诊断。',
          style: text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _correctionPage() {
    final RecordingAdmin? admin = _admin;
    final TextTheme text = Theme.of(context).textTheme;
    return _subpage(
      title: '文本矫正',
      children: <Widget>[
        if (admin == null)
          Text('设置实例尚未装配。', style: text.bodyMedium)
        else
          LlmSettingsPanel(
            settings: admin.llmSettings,
            section: LlmSettingsSection.correction,
          ),
      ],
    );
  }

  Widget _playbackPage() {
    return _subpage(
      title: '回放',
      children: <Widget>[
        _scrubSection(),
      ],
    );
  }

  Widget _debugPage() {
    return _subpage(
      title: '调试配置',
      children: <Widget>[
        _performanceSection(),
        const SizedBox(height: 24),
        _diagnosticsSection(),
        const SizedBox(height: 24),
        _exportSection(),
      ],
    );
  }

  /// 搓碟缓动跟随运行时值：启动加载与切换都通过 [ValueListenable] 即时刷新。
  Widget _scrubSection() {
    return ValueListenableBuilder<bool>(
      valueListenable: widget.settings.scrubEasingListenable,
      builder: (BuildContext context, bool value, Widget? _) {
        return SwitchListTile(
          key: const Key('scrub-easing-toggle'),
          contentPadding: EdgeInsets.zero,
          title: const Text('搓碟缓动'),
          value: value,
          onChanged: (bool next) => widget.settings.setScrubEasing(next),
        );
      },
    );
  }

  Widget _performanceSection() {
    final TextTheme text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: widget.settings,
      builder: (BuildContext context, Widget? _) {
        final Set<PerformanceMetric> metrics = widget.settings.performanceMetrics;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text('性能', style: text.titleMedium),
            const SizedBox(height: 4),
            SwitchListTile(
              key: const Key('performance-monitoring-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('性能折线图'),
              value: widget.settings.performanceEnabled,
              onChanged: (bool value) => widget.settings.setPerformanceEnabled(value),
            ),
            for (final PerformanceMetric metric in PerformanceMetric.values)
              SwitchListTile(
                key: Key('performance-metric-${metric.name}'),
                contentPadding: EdgeInsets.zero,
                secondary: Icon(metric.icon),
                title: Text(switch (metric) {
                  PerformanceMetric.build => '构建耗时',
                  PerformanceMetric.raster => '光栅耗时',
                  PerformanceMetric.fps => '应用帧率',
                  PerformanceMetric.cpu => 'CPU%',
                  PerformanceMetric.gpu => 'GPU%',
                }),
                value: metrics.contains(metric),
                onChanged: (bool value) =>
                    widget.settings.setPerformanceMetric(metric, value),
              ),
          ],
        );
      },
    );
  }

  Widget _diagnosticsSection() {
    final TextTheme text = Theme.of(context).textTheme;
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
            EchoPress(
              child: OutlinedButton.icon(
                key: const Key('refresh-diagnostics'),
                onPressed: widget.app.refreshDiagnostics,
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

  Widget _exportSection() {
    final TextTheme text = Theme.of(context).textTheme;
    final String? sessionId = widget.app.selectedSessionId;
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
            for (final (ExportFormat format, String label, String key)
                entry in const <(ExportFormat, String, String)>[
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
              '请选择包含 artifacts/ 的 X-ASR 模型根目录。固定四文件共约 169 MB，导入另需约 510 MB 暂存空间。'
              '将核验固定文件大小和 SHA-256；源目录保持不变。手动导入不代表发布者签名。'
              'X-ASR 权重使用 Apache-2.0 许可，全部在手机本地运行，不上传音频。'),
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
      if (confirmed == true && mounted) await widget.app.importModel();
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
    final bool? confirmed = await showEchoDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('回滚模型'),
        content: const Text('回滚到上一个已通过哈希校验的本地权重；当前模型目录会被替换。'),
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
              child: const Text('回滚'),
            ),
          ),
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
          EchoPress(
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ),
          EchoPress(
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) await admin.deleteModel();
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
        final bool? confirmed = await showEchoDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('需要重新编码'),
            content: const Text('源音频与 M4A 目标不兼容。重新编码会生成新的音频文件，不修改原始录音。'),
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
  Widget build(BuildContext context) {
    return Card(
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
}
