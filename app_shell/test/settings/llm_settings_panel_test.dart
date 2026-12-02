import 'dart:convert';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/ui/settings/llm_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeTransport implements HttpTransport {
  Future<LlmHttpResponse> Function(LlmHttpRequest request) handler =
      (LlmHttpRequest request) async =>
          const LlmHttpResponse(statusCode: 404, headers: <String, String>{}, body: '{}');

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

void main() {
  late EchoDatabase db;
  late InMemorySecretStore secrets;
  late _FakeTransport transport;
  late LlmSettings settings;

  setUp(() {
    db = EchoDatabase.inMemory();
    secrets = InMemorySecretStore();
    transport = _FakeTransport();
    settings = LlmSettings(
      db,
      secrets,
      client: LlmClient(transport: transport, retryDelays: const <Duration>[]),
    );
  });

  tearDown(() async {
    settings.dispose();
    await db.close();
  });

  Future<void> mount(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LlmSettingsPanel(settings: settings),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> seedIdentity() => settings.saveByok(
        baseUrl: 'https://a.test/v1',
        correctionModel: 'corr',
        foldingModel: 'fold',
        apiKey: 'saved-key',
        enabled: true,
        hostConsent: true,
      );

  Future<void> mountSection(WidgetTester tester, LlmSettingsSection section) async {
    tester.view.physicalSize = const Size(1200, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LlmSettingsPanel(settings: settings, section: section),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('显示 BaseURL、Key、模型、角色与六项阈值', (WidgetTester tester) async {
    await seedIdentity();
    await mount(tester);

    expect(find.byKey(const Key('llm-base-url')), findsOneWidget);
    expect(find.byKey(const Key('llm-api-key')), findsOneWidget);
    expect(find.byKey(const Key('llm-fetch-models')), findsOneWidget);
    expect(find.byKey(const Key('llm-add-model')), findsOneWidget);
    expect(find.byKey(const Key('llm-correction-model')), findsOneWidget);
    expect(find.byKey(const Key('llm-folding-model')), findsOneWidget);
    for (final String key in <String>[
      'llm-threshold-l1-chars',
      'llm-threshold-l1-seconds',
      'llm-threshold-l2-chars',
      'llm-threshold-l2-seconds',
      'llm-threshold-l3-chars',
      'llm-threshold-l3-seconds',
    ]) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }
  });

  testWidgets('已保存密钥不回显，输入框为空且掩码', (WidgetTester tester) async {
    await seedIdentity();
    await mount(tester);

    final TextField keyField =
        tester.widget<TextField>(find.byKey(const Key('llm-api-key')));
    expect(keyField.controller?.text, isEmpty);
    expect(keyField.obscureText, isTrue);
    expect(find.text('已保存，留空保持不变'), findsOneWidget);
    expect(find.text('saved-key'), findsNothing);
  });

  testWidgets('合法输入保存 BaseURL、Key 与阈值', (WidgetTester tester) async {
    await mount(tester);

    await tester.enterText(
      find.byKey(const Key('llm-base-url')),
      'https://api.test/v1/',
    );
    await tester.enterText(find.byKey(const Key('llm-api-key')), 'k1');
    await tester.tap(find.byKey(const Key('llm-enabled')));
    await tester.tap(find.byKey(const Key('llm-consent')));
    await tester.enterText(
      find.byKey(const Key('llm-threshold-l1-chars')),
      '51',
    );
    await tester.ensureVisible(find.byKey(const Key('llm-save')));
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();

    final ByokUiState state = settings.state.value;
    expect(state.enabled, isTrue);
    expect(state.baseUrl, 'https://api.test/v1');
    expect(state.hostConsentGranted, isTrue);
    expect(settings.thresholds.l1Chars, 51);
    expect(settings.thresholds.l2Chars, defaultBatchThresholds.l2Chars);
    expect(await secrets.readApiKey(), 'k1');
    expect(find.text('已保存'), findsOneWidget);
  });

  testWidgets('非法阈值不提交且显示明确错误', (WidgetTester tester) async {
    await mount(tester);

    await tester.enterText(find.byKey(const Key('llm-base-url')), 'https://api.test/v1');
    await tester.enterText(find.byKey(const Key('llm-api-key')), 'k1');
    await tester.enterText(find.byKey(const Key('llm-threshold-l1-chars')), '0');
    await tester.ensureVisible(find.byKey(const Key('llm-save')));
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();

    expect(find.text('六项阈值都必须是正整数'), findsOneWidget);
    expect(settings.thresholds.l1Chars, defaultBatchThresholds.l1Chars);
    expect(settings.state.value.baseUrl, '');
    expect(await secrets.readApiKey(), isNull);
  });

  testWidgets('非法 URL 不提交且显示明确错误', (WidgetTester tester) async {
    await mount(tester);

    await tester.enterText(find.byKey(const Key('llm-base-url')), 'http://api.test/v1');
    await tester.enterText(find.byKey(const Key('llm-api-key')), 'k1');
    await tester.ensureVisible(find.byKey(const Key('llm-save')));
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();

    expect(find.text('端点必须是 HTTPS'), findsOneWidget);
    expect(settings.state.value.baseUrl, '');
    expect(await secrets.readApiKey(), isNull);
  });

  testWidgets('拉取模型与手动添加都进入列表', (WidgetTester tester) async {
    await seedIdentity();
    transport.handler = (LlmHttpRequest request) async => _models(<String>['m1', 'm2']);
    await mount(tester);

    await tester.tap(find.byKey(const Key('llm-fetch-models')));
    await tester.pumpAndSettle();
    expect(find.text('m1'), findsOneWidget);
    expect(find.text('m2'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('llm-manual-model')), 'm3');
    await tester.tap(find.byKey(const Key('llm-add-model')));
    await tester.pumpAndSettle();
    expect(find.text('m3'), findsOneWidget);
    expect(
      settings.state.value.models
          .any((ByokModelOption model) => model.id == 'm3' && model.manual),
      isTrue,
    );
  });

  testWidgets('配置不完整时列出缺失项，完整后显示已生效', (WidgetTester tester) async {
    await mount(tester);
    final Text before =
        tester.widget<Text>(find.byKey(const Key('llm-effective-status')));
    expect(before.data, contains('AI 处理未生效'));
    expect(before.data, contains('未启用分层 LLM 处理'));
    expect(before.data, contains('未保存 API Key'));

    await seedIdentity();
    await tester.pumpAndSettle();
    final Text after =
        tester.widget<Text>(find.byKey(const Key('llm-effective-status')));
    expect(after.data, contains('AI 处理已生效'));
  });

  testWidgets('更换主机后撤销文字离机同意', (WidgetTester tester) async {
    await seedIdentity();
    await mount(tester);

    final CheckboxListTile consentBefore =
        tester.widget<CheckboxListTile>(find.byKey(const Key('llm-consent')));
    expect(consentBefore.value, isTrue);

    await tester.enterText(
      find.byKey(const Key('llm-base-url')),
      'https://b.test/v1',
    );
    await tester.pumpAndSettle();
    final CheckboxListTile consentAfter =
        tester.widget<CheckboxListTile>(find.byKey(const Key('llm-consent')));
    expect(consentAfter.value, isFalse);

    await tester.ensureVisible(find.byKey(const Key('llm-save')));
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();
    expect(settings.state.value.baseUrl, 'https://b.test/v1');
    expect(settings.state.value.hostConsentGranted, isFalse);
  });

  testWidgets('LLM 接口子页只保存连接参数，保留既有角色与阈值', (WidgetTester tester) async {
    await seedIdentity();
    await mountSection(tester, LlmSettingsSection.connection);

    expect(find.byKey(const Key('llm-base-url')), findsOneWidget);
    expect(find.byKey(const Key('llm-correction-model')), findsNothing);
    expect(find.byKey(const Key('llm-threshold-l1-chars')), findsNothing);

    await tester.enterText(find.byKey(const Key('llm-base-url')), 'https://b.test/v1');
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();

    expect(settings.state.value.baseUrl, 'https://b.test/v1');
    expect(settings.state.value.correctionModel, 'corr');
    expect(settings.state.value.foldingModel, 'fold');
    expect(settings.thresholds.l1Chars, defaultBatchThresholds.l1Chars);
    expect(await secrets.readApiKey(), 'saved-key');
  });

  testWidgets('文本矫正子页只保存角色与阈值，保留端点与密钥', (WidgetTester tester) async {
    await seedIdentity();
    await mountSection(tester, LlmSettingsSection.correction);

    expect(find.byKey(const Key('llm-base-url')), findsNothing);
    expect(find.byKey(const Key('llm-correction-model')), findsOneWidget);
    expect(find.byKey(const Key('llm-threshold-l1-chars')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('llm-threshold-l1-chars')), '77');
    await tester.tap(find.byKey(const Key('llm-save')));
    await tester.pumpAndSettle();

    expect(settings.thresholds.l1Chars, 77);
    expect(settings.state.value.baseUrl, 'https://a.test/v1');
    expect(settings.state.value.hasKey, isTrue);
    expect(settings.state.value.hostConsentGranted, isTrue);
  });
}