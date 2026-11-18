import 'dart:convert';

import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// 单次回复脚本；可以是响应或传输失败。
final class _ScriptedTransport implements HttpTransport {
  _ScriptedTransport(this.replies);

  final List<Object> replies;
  final List<LlmHttpRequest> requests = <LlmHttpRequest>[];
  int _index = 0;

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) async {
    requests.add(request);
    final Object reply = replies[_index < replies.length ? _index : replies.length - 1];
    _index++;
    if (reply is TransportFailure) throw reply;
    return reply as LlmHttpResponse;
  }
}

LlmHttpResponse _ok(Map<String, Object?> payload) => LlmHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      body: jsonEncode(payload),
    );

LlmHttpResponse _status(int status) =>
    LlmHttpResponse(statusCode: status, headers: const <String, String>{}, body: '{}');

LlmHttpResponse _redirect(String location, {int status = 307}) => LlmHttpResponse(
      statusCode: status,
      headers: <String, String>{'location': location},
      body: '',
    );

LlmHttpResponse _chat(String content) => _ok(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'message': <String, Object?>{'content': content},
        },
      ],
    });

LlmClient _client(
  _ScriptedTransport transport, {
  List<Duration> retries = const <Duration>[Duration(seconds: 1), Duration(seconds: 2)],
  List<Duration>? sleeps,
}) =>
    LlmClient(
      transport: transport,
      retryDelays: retries,
      sleep: (Duration duration) async => sleeps?.add(duration),
    );

void main() {
  group('API 根与路径', () {
    test('拒绝明文、userinfo、查询和片段', () {
      for (final String raw in <String>[
        'http://api.test/v1',
        'https://user:pass@api.test/v1',
        'https://api.test/v1?x=1',
        'https://api.test/v1#frag',
        '',
      ]) {
        expect(
          () => ApiRoot.parse(raw),
          throwsA(isA<LlmFailure>()),
          reason: raw,
        );
      }
    });

    test('规范根去掉尾部斜杠且不重复补 /v1', () {
      final ApiRoot root = ApiRoot.parse('HTTPS://API.Test/v1/');
      expect(root.identity, 'https://api.test:443/v1');
      expect(root.endpoint('models').toString(), 'https://api.test/v1/models');
      expect(
        root.endpoint('chat/completions').toString(),
        'https://api.test/v1/chat/completions',
      );
    });
  });

  group('模型列表', () {
    test('解析 data[].id 并忽略空项', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        _ok(<String, Object?>{
          'data': <Object?>[
            <String, Object?>{'id': 'm1'},
            <String, Object?>{'id': ' '},
            <String, Object?>{'id': 'm2'},
          ],
        }),
      ]);
      final List<String> ids = await _client(transport).listModels(
        root: ApiRoot.parse('https://api.test/v1'),
        apiKey: 'secret-key',
      );
      expect(ids, <String>['m1', 'm2']);
      expect(transport.requests.single.uri.toString(), 'https://api.test/v1/models');
    });

    test('404 返回 notFound 且不重试', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[_status(404)]);
      await expectLater(
        _client(transport).listModels(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'secret-key',
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.notFound,
          ),
        ),
      );
      expect(transport.requests.length, 1);
    });
  });

  group('聊天完成与重试', () {
    test('401 不重试且错误文案不含 Key', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[_status(401)]);
      final List<Duration> sleeps = <Duration>[];
      LlmFailure? failure;
      try {
        await _client(transport, sleeps: sleeps).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'super-secret-key',
          model: 'm1',
          messages: const <ChatMessage>[
            ChatMessage(role: 'user', content: '你好'),
          ],
        );
      } on LlmFailure catch (error) {
        failure = error;
      }
      expect(failure, isNotNull);
      expect(failure!.code, LlmFailureCode.unauthorized);
      expect(failure.toString().contains('super-secret-key'), isFalse);
      expect(transport.requests.length, 1);
      expect(sleeps, isEmpty);
      expect(transport.requests.single.headers['authorization'], 'Bearer super-secret-key');
    });

    test('429 与 5xx 各自按 1s/2s 退避，最多两次普通重试', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        _status(429),
        _status(503),
        _chat('好的'),
      ]);
      final List<Duration> sleeps = <Duration>[];
      final String content = await _client(transport, sleeps: sleeps).complete(
        root: ApiRoot.parse('https://api.test/v1'),
        apiKey: 'k',
        model: 'm1',
        messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
      );
      expect(content, '好的');
      expect(transport.requests.length, 3);
      expect(sleeps, <Duration>[const Duration(seconds: 1), const Duration(seconds: 2)]);
    });

    test('超时重试一次后成功；连续超时终态失败', () async {
      final _ScriptedTransport once = _ScriptedTransport(<Object>[
        const TransportFailure(timeout: true),
        _chat('好的'),
      ]);
      final List<Duration> sleeps = <Duration>[];
      expect(
        await _client(once, sleeps: sleeps).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        '好的',
      );
      expect(sleeps, <Duration>[const Duration(seconds: 1)]);

      final _ScriptedTransport always = _ScriptedTransport(<Object>[
        const TransportFailure(timeout: true),
        const TransportFailure(timeout: true),
        const TransportFailure(timeout: true),
      ]);
      await expectLater(
        _client(always).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.timeout,
          ),
        ),
      );
      expect(always.requests.length, 3);
    });

    test('网络失败不重试', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        const TransportFailure(timeout: false),
      ]);
      await expectLater(
        _client(transport).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.network,
          ),
        ),
      );
      expect(transport.requests.length, 1);
    });

    test('非 JSON 与缺少 choices 都报 invalidResponse', () async {
      final _ScriptedTransport broken = _ScriptedTransport(<Object>[
        const LlmHttpResponse(statusCode: 200, headers: <String, String>{}, body: 'not json'),
      ]);
      await expectLater(
        _client(broken).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(isA<LlmFailure>()),
      );

      final _ScriptedTransport empty = _ScriptedTransport(<Object>[_ok(<String, Object?>{})]);
      await expectLater(
        _client(empty).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.invalidResponse,
          ),
        ),
      );
    });
  });

  group('重定向', () {
    test('同源根内 HTTPS 跳转保留 Authorization 与正文', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        _redirect('https://api.test/v1/chat/completions2'),
        _chat('好的'),
      ]);
      final String content = await _client(transport).complete(
        root: ApiRoot.parse('https://api.test/v1'),
        apiKey: 'k',
        model: 'm1',
        messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
      );
      expect(content, '好的');
      expect(transport.requests.length, 2);
      expect(
        transport.requests.last.uri.toString(),
        'https://api.test/v1/chat/completions2',
      );
      expect(transport.requests.last.headers['authorization'], 'Bearer k');
      expect(transport.requests.last.body, isNotNull);
    });

    test('跨主机、跨端口与降级都在发送前拒绝', () async {
      final _ScriptedTransport crossHost = _ScriptedTransport(<Object>[
        _redirect('https://other.test/v1/chat/completions'),
      ]);
      await expectLater(
        _client(crossHost).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.redirectCrossOrigin,
          ),
        ),
      );
      expect(crossHost.requests.length, 1);

      final _ScriptedTransport crossPort = _ScriptedTransport(<Object>[
        _redirect('https://api.test:8443/v1/chat/completions'),
      ]);
      await expectLater(
        _client(crossPort).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(isA<LlmFailure>()),
      );
      expect(crossPort.requests.length, 1);

      final _ScriptedTransport downgrade = _ScriptedTransport(<Object>[
        _redirect('http://api.test/v1/chat/completions'),
      ]);
      await expectLater(
        _client(downgrade).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.httpsRequired,
          ),
        ),
      );
      expect(downgrade.requests.length, 1);
    });

    test('跳转超出原 API 根被拒绝', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        _redirect('https://api.test/other'),
      ]);
      await expectLater(
        _client(transport).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.redirectCrossOrigin,
          ),
        ),
      );
      expect(transport.requests.length, 1);
    });

    test('超过三次跳转报 tooManyRedirects', () async {
      final _ScriptedTransport transport = _ScriptedTransport(<Object>[
        _redirect('https://api.test/v1/a'),
        _redirect('https://api.test/v1/b'),
        _redirect('https://api.test/v1/c'),
        _redirect('https://api.test/v1/d'),
      ]);
      await expectLater(
        _client(transport).complete(
          root: ApiRoot.parse('https://api.test/v1'),
          apiKey: 'k',
          model: 'm1',
          messages: const <ChatMessage>[ChatMessage(role: 'user', content: '你好')],
        ),
        throwsA(
          isA<LlmFailure>().having(
            (LlmFailure failure) => failure.code,
            'code',
            LlmFailureCode.tooManyRedirects,
          ),
        ),
      );
      expect(transport.requests.length, 4);
    });
  });
}