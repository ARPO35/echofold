import 'dart:convert';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/domain/semantic_processing.dart';
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeTransport implements HttpTransport {
  Future<LlmHttpResponse> Function(LlmHttpRequest request) handler =
      (LlmHttpRequest request) async =>
          throw StateError('未配置响应');

  final List<LlmHttpRequest> requests = <LlmHttpRequest>[];

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) {
    requests.add(request);
    return handler(request);
  }
}

LlmHttpResponse _models(List<String> ids) => LlmHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      body: jsonEncode(<String, Object?>{
        'data': <Object?>[
          for (final String id in ids) <String, Object?>{'id': id},
        ],
      }),
    );

LlmHttpResponse _status(int status) =>
    LlmHttpResponse(statusCode: status, headers: const <String, String>{}, body: '{}');

Future<String?> _storedJson(EchoDatabase db) async {
  final SettingRow? row = await (db.select(db.settings)
        ..where((Settings table) => table.settingKey.equals(LlmSettings.storageKey)))
      .getSingleOrNull();
  return row?.settingValue;
}

void main() {
  late EchoDatabase db;
  late InMemorySecretStore secrets;
  late _FakeTransport transport;
  late LlmSettings settings;

  setUp(() async {
    db = EchoDatabase.inMemory();
    secrets = InMemorySecretStore();
    transport = _FakeTransport();
    settings = LlmSettings(
      db,
      secrets,
      client: LlmClient(transport: transport, retryDelays: const <Duration>[]),
    );
    await settings.load();
  });

  tearDown(() async {
    settings.dispose();
    await db.close();
  });

  group('加载与持久化', () {
    test('缺省值：关闭、默认阈值、无模型、无 Key', () {
      final ByokUiState state = settings.state.value;
      expect(state.enabled, isFalse);
      expect(state.baseUrl, '');
      expect(state.models, isEmpty);
      expect(state.hasKey, isFalse);
      expect(state.hostConsentGranted, isFalse);
      expect(settings.thresholds.l1Chars, defaultBatchThresholds.l1Chars);
      expect(settings.thresholds.l3Seconds, defaultBatchThresholds.l3Seconds);
    });

    test('保存规范化端点、角色与同意；JSON 不含 Key', () async {
      await settings.saveByok(
        baseUrl: 'https://API.Test/v1/',
        correctionModel: ' corr ',
        foldingModel: 'fold',
        apiKey: 'k1',
        enabled: true,
        hostConsent: true,
      );
      final ByokUiState state = settings.state.value;
      expect(state.baseUrl, 'https://api.test/v1');
      expect(state.enabled, isTrue);
      expect(state.hasKey, isTrue);
      expect(state.hostConsentGranted, isTrue);
      expect(state.correctionModel, 'corr');
      expect(state.foldingModel, 'fold');
      expect(settings.endpointIdentity, 'https://api.test:443/v1');

      final String raw = (await _storedJson(db))!;
      expect(raw.contains('k1'), isFalse);
      expect(raw.contains('apiKey'), isFalse);
      expect(await secrets.readApiKey(), 'k1');
    });

    test('空 Key 输入保留旧 Key', () async {
      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: 'k1',
        enabled: true,
        hostConsent: true,
      );
      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: '  ',
        enabled: true,
        hostConsent: true,
      );
      expect(await secrets.readApiKey(), 'k1');
      expect(settings.state.value.hasKey, isTrue);
    });

    test('非法 URL 与非法阈值不改动已保存值', () async {
      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: 'fold',
        apiKey: 'k1',
        enabled: true,
        hostConsent: true,
      );
      await expectLater(
        settings.saveByok(
          baseUrl: 'http://api.test/v1',
          correctionModel: 'other',
          foldingModel: null,
          apiKey: '',
          enabled: true,
          hostConsent: true,
        ),
        throwsA(isA<LlmSettingsException>()),
      );
      expect(settings.state.value.baseUrl, 'https://api.test/v1');
      expect(settings.state.value.correctionModel, 'corr');

      await expectLater(
        settings.setBatchThresholds(
          const BatchThresholds(
            l1Chars: 0,
            l1Seconds: 10,
            l2Chars: 300,
            l2Seconds: 60,
            l3Chars: 300,
            l3Seconds: 360,
          ),
        ),
        throwsA(isA<LlmSettingsException>()),
      );
      expect(settings.thresholds.l1Chars, 50);
    });

    test('启用但既无旧 Key 又无新 Key 被拒绝', () async {
      await expectLater(
        settings.saveByok(
          baseUrl: 'https://api.test/v1',
          correctionModel: 'corr',
          foldingModel: null,
          apiKey: '',
          enabled: true,
          hostConsent: true,
        ),
        throwsA(isA<LlmSettingsException>()),
      );
      expect(settings.state.value.enabled, isFalse);
    });

    test('阈值持久化并在重载后恢复；单项缺值回退默认', () async {
      await settings.setBatchThresholds(
        const BatchThresholds(
          l1Chars: 7,
          l1Seconds: 3,
          l2Chars: 40,
          l2Seconds: 5,
          l3Chars: 60,
          l3Seconds: 11,
        ),
      );
      await settings.load();
      expect(settings.thresholds.l1Chars, 7);
      expect(settings.thresholds.l3Seconds, 11);

      await db.into(db.settings).insertOnConflictUpdate(
            const SettingRow(
              settingKey: LlmSettings.storageKey,
              settingValue:
                  '{"thresholds":{"l1Chars":9,"l2Seconds":-1},"manualModels":["m9"]}',
            ),
          );
      await settings.load();
      expect(settings.thresholds.l1Chars, 9);
      expect(settings.thresholds.l2Seconds, defaultBatchThresholds.l2Seconds);
      expect(settings.thresholds.l3Chars, defaultBatchThresholds.l3Chars);
      expect(settings.state.value.models.single.id, 'm9');
    });

    test('损坏 JSON 不抛错并回到默认', () async {
      await db.into(db.settings).insertOnConflictUpdate(
            const SettingRow(
              settingKey: LlmSettings.storageKey,
              settingValue: 'not-json',
            ),
          );
      await settings.load();
      expect(settings.state.value.enabled, isFalse);
      expect(settings.thresholds.l1Chars, 50);
    });
  });

  group('同意与身份代次', () {
    test('更换主机或端口清除同意，同源保留', () async {
      await settings.saveByok(
        baseUrl: 'https://a.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: 'k',
        enabled: true,
        hostConsent: true,
      );
      expect(settings.state.value.hostConsentGranted, isTrue);

      await settings.saveByok(
        baseUrl: 'https://a.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: '',
        enabled: true,
        hostConsent: false,
      );
      expect(settings.state.value.hostConsentGranted, isTrue);

      await settings.saveByok(
        baseUrl: 'https://a.test:8443/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: '',
        enabled: true,
        hostConsent: false,
      );
      expect(settings.state.value.hostConsentGranted, isFalse);

      await settings.saveByok(
        baseUrl: 'https://b.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: '',
        enabled: true,
        hostConsent: false,
      );
      expect(settings.state.value.hostConsentGranted, isFalse);
    });

    test('改身份递增 generation，只改阈值不递增', () async {
      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: 'fold',
        apiKey: 'k',
        enabled: true,
        hostConsent: true,
      );
      final int saved = settings.generation;
      expect(saved, greaterThan(0));

      await settings.setBatchThresholds(settings.thresholds.copyWith(l1Chars: 8));
      expect(settings.generation, saved);
      expect(settings.revision.value, greaterThan(0));

      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr2',
        foldingModel: 'fold',
        apiKey: '',
        enabled: true,
        hostConsent: true,
      );
      expect(settings.generation, saved + 1);
    });

    test('角色模型按层返回；缺角色或关闭时不发对应层', () async {
      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: 'fold',
        apiKey: 'k',
        enabled: true,
        hostConsent: true,
      );
      expect(settings.modelFor(ProcessingStage.l1), 'corr');
      expect(settings.modelFor(ProcessingStage.l2), 'fold');
      expect(settings.modelFor(ProcessingStage.l3), 'fold');
      expect(settings.modelFor(ProcessingStage.title), 'fold');

      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: null,
        apiKey: '',
        enabled: true,
        hostConsent: true,
      );
      expect(settings.modelFor(ProcessingStage.l1), 'corr');
      expect(settings.modelFor(ProcessingStage.l2), isNull);
      expect(settings.modelFor(ProcessingStage.title), isNull);

      await settings.saveByok(
        baseUrl: 'https://api.test/v1',
        correctionModel: 'corr',
        foldingModel: 'fold',
        apiKey: '',
        enabled: false,
        hostConsent: true,
      );
      expect(settings.modelFor(ProcessingStage.l1), isNull);
    });
  });

  group('模型列表', () {
    Future<void> seedIdentity() => settings.saveByok(
          baseUrl: 'https://api.test/v1',
          correctionModel: 'corr',
          foldingModel: 'fold',
          apiKey: 'k',
          enabled: true,
          hostConsent: true,
        );

    test('拉取去重，手动条目优先保留手工来源', () async {
      await seedIdentity();
      transport.handler = (LlmHttpRequest request) async =>
          _models(<String>['m1', 'm2', 'm2', ' ']);
      await settings.fetchModels();
      expect(
        settings.state.value.models.map((ByokModelOption model) => model.id),
        <String>['m1', 'm2', 'corr', 'fold'],
      );

      await settings.addManualModel('m2');
      await settings.addManualModel('m3');
      final List<ByokModelOption> merged = settings.state.value.models;
      expect(merged.firstWhere((ByokModelOption model) => model.id == 'm2').manual, isTrue);
      expect(merged.any((ByokModelOption model) => model.id == 'm3'), isTrue);

      await settings.removeManualModel('m3');
      expect(
        settings.state.value.models.any((ByokModelOption model) => model.id == 'm3'),
        isFalse,
      );
      // 删除手工条目后，已拉取的 m2 仍在，但不再标记为手工来源。
      await settings.removeManualModel('m2');
      expect(
        settings.state.value.models
            .firstWhere((ByokModelOption model) => model.id == 'm2')
            .manual,
        isFalse,
      );
    });

    test('404 保留既有列表并可继续手动添加', () async {
      await seedIdentity();
      await settings.addManualModel('manual-only');
      transport.handler = (LlmHttpRequest request) async => _status(404);
      await settings.fetchModels();
      expect(settings.state.value.lastCheckFailure?.code, 'notFound');
      expect(
        settings.state.value.models
            .any((ByokModelOption model) => model.id == 'manual-only'),
        isTrue,
      );
      await settings.addManualModel('manual-2');
      expect(
        settings.state.value.models
            .any((ByokModelOption model) => model.id == 'manual-2'),
        isTrue,
      );
    });

    test('未配置端点或 Key 时提示且不请求', () async {
      await settings.fetchModels();
      expect(transport.requests, isEmpty);
      expect(settings.state.value.lastCheckFailure?.code, 'NOT_CONFIGURED');
    });
  });
}