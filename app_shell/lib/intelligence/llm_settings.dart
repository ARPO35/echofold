/// BYOK 与攒批设置：非敏感配置进 `settings` 表，秘密只进 [SecretStore]。
///
/// 界面只读 [state]（永不含 Key），处理调度器读 [thresholds]、[modelFor] 与
/// [generation]。任何会改变请求身份（端点、角色、开关、Key）的保存都会提升
/// [generation]，在途结果据此作废；只改阈值只提升 [revision]，不废弃有效产物。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../app/app_contract.dart';
import '../data/echo_database.dart';
import '../domain/semantic_processing.dart';
import 'llm_client.dart';
import 'secret_store.dart';

/// 设置写入失败；[message] 只含脱敏提示，可原样显示。
final class LlmSettingsException implements Exception {
  const LlmSettingsException(this.message);

  final String message;

  @override
  String toString() => 'LlmSettingsException: $message';
}

/// 分层模型、端点、同意状态与攒批阈值的唯一写入者。
final class LlmSettings {
  LlmSettings(
    this.database,
    this.secretStore, {
    LlmClient? client,
  }) : client = client ?? LlmClient(transport: DioHttpTransport());

  /// 非敏感配置在 `settings` 表的唯一键。
  static const String storageKey = 'llm.settings.v1';

  final EchoDatabase database;
  final SecretStore secretStore;
  final LlmClient client;

  final ValueNotifier<ByokUiState> _state =
      ValueNotifier<ByokUiState>(const ByokUiState.disabled());
  final ValueNotifier<int> _revision = ValueNotifier<int>(0);

  int _generation = 0;
  bool _enabled = false;
  String _baseUrl = '';
  String? _consentedOrigin;
  String? _correctionModel;
  String? _foldingModel;
  List<String> _manualModels = const <String>[];
  List<String> _fetchedModels = const <String>[];
  BatchThresholds _thresholds = defaultBatchThresholds;
  bool _hasKey = false;
  bool _checking = false;
  AppFailure? _lastCheckFailure;

  /// UI 订阅的 BYOK 视图；密钥永不出现在这里。
  ValueListenable<ByokUiState> get state => _state;

  /// 任一次持久化改动都会递增；处理器据此重新扫描应调度的内容。
  ValueListenable<int> get revision => _revision;

  /// 请求身份代次：端点、角色、开关或 Key 变化时递增。
  int get generation => _generation;

  BatchThresholds get thresholds => _thresholds;

  /// 规范 API 根；端点非法或未填写时为 `null`。
  String? get endpointIdentity => _rootOrNull()?.identity;

  /// 某层当前可用模型；未启用、无 Key、无同意或该角色未配置时返回 `null`。
  String? modelFor(ProcessingStage stage) {
    final ByokUiState current = _state.value;
    if (!current.enabled ||
        !current.hasKey ||
        !current.hostConsentGranted ||
        current.baseUrl.isEmpty) {
      return null;
    }
    final String? model =
        stage == ProcessingStage.l1 ? current.correctionModel : current.foldingModel;
    return model == null || model.trim().isEmpty ? null : model;
  }

  /// 提交前复核：代次、角色模型与端点身份都没有变化。
  bool isCurrent({
    required int generation,
    required ProcessingStage layer,
    required String model,
    required String endpointIdentity,
  }) =>
      generation == _generation &&
      modelFor(layer) == model &&
      this.endpointIdentity == endpointIdentity;

  /// 读取当前 Key；只供请求路径临时使用，不进入任何状态或日志。
  Future<String?> apiKey() => secretStore.readApiKey();

  /// 从数据库与安全存储加载；缺值或损坏的单项回退默认值。
  Future<void> load() async {
    final SettingRow? row = await (database.select(database.settings)
          ..where((Settings table) => table.settingKey.equals(storageKey)))
        .getSingleOrNull();
    _applyStored(_StoredSettings.decode(row?.settingValue));
    final String? key = await secretStore.readApiKey();
    _hasKey = key != null && key.isNotEmpty;
    _publishState();
  }

  /// 保存端点、Key、角色与同意状态；非法输入不改动已保存值。
  Future<void> saveByok({
    required String baseUrl,
    required String? correctionModel,
    required String? foldingModel,
    required String apiKey,
    required bool enabled,
    required bool hostConsent,
  }) async {
    final ApiRoot root;
    try {
      root = ApiRoot.parse(baseUrl);
    } on LlmFailure catch (failure) {
      throw LlmSettingsException(failure.message);
    }
    final String trimmedKey = apiKey.trim();
    final bool hasNewKey = trimmedKey.isNotEmpty;
    if (enabled && !hasNewKey && !_hasKey) {
      throw const LlmSettingsException('启用前请填写 API Key');
    }
    final String newOrigin = root.origin;
    final String? previousOrigin = _rootOrNull()?.origin;
    final String? consent = hostConsent
        ? newOrigin
        : (previousOrigin == newOrigin ? _consentedOrigin : null);

    // 先写 Key：安全存储失败时不改动非敏感配置。
    if (hasNewKey) {
      await secretStore.writeApiKey(trimmedKey);
      _hasKey = true;
    }

    _enabled = enabled;
    _baseUrl = _displayUrl(root.uri);
    _consentedOrigin = consent;
    _correctionModel = _normalizeModel(correctionModel);
    _foldingModel = _normalizeModel(foldingModel);
    _lastCheckFailure = null;
    _generation++;
    await _persist();
    _revision.value++;
    _publishState();
  }

  /// 保存六项攒批阈值；非正整数整体拒绝，不改动已保存值。
  Future<void> setBatchThresholds(BatchThresholds thresholds) async {
    if (!thresholds.isValid) {
      throw const LlmSettingsException('攒批阈值必须是正整数');
    }
    _thresholds = thresholds;
    await _persist();
    // 阈值只影响后续触发判定，不改变请求身份。
    _revision.value++;
  }

  /// 拉取 `/models`；失败保留既有列表，不影响手动添加。
  Future<void> fetchModels() async {
    if (_checking) return;
    final String? key = await secretStore.readApiKey();
    final ApiRoot? root = _rootOrNull();
    if (root == null || key == null || key.isEmpty) {
      _lastCheckFailure = const AppFailure(
        code: 'NOT_CONFIGURED',
        message: '请先填写 HTTPS 端点并保存 Key',
      );
      _publishState();
      return;
    }
    _checking = true;
    _lastCheckFailure = null;
    _publishState();
    try {
      final List<String> ids = await client.listModels(root: root, apiKey: key);
      _fetchedModels = _dedupe(ids);
      await _persist();
    } on LlmFailure catch (failure) {
      _lastCheckFailure = AppFailure(
        code: failure.code.name,
        message: failure.message,
      );
    } finally {
      _checking = false;
      _publishState();
    }
  }

  /// 手动添加模型；只影响手工来源，不触发自动重新获取。
  Future<void> addManualModel(String id) async {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) {
      throw const LlmSettingsException('模型 ID 不能为空');
    }
    if (_manualModels.contains(trimmed)) return;
    _manualModels = <String>[..._manualModels, trimmed];
    await _persist();
    _publishState();
  }

  /// 删除手工模型条目；当前角色仍使用它时不偷换模型。
  Future<void> removeManualModel(String id) async {
    if (!_manualModels.contains(id)) return;
    _manualModels = _manualModels.where((String each) => each != id).toList();
    await _persist();
    _publishState();
  }

  void dispose() {
    _state.dispose();
    _revision.dispose();
  }

  // ---- 内部 ----

  ApiRoot? _rootOrNull() {
    if (_baseUrl.isEmpty) return null;
    try {
      return ApiRoot.parse(_baseUrl);
    } on LlmFailure {
      return null;
    }
  }

  void _applyStored(_StoredSettings stored) {
    _enabled = stored.enabled;
    _baseUrl = stored.baseUrl;
    _consentedOrigin = stored.consentedOrigin;
    _correctionModel = stored.correctionModel;
    _foldingModel = stored.foldingModel;
    _manualModels = stored.manualModels;
    _fetchedModels = stored.fetchedModels;
    _thresholds = stored.thresholds;
    _lastCheckFailure = null;
  }

  Future<void> _persist() => database.into(database.settings).insertOnConflictUpdate(
        SettingRow(
          settingKey: storageKey,
          settingValue: jsonEncode(_toJson()),
        ),
      );

  Map<String, Object?> _toJson() => <String, Object?>{
        'enabled': _enabled,
        'baseUrl': _baseUrl,
        'consentedOrigin': _consentedOrigin,
        'correctionModel': _correctionModel,
        'foldingModel': _foldingModel,
        'manualModels': _manualModels,
        'fetchedModels': _fetchedModels,
        'thresholds': <String, Object?>{
          'l1Chars': _thresholds.l1Chars,
          'l1Seconds': _thresholds.l1Seconds,
          'l2Chars': _thresholds.l2Chars,
          'l2Seconds': _thresholds.l2Seconds,
          'l3Chars': _thresholds.l3Chars,
          'l3Seconds': _thresholds.l3Seconds,
        },
      };

  List<ByokModelOption> _mergedModels() {
    final Map<String, bool> merged = <String, bool>{};
    for (final String id in _fetchedModels) {
      merged.putIfAbsent(id, () => false);
    }
    for (final String id in _manualModels) {
      merged[id] = true;
    }
    for (final String? role in <String?>[_correctionModel, _foldingModel]) {
      if (role == null || role.isEmpty) continue;
      merged.putIfAbsent(role, () => true);
    }
    return <ByokModelOption>[
      for (final MapEntry<String, bool> entry in merged.entries)
        ByokModelOption(id: entry.key, manual: entry.value),
    ];
  }

  void _publishState() {
    final String? origin = _rootOrNull()?.origin;
    _state.value = ByokUiState(
      enabled: _enabled,
      baseUrl: _baseUrl,
      correctionModel: _correctionModel,
      foldingModel: _foldingModel,
      models: _mergedModels(),
      hasKey: _hasKey,
      hostConsentGranted:
          origin != null && _consentedOrigin != null && _consentedOrigin == origin,
      lastCheckFailure: _lastCheckFailure,
      checking: _checking,
    );
  }

  static List<String> _dedupe(List<String> values) {
    final List<String> result = <String>[];
    for (final String value in values) {
      final String trimmed = value.trim();
      if (trimmed.isEmpty || result.contains(trimmed)) continue;
      result.add(trimmed);
    }
    return result;
  }

  static String? _normalizeModel(String? model) {
    final String trimmed = (model ?? '').trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static String _displayUrl(Uri uri) {
    final bool keepPort = uri.hasPort && uri.port != 443;
    return Uri(
      scheme: 'https',
      host: uri.host,
      port: keepPort ? uri.port : null,
      path: uri.path,
    ).toString();
  }
}

/// `settings.value` 的 JSON 形态；逐字段容错，缺值回退单项默认。
final class _StoredSettings {
  const _StoredSettings({
    required this.enabled,
    required this.baseUrl,
    required this.consentedOrigin,
    required this.correctionModel,
    required this.foldingModel,
    required this.manualModels,
    required this.fetchedModels,
    required this.thresholds,
  });

  final bool enabled;
  final String baseUrl;
  final String? consentedOrigin;
  final String? correctionModel;
  final String? foldingModel;
  final List<String> manualModels;
  final List<String> fetchedModels;
  final BatchThresholds thresholds;

  static _StoredSettings decode(String? raw) {
    Map<String, Object?> map = <String, Object?>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) {
          map = decoded.map<String, Object?>(
            (Object? key, Object? value) => MapEntry<String, Object?>('$key', value),
          );
        }
      } on FormatException {
        map = <String, Object?>{};
      }
    }
    return _StoredSettings(
      enabled: map['enabled'] is bool ? map['enabled']! as bool : false,
      baseUrl: map['baseUrl'] is String ? map['baseUrl']! as String : '',
      consentedOrigin: _nonEmpty(map['consentedOrigin']),
      correctionModel: _nonEmpty(map['correctionModel']),
      foldingModel: _nonEmpty(map['foldingModel']),
      manualModels: _stringList(map['manualModels']),
      fetchedModels: _stringList(map['fetchedModels']),
      thresholds: _thresholds(map['thresholds']),
    );
  }

  static String? _nonEmpty(Object? value) {
    if (value is! String) return null;
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static List<String> _stringList(Object? value) {
    if (value is! List) return const <String>[];
    final List<String> result = <String>[];
    for (final Object? item in value) {
      if (item is! String) continue;
      final String trimmed = item.trim();
      if (trimmed.isEmpty || result.contains(trimmed)) continue;
      result.add(trimmed);
    }
    return result;
  }

  static BatchThresholds _thresholds(Object? value) {
    final Map<String, Object?> map = value is Map
        ? value.map<String, Object?>(
            (Object? key, Object? each) => MapEntry<String, Object?>('$key', each),
          )
        : <String, Object?>{};
    int positive(String key, int fallback) {
      final Object? raw = map[key];
      return raw is int && raw > 0 ? raw : fallback;
    }

    return BatchThresholds(
      l1Chars: positive('l1Chars', defaultBatchThresholds.l1Chars),
      l1Seconds: positive('l1Seconds', defaultBatchThresholds.l1Seconds),
      l2Chars: positive('l2Chars', defaultBatchThresholds.l2Chars),
      l2Seconds: positive('l2Seconds', defaultBatchThresholds.l2Seconds),
      l3Chars: positive('l3Chars', defaultBatchThresholds.l3Chars),
      l3Seconds: positive('l3Seconds', defaultBatchThresholds.l3Seconds),
    );
  }
}