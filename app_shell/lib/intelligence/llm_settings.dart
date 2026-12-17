/// BYOK 与攒批设置：非敏感配置进 `settings` 表，秘密只进 [SecretStore]。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../app/app_contract.dart';
import '../data/echo_database.dart';
import '../domain/semantic_processing.dart';
import 'llm_client.dart';
import 'secret_store.dart';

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
  String? _rootCacheUrl;
  ApiRoot? _rootCache;

  ValueListenable<ByokUiState> get state => _state;
  ValueListenable<int> get revision => _revision;
  int get generation => _generation;
  BatchThresholds get thresholds => _thresholds;
  String? get endpointIdentity => _rootOrNull()?.identity;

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

  bool isCurrent({
    required int generation,
    required ProcessingStage layer,
    required String model,
    required String endpointIdentity,
  }) =>
      generation == _generation &&
      modelFor(layer) == model &&
      this.endpointIdentity == endpointIdentity;

  Future<String?> apiKey() => secretStore.readApiKey();

  Future<void> load() async {
    final SettingRow? row = await (database.select(database.settings)
          ..where((Settings table) => table.settingKey.equals(storageKey)))
        .getSingleOrNull();
    _applyStored(row?.settingValue);
    final String? key = await secretStore.readApiKey();
    _hasKey = key != null && key.isNotEmpty;
    _publishState();
  }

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

  Future<void> setBatchThresholds(BatchThresholds thresholds) async {
    if (!thresholds.isValid) {
      throw const LlmSettingsException('攒批阈值必须是正整数');
    }
    _thresholds = thresholds;
    await _persist();
    _revision.value++;
  }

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
      _lastCheckFailure =
          AppFailure(code: failure.code.name, message: failure.message);
    } finally {
      _checking = false;
      _publishState();
    }
  }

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

  ApiRoot? _rootOrNull() {
    final String url = _baseUrl;
    if (_rootCacheUrl == url) return _rootCache;
    _rootCacheUrl = url;
    if (url.isEmpty) {
      _rootCache = null;
      return null;
    }
    try {
      return _rootCache = ApiRoot.parse(url);
    } on LlmFailure {
      return _rootCache = null;
    }
  }

  void _applyStored(String? raw) {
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
    _enabled = map['enabled'] is bool ? map['enabled']! as bool : false;
    _baseUrl = map['baseUrl'] is String ? map['baseUrl']! as String : '';
    _consentedOrigin = _nonEmpty(map['consentedOrigin']);
    _correctionModel = _nonEmpty(map['correctionModel']);
    _foldingModel = _nonEmpty(map['foldingModel']);
    _manualModels = _stringList(map['manualModels']);
    _fetchedModels = _stringList(map['fetchedModels']);
    _thresholds = _decodeThresholds(map['thresholds']);
    _lastCheckFailure = null;
  }

  Future<void> _persist() => database.into(database.settings).insertOnConflictUpdate(
        SettingRow(settingKey: storageKey, settingValue: jsonEncode(_toJson())),
      );

  Map<String, Object?> _toJson() => <String, Object?>{
        'enabled': _enabled,
        'baseUrl': _baseUrl,
        'consentedOrigin': _consentedOrigin,
        'correctionModel': _correctionModel,
        'foldingModel': _foldingModel,
        'manualModels': _manualModels,
        'fetchedModels': _fetchedModels,
        'thresholds': _encodeThresholds(_thresholds),
      };

  static Map<String, Object?> _encodeThresholds(BatchThresholds thresholds) =>
      <String, Object?>{
        'l1Chars': thresholds.l1Chars,
        'l1Seconds': thresholds.l1Seconds,
        'l2Chars': thresholds.l2Chars,
        'l2Seconds': thresholds.l2Seconds,
        'l3Chars': thresholds.l3Chars,
        'l3Seconds': thresholds.l3Seconds,
      };

  static BatchThresholds _decodeThresholds(Object? value) {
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

  static String? _nonEmpty(Object? value) {
    if (value is! String) return null;
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static List<String> _stringList(Object? value) {
    if (value is! List) return const <String>[];
    return _dedupe(<String>[
      for (final Object? item in value)
        if (item is String) item,
    ]);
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
