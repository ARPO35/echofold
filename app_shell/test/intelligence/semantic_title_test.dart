import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:echofold_app/intelligence/semantic_processor.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/semantic_fixture.dart';

final class _Clock implements ProcessingClock {
  @override
  int nowUtcMs() => 1000000;

  @override
  void schedule(Duration delay, void Function() callback) {}

  @override
  void cancelSchedule() {}
}

final class _Transport implements HttpTransport {
  _Transport(this.responder);

  Future<LlmHttpResponse> Function(Map<String, Object?> payload) responder;
  final List<Map<String, Object?>> payloads = <Map<String, Object?>>[];

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) async {
    final Map<String, Object?> body =
        (jsonDecode(request.body!) as Map).cast<String, Object?>();
    final List<Object?> messages = body['messages']! as List<Object?>;
    final Map<String, Object?> last =
        (messages.last! as Map).cast<String, Object?>();
    final Map<String, Object?> payload =
        (jsonDecode(last['content']! as String) as Map).cast<String, Object?>();
    payloads.add(payload);
    return responder(payload);
  }
}

LlmHttpResponse _titleResponse(Map<String, Object?> payload, String text) =>
    LlmHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      body: jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'message': <String, Object?>{
              'content': jsonEncode(<String, Object?>{
                'sourceVersions': payload['sourceVersions'],
                'sourceSetHash': payload['sourceSetHash'],
                'outputs': <Object?>[
                  <String, Object?>{
                    'segmentId': payload['sessionId'],
                    'text': text,
                    'citations': <Object?>[
                      <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 1},
                    ],
                  },
                ],
              }),
            },
          },
        ],
      }),
    );

void main() {
  late EchoDatabase db;
  late SemanticStore store;
  late _Transport transport;
  late LlmSettings settings;
  late SemanticProcessor processor;
  late String titleText;

  setUp(() async {
    db = EchoDatabase.inMemory();
    store = SemanticStore(db);
    titleText = '手动标题';
    transport = _Transport((Map<String, Object?> payload) async {
      if (payload['task'] != 'title') {
        return const LlmHttpResponse(statusCode: 500, headers: <String, String>{}, body: '{}');
      }
      return _titleResponse(payload, titleText);
    });
    settings = LlmSettings(
      db,
      InMemorySecretStore(initialApiKey: 'k'),
      client: LlmClient(transport: transport, retryDelays: const <Duration>[]),
    );
    processor = SemanticProcessor(store: store, settings: settings, clock: _Clock());
  });

  tearDown(() async {
    await processor.dispose();
    settings.dispose();
    await db.close();
  });

  Future<void> configure() async {
    await settings.saveByok(
      baseUrl: 'https://api.test/v1',
      correctionModel: 'corr',
      foldingModel: 'fold',
      apiKey: 'k',
      enabled: true,
      hostConsent: true,
    );
    await processor.start();
  }

  test('未配置或未启用 AI 时不出网络请求并返回可见原因', () async {
    await processor.start();
    final String? reason = await processor.generateTitle('s1');
    expect(reason, isNotNull);
    expect(reason, contains('未'));
    expect(transport.payloads, isEmpty);
  });

  test('无文本会话返回可见原因且不发请求', () async {
    await configure();
    await db.customStatement(
      "INSERT INTO sessions (id, placeholder_title, created_at_utc, state) VALUES ('empty', '录音', 1, 'IDLE')",
    );
    final String? reason = await processor.generateTitle('empty');
    expect(reason, '该会话还没有转写文字，无法生成标题。');
    expect(transport.payloads, isEmpty);
  });

  test('低于自动阈值的有效 L1 也能手动生成并写回正确会话', () async {
    await seedSemanticChain(db, session: 's1');
    await configure();
    // seedSemanticChain 的 L1 只有短文本，远低于自动标题 300 字阈值。
    final String? reason = await processor.generateTitle('s1');
    expect(reason, isNull);
    expect(transport.payloads.single['task'], 'title');
    expect(transport.payloads.single['sessionId'], 's1');
    final List<QueryRow> rows = await db.customSelect(
      'SELECT session_id, latest_title FROM titles',
    ).get();
    expect(rows, hasLength(1));
    expect(rows.single.read<String>('session_id'), 's1');
    expect(rows.single.read<String>('latest_title'), '手动标题');
  });

  test('已有标题可重新生成并更新同一会话', () async {
    await seedSemanticChain(db, session: 's1');
    await configure();
    expect(await processor.generateTitle('s1'), isNull);
    titleText = '第二标题';
    expect(await processor.generateTitle('s1'), isNull);
    final List<QueryRow> rows = await db.customSelect(
      'SELECT latest_title FROM titles WHERE session_id = ?',
      variables: <Variable<Object>>[Variable<String>('s1')],
    ).get();
    expect(rows.single.read<String>('latest_title'), '第二标题');
  });

  test('远端失败返回可见原因、保留失败任务且不写标题', () async {
    await seedSemanticChain(db, session: 's1');
    await configure();
    transport.responder = (Map<String, Object?> payload) async =>
        const LlmHttpResponse(statusCode: 401, headers: <String, String>{}, body: '{}');

    final String? reason = await processor.generateTitle('s1');
    expect(reason, isNotNull);
    expect(reason, isNotEmpty);
    final List<QueryRow> titles = await db.customSelect('SELECT * FROM titles').get();
    expect(titles, isEmpty);
    final List<QueryRow> jobs = await db.customSelect(
      "SELECT state, error_category FROM jobs WHERE layer = 4",
    ).get();
    expect(jobs, hasLength(1));
    expect(jobs.single.read<String>('state'), 'FAILED');
    expect(jobs.single.read<String>('error_category'), isNotNull);
  });

  test('标题响应被代码围栏包裹时仍正常写入', () async {
    await seedSemanticChain(db, session: 's1');
    await configure();
    transport.responder = (Map<String, Object?> payload) async {
      final LlmHttpResponse bare = _titleResponse(payload, titleText);
      final Map<String, Object?> envelope =
          (jsonDecode(bare.body) as Map).cast<String, Object?>();
      final List<Object?> choices = envelope['choices']! as List<Object?>;
      final Map<String, Object?> first =
          (choices.single! as Map).cast<String, Object?>();
      final Map<String, Object?> message =
          (first['message']! as Map).cast<String, Object?>();
      return LlmHttpResponse(
        statusCode: 200,
        headers: const <String, String>{},
        body: jsonEncode(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'message': <String, Object?>{
                'content': '```json\n${message['content']}\n```',
              },
            },
          ],
        }),
      );
    };

    expect(await processor.generateTitle('s1'), isNull);
    final List<QueryRow> rows = await db.customSelect(
      'SELECT latest_title FROM titles WHERE session_id = ?',
      variables: <Variable<Object>>[Variable<String>('s1')],
    ).get();
    expect(rows.single.read<String>('latest_title'), titleText);
  });
}
