/// BYOK 密钥存储边界；本文件不提供明文数据库、日志或导出实现。
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 密钥读写接口；实现不得把密钥写入 `toString`、日志、drift 或导出模型。
abstract interface class SecretStore {
  Future<String?> readApiKey();

  Future<void> writeApiKey(String apiKey);
}

/// 基于 `flutter_secure_storage` 的默认实现。
final class SecureStorageSecretStore implements SecretStore {
  SecureStorageSecretStore({
    FlutterSecureStorage? storage,
    this.keyName = defaultKeyName,
  }) : _storage = storage ?? const FlutterSecureStorage();

  static const String defaultKeyName = 'echofold.byok.api_key';

  final FlutterSecureStorage _storage;
  final String keyName;

  @override
  Future<String?> readApiKey() => _storage.read(key: keyName);

  @override
  Future<void> writeApiKey(String apiKey) {
    if (apiKey.isEmpty) {
      throw ArgumentError.value(apiKey, 'apiKey', '密钥不能为空');
    }
    return _storage.write(key: keyName, value: apiKey);
  }

  @override
  String toString() => 'SecureStorageSecretStore(keyName: $keyName)';
}

/// 仅用于测试与内存装配的密钥存储。
final class InMemorySecretStore implements SecretStore {
  InMemorySecretStore({String? initialApiKey}) : _apiKey = initialApiKey;

  String? _apiKey;

  @override
  Future<String?> readApiKey() async => _apiKey;

  @override
  Future<void> writeApiKey(String apiKey) async {
    if (apiKey.isEmpty) {
      throw ArgumentError.value(apiKey, 'apiKey', '密钥不能为空');
    }
    _apiKey = apiKey;
  }

  @override
  String toString() => 'InMemorySecretStore(hasKey: ${_apiKey != null})';
}
