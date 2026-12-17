/// OpenAI 兼容 BYOK 客户端：HTTPS 根校验、受限重定向、有界重试与脱敏失败。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

enum LlmFailureCode {
  httpsRequired,
  redirectCrossOrigin,
  tooManyRedirects,
  timeout,
  network,
  unauthorized,
  forbidden,
  rateLimited,
  serverError,
  notFound,
  invalidResponse,
}

/// 端点失败；[message] 只用于界面提示，不含敏感内容。
final class LlmFailure implements Exception {
  const LlmFailure(this.code, this.message, {this.statusCode});

  final LlmFailureCode code;
  final String message;
  final int? statusCode;

  @override
  String toString() =>
      'LlmFailure(${code.name}${statusCode == null ? '' : ', $statusCode'}): $message';
}

final class ChatMessage {
  const ChatMessage({required this.role, required this.content});

  final String role;
  final String content;

  Map<String, Object?> toJson() => <String, Object?>{
        'role': role,
        'content': content,
      };
}

final class LlmHttpRequest {
  const LlmHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

final class LlmHttpResponse {
  const LlmHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;
  final Map<String, String> headers;
  final String body;
}

/// 传输层失败；[timeout] 决定是否进入普通重试。
final class TransportFailure implements Exception {
  const TransportFailure({required this.timeout});

  final bool timeout;

  @override
  String toString() => 'TransportFailure(timeout: $timeout)';
}

abstract interface class HttpTransport {
  Future<LlmHttpResponse> send(LlmHttpRequest request);
}

/// 基于 Dio 的传输；禁用自动重定向，超时 15s 连接 / 45s 响应。
final class DioHttpTransport implements HttpTransport {
  DioHttpTransport({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: LlmClient.connectTimeout,
                receiveTimeout: LlmClient.receiveTimeout,
                followRedirects: false,
                validateStatus: (int? _) => true,
                responseType: ResponseType.plain,
              ),
            );

  final Dio _dio;

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) async {
    try {
      final Response<dynamic> response = await _dio.request<dynamic>(
        request.uri.toString(),
        data: request.body,
        options: Options(method: request.method, headers: request.headers),
      );
      return LlmHttpResponse(
        statusCode: response.statusCode ?? 0,
        headers: <String, String>{
          for (final MapEntry<String, List<String>> entry
              in response.headers.map.entries)
            if (entry.value.isNotEmpty)
              entry.key.toLowerCase(): entry.value.first,
        },
        body: response.data is String ? response.data! as String : '',
      );
    } on DioException catch (error) {
      throw TransportFailure(
        timeout: error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.sendTimeout ||
            error.type == DioExceptionType.receiveTimeout,
      );
    }
  }
}

/// 规范 API 根：HTTPS、无 userinfo/查询/片段，路径去掉尾部斜杠。
final class ApiRoot {
  ApiRoot._(this.uri);

  final Uri uri;

  factory ApiRoot.parse(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '请填写 HTTPS 端点');
    }
    final Uri? parsed = Uri.tryParse(trimmed);
    if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点是无效的 HTTPS 地址');
    }
    if (parsed.scheme.toLowerCase() != 'https') {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点必须是 HTTPS');
    }
    if (parsed.userInfo.isNotEmpty) {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点不能包含用户名或密码');
    }
    if (parsed.hasQuery || parsed.hasFragment) {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点不能包含查询参数或片段');
    }
    if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点端口非法');
    }
    String path = parsed.path;
    while (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path == '/') path = '';
    return ApiRoot._(
      Uri(
        scheme: 'https',
        host: parsed.host.toLowerCase(),
        port: parsed.hasPort ? parsed.port : null,
        path: path,
      ),
    );
  }

  int get port => uri.port;

  String get origin => 'https://${uri.host}:$port';

  String get identity => '$origin${uri.path}';

  Uri endpoint(String relativePath) => uri.replace(
        path: uri.path.isEmpty ? '/$relativePath' : '${uri.path}/$relativePath',
        query: null,
        fragment: null,
      );
}

/// 结构化聊天完成客户端；所有请求共享来源校验、重定向限制与重试预算。
final class LlmClient {
  LlmClient({
    required this.transport,
    this.retryDelays = const <Duration>[
      Duration(seconds: 1),
      Duration(seconds: 2),
    ],
    Future<void> Function(Duration)? sleep,
  }) : _sleep = sleep ?? ((Duration duration) => Future<void>.delayed(duration));

  static const Duration connectTimeout = Duration(seconds: 15);
  static const Duration receiveTimeout = Duration(seconds: 45);
  static const int maxRedirects = 3;

  final HttpTransport transport;
  final List<Duration> retryDelays;
  final Future<void> Function(Duration) _sleep;

  /// 拉取兼容模型列表；只返回非空 ID，去重交给调用方。
  Future<List<String>> listModels({
    required ApiRoot root,
    required String apiKey,
  }) async {
    final LlmHttpResponse response = await _sendFollowingRedirects(
      root: root,
      relativePath: 'models',
      method: 'GET',
      apiKey: apiKey,
      body: null,
    );
    _throwForStatus(response);
    final Object? decoded = _decodeJson(response.body);
    final Object? raw =
        decoded is Map ? (decoded['data'] ?? decoded['models']) : decoded;
    if (raw is! List) {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '模型列表格式不兼容');
    }
    final List<String> ids = <String>[];
    for (final Object? item in raw) {
      if (item is Map) {
        final Object? id = item['id'];
        if (id is String && id.trim().isNotEmpty) ids.add(id.trim());
      } else if (item is String && item.trim().isNotEmpty) {
        ids.add(item.trim());
      }
    }
    return ids;
  }

  Future<String> complete({
    required ApiRoot root,
    required String apiKey,
    required String model,
    required List<ChatMessage> messages,
  }) async {
    final String body = jsonEncode(<String, Object?>{
      'model': model,
      'messages': messages.map((ChatMessage message) => message.toJson()).toList(),
      'stream': false,
    });
    final LlmHttpResponse response = await _sendFollowingRedirects(
      root: root,
      relativePath: 'chat/completions',
      method: 'POST',
      apiKey: apiKey,
      body: body,
    );
    _throwForStatus(response);
    final Object? decoded = _decodeJson(response.body);
    if (decoded is! Map) {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '端点响应不是 JSON 对象');
    }
    final Object? choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '端点响应缺少 choices');
    }
    final Object? first = choices.first;
    if (first is! Map) {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '端点响应格式不兼容');
    }
    final Object? message = first['message'];
    final Object? content = message is Map ? message['content'] : first['text'];
    final String? text = _contentText(content);
    if (text == null || text.trim().isEmpty) {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '端点响应正文为空');
    }
    return text;
  }

  /// 按 1s/2s 退避重试 429、超时与 5xx；401/403 与其它状态立即返回。
  Future<LlmHttpResponse> _sendWithRetries(LlmHttpRequest request) async {
    int attempt = 0;
    while (true) {
      final bool canRetry = attempt < retryDelays.length;
      try {
        final LlmHttpResponse response = await transport.send(request);
        if (!_isRetryableStatus(response.statusCode) || !canRetry) {
          return response;
        }
      } on TransportFailure catch (failure) {
        if (!failure.timeout) {
          throw const LlmFailure(LlmFailureCode.network, '网络不可用，未发送请求');
        }
        if (!canRetry) {
          throw const LlmFailure(LlmFailureCode.timeout, '端点响应超时');
        }
      }
      await _sleep(retryDelays[attempt]);
      attempt++;
    }
  }

  /// 手动跟随重定向：每跳先校验，越界或降级在发送前拒绝。
  Future<LlmHttpResponse> _sendFollowingRedirects({
    required ApiRoot root,
    required String relativePath,
    required String method,
    required String apiKey,
    required String? body,
  }) async {
    Uri uri = root.endpoint(relativePath);
    String currentMethod = method;
    String? currentBody = body;
    for (int redirects = 0;; redirects++) {
      final LlmHttpResponse response = await _sendWithRetries(
        LlmHttpRequest(
          method: currentMethod,
          uri: uri,
          headers: <String, String>{
            'authorization': 'Bearer $apiKey',
            'accept': 'application/json',
            if (currentBody != null) 'content-type': 'application/json',
          },
          body: currentBody,
        ),
      );
      if (!_isRedirect(response.statusCode)) return response;
      if (redirects >= maxRedirects) {
        throw const LlmFailure(LlmFailureCode.tooManyRedirects, '端点重定向次数过多');
      }
      final String? location = response.headers['location'];
      if (location == null || location.trim().isEmpty) {
        throw const LlmFailure(LlmFailureCode.invalidResponse, '端点重定向缺少 Location');
      }
      final Uri next = uri.resolve(location.trim());
      _checkRedirect(root, next);
      uri = next;
      if (response.statusCode == 303) {
        currentMethod = 'GET';
        currentBody = null;
      }
    }
  }

  void _checkRedirect(ApiRoot root, Uri next) {
    if (next.scheme.toLowerCase() != 'https') {
      throw const LlmFailure(LlmFailureCode.httpsRequired, '端点重定向到非 HTTPS，已拒绝');
    }
    if (next.userInfo.isNotEmpty) {
      throw const LlmFailure(
          LlmFailureCode.redirectCrossOrigin, '端点重定向包含凭据信息，已拒绝');
    }
    if (next.host.toLowerCase() != root.uri.host || next.port != root.port) {
      throw const LlmFailure(
          LlmFailureCode.redirectCrossOrigin, '端点重定向到其他主机或端口，已拒绝');
    }
    final String base = root.uri.path;
    final String path = next.path;
    if (!(base.isEmpty || path == base || path.startsWith('$base/'))) {
      throw const LlmFailure(
          LlmFailureCode.redirectCrossOrigin, '端点重定向超出原 API 根，已拒绝');
    }
  }

  void _throwForStatus(LlmHttpResponse response) {
    final int status = response.statusCode;
    if (status >= 200 && status < 300) return;
    if (status == 401) {
      throw const LlmFailure(LlmFailureCode.unauthorized, '鉴权失败（401）', statusCode: 401);
    }
    if (status == 403) {
      throw const LlmFailure(LlmFailureCode.forbidden, '没有访问权限（403）', statusCode: 403);
    }
    if (status == 404) {
      throw const LlmFailure(
          LlmFailureCode.notFound, '端点不存在或不支持该接口（404）', statusCode: 404);
    }
    if (status == 429) {
      throw const LlmFailure(LlmFailureCode.rateLimited, '端点限流（429）', statusCode: 429);
    }
    if (status >= 500) {
      throw LlmFailure(
          LlmFailureCode.serverError, '端点服务异常（$status）', statusCode: status);
    }
    throw LlmFailure(LlmFailureCode.invalidResponse, '端点返回 $status', statusCode: status);
  }

  static bool _isRetryableStatus(int status) => status == 429 || status >= 500;

  static bool _isRedirect(int status) =>
      status == 301 || status == 302 || status == 303 || status == 307 || status == 308;

  static Object? _decodeJson(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      throw const LlmFailure(LlmFailureCode.invalidResponse, '端点响应不是 JSON');
    }
  }

  static String? _contentText(Object? content) {
    if (content is String) return content;
    if (content is List) {
      final StringBuffer buffer = StringBuffer();
      for (final Object? part in content) {
        if (part is Map && part['text'] is String) {
          buffer.write(part['text']! as String);
        }
      }
      final String joined = buffer.toString();
      return joined.isEmpty ? null : joined;
    }
    return null;
  }
}
