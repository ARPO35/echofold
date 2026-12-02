/// LLM 设置面板：BaseURL、Key、模型列表、分层角色与六项攒批阈值。
///
/// 面板只通过 [LlmSettings] 读写；Key 输入框永远不回显已保存的密钥，
/// 留空表示保留旧密钥。非法 URL、角色或阈值不提交，也不改动已保存值。
library;

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../../intelligence/llm_client.dart';
import '../../intelligence/llm_settings.dart';

/// 面板分区：设置页把连接参数与文本矫正拆成两层，`all` 保留完整面板。
enum LlmSettingsSection { all, connection, correction }

/// 设置页的 LLM 配置块；直接复用应用生命周期里的同一个 [LlmSettings]。
class LlmSettingsPanel extends StatefulWidget {
  const LlmSettingsPanel({
    super.key,
    required this.settings,
    this.section = LlmSettingsSection.all,
  });

  final LlmSettings settings;
  final LlmSettingsSection section;

  @override
  State<LlmSettingsPanel> createState() => _LlmSettingsPanelState();
}

class _LlmSettingsPanelState extends State<LlmSettingsPanel> {
  static const List<String> _thresholdKeys = <String>[
    'l1Chars',
    'l1Seconds',
    'l2Chars',
    'l2Seconds',
    'l3Chars',
    'l3Seconds',
  ];

  late final TextEditingController _baseUrl;
  late final TextEditingController _apiKey;
  late final TextEditingController _manualModel;
  final Map<String, TextEditingController> _thresholds =
      <String, TextEditingController>{};

  bool _enabled = false;
  bool _consent = false;
  bool _saving = false;
  bool _dirty = false;
  String? _correction;
  String? _folding;
  String? _status;
  String? _error;

  @override
  void initState() {
    super.initState();
    _baseUrl = TextEditingController();
    _apiKey = TextEditingController();
    _manualModel = TextEditingController();
    for (final String key in _thresholdKeys) {
      _thresholds[key] = TextEditingController();
    }
    widget.settings.state.addListener(_onStateChanged);
    _syncFromState();
    widget.settings.load().then((_) {
      if (!mounted) return;
      _syncFromState();
      setState(() {});
    }).catchError((Object error) {
      if (!mounted) return;
      setState(() => _error = '读取设置失败：$error');
    });
  }

  @override
  void dispose() {
    widget.settings.state.removeListener(_onStateChanged);
    _baseUrl.dispose();
    _apiKey.dispose();
    _manualModel.dispose();
    for (final TextEditingController controller in _thresholds.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted || _dirty) return;
    _syncFromState();
    setState(() {});
  }

  /// 未编辑时把持久化值回填到控件；编辑中不覆盖用户输入。
  void _syncFromState() {
    if (_dirty) return;
    final ByokUiState state = widget.settings.state.value;
    final BatchThresholds thresholds = widget.settings.thresholds;
    if (_baseUrl.text != state.baseUrl) _baseUrl.text = state.baseUrl;
    _enabled = state.enabled;
    _consent = state.hostConsentGranted;
    _correction = state.correctionModel;
    _folding = state.foldingModel;
    _thresholds['l1Chars']!.text = '${thresholds.l1Chars}';
    _thresholds['l1Seconds']!.text = '${thresholds.l1Seconds}';
    _thresholds['l2Chars']!.text = '${thresholds.l2Chars}';
    _thresholds['l2Seconds']!.text = '${thresholds.l2Seconds}';
    _thresholds['l3Chars']!.text = '${thresholds.l3Chars}';
    _thresholds['l3Seconds']!.text = '${thresholds.l3Seconds}';
  }

  void _markDirty() {
    _dirty = true;
  }

  /// 主机或端口变化时撤销已有的文字离机同意，避免沿用旧授权。
  void _onBaseUrlChanged(String value) {
    _markDirty();
    if (!_consent) return;
    if (_origin(widget.settings.state.value.baseUrl) != _origin(value)) {
      setState(() => _consent = false);
    }
  }

  static String? _origin(String value) {
    if (value.trim().isEmpty) return null;
    try {
      return ApiRoot.parse(value).origin;
    } on LlmFailure {
      return null;
    }
  }

  BatchThresholds? _readThresholds() {
    final Map<String, int> values = <String, int>{};
    for (final String key in _thresholdKeys) {
      final int? value = int.tryParse(_thresholds[key]!.text.trim());
      if (value == null || value <= 0) return null;
      values[key] = value;
    }
    return BatchThresholds(
      l1Chars: values['l1Chars']!,
      l1Seconds: values['l1Seconds']!,
      l2Chars: values['l2Chars']!,
      l2Seconds: values['l2Seconds']!,
      l3Chars: values['l3Chars']!,
      l3Seconds: values['l3Seconds']!,
    );
  }

  Future<void> _save() async {
    final bool saveConnection = widget.section != LlmSettingsSection.correction;
    final bool saveCorrection = widget.section != LlmSettingsSection.connection;
    BatchThresholds? thresholds;
    if (saveCorrection) {
      thresholds = _readThresholds();
      if (thresholds == null) {
        setState(() => _error = '六项阈值都必须是正整数');
        return;
      }
    }
    setState(() {
      _saving = true;
      _error = null;
      _status = null;
    });
    try {
      final ByokUiState current = widget.settings.state.value;
      await widget.settings.saveByok(
        baseUrl: saveConnection ? _baseUrl.text : current.baseUrl,
        correctionModel: _correction,
        foldingModel: _folding,
        apiKey: saveConnection ? _apiKey.text : '',
        enabled: _enabled,
        hostConsent: _consent,
      );
      if (thresholds != null) {
        await widget.settings.setBatchThresholds(thresholds);
      }
      if (!mounted) return;
      _apiKey.clear();
      setState(() {
        _saving = false;
        _dirty = false;
        _status = '已保存';
      });
      _syncFromState();
    } on LlmSettingsException catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = error.message;
      });
    }
  }

  Future<void> _fetchModels() async {
    setState(() => _error = null);
    try {
      await widget.settings.fetchModels();
    } on Object catch (_) {
      if (!mounted) return;
      setState(() => _error = '获取模型失败，可继续手动添加');
    }
  }

  Future<void> _addManualModel() async {
    try {
      await widget.settings.addManualModel(_manualModel.text);
      _manualModel.clear();
    } on LlmSettingsException catch (error) {
      setState(() => _error = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool showConnection = widget.section != LlmSettingsSection.correction;
    final bool showCorrection = widget.section != LlmSettingsSection.connection;
    return ValueListenableBuilder<ByokUiState>(
      valueListenable: widget.settings.state,
      builder: (BuildContext context, ByokUiState state, Widget? _) {
        final List<DropdownMenuItem<String>> roleItems = _roleItems(state);
        // 不自带滚动：由宿主页面统一滚动，避免嵌套一个固定高度的 ListView。
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
            if (widget.section == LlmSettingsSection.all) ...<Widget>[
              Text('LLM', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
            ],
            if (showConnection) ...<Widget>[
            SwitchListTile(
              key: const Key('llm-enabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('启用分层 LLM 处理'),
              subtitle: const Text('关闭后不发起任何模型请求，采集与本地转写继续工作'),
              value: _enabled,
              onChanged: (bool value) => setState(() {
                _enabled = value;
                _dirty = true;
              }),
            ),
            TextField(
              key: const Key('llm-base-url'),
              controller: _baseUrl,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Base URL',
                hintText: 'https://api.example.com/v1',
                helperText: '只接受 HTTPS；路径即 API 根，不会额外补 /v1',
              ),
              onChanged: _onBaseUrlChanged,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('llm-api-key'),
              controller: _apiKey,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'API Key',
                hintText: state.hasKey ? '已保存，留空保持不变' : '未保存',
                helperText: state.hasKey ? '密钥保存在系统安全存储中，不会回显' : null,
              ),
              onChanged: (String _) => _markDirty(),
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              key: const Key('llm-consent'),
              contentPadding: EdgeInsets.zero,
              title: const Text('允许把稳定文字和 Key 发送到上述主机'),
              subtitle: const Text('更换主机或端口会清除该同意'),
              value: _consent,
              onChanged: (bool? value) => setState(() {
                _consent = value ?? false;
                _dirty = true;
              }),
            ),
            const Divider(height: 32),
            Row(
              children: <Widget>[
                Text('模型', style: theme.textTheme.titleSmall),
                const Spacer(),
                TextButton.icon(
                  key: const Key('llm-fetch-models'),
                  onPressed: state.checking ? null : _fetchModels,
                  icon: state.checking
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: const Text('获取模型'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (state.models.isEmpty)
              Text('尚无模型；可获取列表或手动添加', style: theme.textTheme.bodySmall)
            else
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: <Widget>[
                  for (final ByokModelOption model in state.models)
                    Chip(
                      label: Text(model.id),
                      avatar: model.manual
                          ? const Icon(Icons.edit_outlined, size: 16)
                          : null,
                      onDeleted: model.manual
                          ? () => widget.settings.removeManualModel(model.id)
                          : null,
                      deleteIcon: const Icon(Icons.close, size: 16),
                    ),
                ],
              ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    key: const Key('llm-manual-model'),
                    controller: _manualModel,
                    decoration: const InputDecoration(
                      labelText: '手动添加模型 ID',
                      isDense: true,
                    ),
                    onSubmitted: (String _) => _addManualModel(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: const Key('llm-add-model'),
                  onPressed: _addManualModel,
                  icon: const Icon(Icons.add),
                  label: const Text('添加'),
                ),
              ],
            ),
            ],
            if (showCorrection) ...<Widget>[
            if (widget.section == LlmSettingsSection.all) const Divider(height: 32),
            DropdownButtonFormField<String>(
              key: const Key('llm-correction-model'),
              initialValue: _dropdownValue(_correction),
              decoration: const InputDecoration(labelText: '默认模型（L1 矫正）'),
              items: roleItems,
              onChanged: (String? value) => setState(() {
                _correction = _normalize(value);
                _dirty = true;
              }),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: const Key('llm-folding-model'),
              initialValue: _dropdownValue(_folding),
              decoration: const InputDecoration(labelText: '任务模型（L2/L3/标题）'),
              items: roleItems,
              onChanged: (String? value) => setState(() {
                _folding = _normalize(value);
                _dirty = true;
              }),
            ),
            const Divider(height: 32),
            Text('攒批阈值（严格大于才触发）', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: <Widget>[
                _thresholdField('l1Chars', 'L1 字数', 'llm-threshold-l1-chars'),
                _thresholdField('l1Seconds', 'L1 秒', 'llm-threshold-l1-seconds'),
                _thresholdField('l2Chars', 'L2 字数', 'llm-threshold-l2-chars'),
                _thresholdField('l2Seconds', 'L2 秒', 'llm-threshold-l2-seconds'),
                _thresholdField('l3Chars', 'L3 字数', 'llm-threshold-l3-chars'),
                _thresholdField('l3Seconds', 'L3 秒', 'llm-threshold-l3-seconds'),
              ],
            ),
            ],
            const SizedBox(height: 16),
            if (state.lastCheckFailure != null)
              Text(
                state.lastCheckFailure!.message,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            if (_error != null)
              Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            if (_status != null)
              Text(_status!, style: TextStyle(color: theme.colorScheme.primary)),
            const SizedBox(height: 12),
            FilledButton(
              key: const Key('llm-save'),
              onPressed: _saving ? null : _save,
              child: Text(_saving ? '保存中…' : '保存'),
            ),
            const SizedBox(height: 12),
            _effectiveStatus(theme, state),
            ],
          ),
        );
      },
    );
  }

  /// 生效状态与缺失项：配置不完整时调度器静默不发请求，这里把原因显式列出。
  Widget _effectiveStatus(ThemeData theme, ByokUiState state) {
    final List<String> missing = <String>[
      if (!state.enabled) '未启用分层 LLM 处理',
      if (state.baseUrl.isEmpty) '未填写 Base URL',
      if (!state.hasKey) '未保存 API Key',
      if (!state.hostConsentGranted) '未勾选离机发送同意',
      if ((state.correctionModel ?? '').isEmpty &&
          (state.foldingModel ?? '').isEmpty)
        '未选择矫正或折叠模型',
    ];
    final String text;
    if (missing.isNotEmpty) {
      text = 'AI 处理未生效：${missing.join('；')}。保存后才会开始请求。';
    } else if ((state.correctionModel ?? '').isEmpty) {
      text = 'AI 处理已生效，但未配置矫正模型：折叠与标题依赖矫正结果，'
          '只配折叠模型时不会有任何请求。';
    } else {
      text = 'AI 处理已生效：转写攒批超过阈值后自动请求，结果出现在阅读页。';
    }
    return Text(
      text,
      key: const Key('llm-effective-status'),
      style: theme.textTheme.bodySmall?.copyWith(
        color: missing.isEmpty
            ? theme.colorScheme.primary
            : theme.colorScheme.error,
      ),
    );
  }

  Widget _thresholdField(String thresholdKey, String label, String widgetKey) {
    return SizedBox(
      width: 96,
      child: TextField(
        key: Key(widgetKey),
        controller: _thresholds[thresholdKey],
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label, isDense: true),
        onChanged: (String _) => _markDirty(),
      ),
    );
  }

  List<DropdownMenuItem<String>> _roleItems(ByokUiState state) {
    final List<String> ids = <String>{
      for (final ByokModelOption model in state.models) model.id,
      ?_correction,
      ?_folding,
    }.toList()
      ..sort();
    return <DropdownMenuItem<String>>[
      const DropdownMenuItem<String>(value: '', child: Text('未配置')),
      for (final String id in ids)
        DropdownMenuItem<String>(value: id, child: Text(id)),
    ];
  }

  static String _dropdownValue(String? model) => model ?? '';

  static String? _normalize(String? value) {
    final String trimmed = (value ?? '').trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}