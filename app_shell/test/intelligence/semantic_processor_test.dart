import 'dart:async';
import 'dart:convert';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/semantic_projection.dart';
import 'package:echofold_app/data/semantic_store.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/llm_settings.dart';
import 'package:echofold_app/intelligence/semantic_processor.dart';
import 'package:echofold_app/intelligence/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// 可推进的假时钟；只在测试显式推进时触发已安排的唤醒。
final class _FakeClock implements ProcessingClock {
  _FakeClock(this.value);

  int value;
  _Scheduled? _scheduled;

  @override
  int nowUtcMs() => value;

  @override
  void schedule(Duration delay, void Function() callback) {
    _scheduled = _Scheduled(value + delay.inMilliseconds, callback);
  }

  @override
  void cancelSchedule() {
    _scheduled = null;
  }

  void advance(Duration duration) {
    value += duration.inMilliseconds;
    final _Scheduled? due = _scheduled;
    if (due != null && due.dueMs <= value) {
      _scheduled = null;
      due.callback();
    }
  }
}

final class _Scheduled {
  const _Scheduled(this.dueMs, this.callback);

  final int dueMs;
  final void Function() callback;
}

typedef _Responder = Future<LlmHttpResponse> Function(Map<String, Object?> payload);

/// 记录发往模型的批 JSON；响应由测试注入。
final class _Transport implements HttpTransport {
  _Transport(this.responder);

  _Responder responder;
  final List<Map<String, Object?>> payloads = <Map<String, Object?>>[];
  final List<LlmHttpRequest> requests = <LlmHttpRequest>[];

  @override
  Future<LlmHttpResponse> send(LlmHttpRequest request) async {
    requests.add(request);
    final Map<String, Object?> body =
        (jsonDecode(request.body!) as Map).cast<String, Object?>();
    final List<Object?> messages = body['messages']! as List<Object?>;
    final Map<String, Object?> lastMessage =
        (messages.last! as Map).cast<String, Object?>();
    final Map<String, Object?> payload =
        (jsonDecode(lastMessage['content']! as String) as Map)
            .cast<String, Object?>();
    payloads.add(payload);
    return responder(payload);
  }
}

LlmHttpResponse _chatResponse(Map<String, Object?> payload) => LlmHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      body: jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'message': <String, Object?>{'content': jsonEncode(payload)},
          },
        ],
      }),
    );

/// 模拟提供商把结构化结果包进 Markdown 代码围栏的响应。
LlmHttpResponse _fencedChatResponse(Map<String, Object?> payload) => LlmHttpResponse(
      statusCode: 200,
      headers: const <String, String>{},
      body: jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'message': <String, Object?>{
              'content': '```json\n${jsonEncode(payload)}\n```',
            },
          },
        ],
      }),
    );

Map<String, Object?> _autoPayload(Map<String, Object?> payload) {
  final String task = payload['task']! as String;
  final List<Object?> sources = payload['sources']! as List<Object?>;
  final Map<String, Object?> echo = <String, Object?>{
    'sourceVersions': payload['sourceVersions'],
    'sourceSetHash': payload['sourceSetHash'],
  };
  switch (task) {
    case 'l1':
      return <String, Object?>{
        ...echo,
        'outputs': <Object?>[
          for (final Object? source in sources)
            <String, Object?>{
              'segmentId': (source! as Map)['segmentId'],
              'operations': <Object?>[],
            },
        ],
      };
    case 'l2':
    case 'l3':
      return <String, Object?>{
        ...echo,
        'outputs': <Object?>[
          for (final Object? source in sources)
            <String, Object?>{
              'segmentId': (source! as Map)['segmentId'],
              'statements': <Object?>[
                <String, Object?>{
                  'text': '$task:${((source as Map)['text']! as String).length}',
                  'citations': <Object?>[
                    <String, Object?>{
                      'sourceIndex': source['sourceIndex'],
                      'start': 0,
                      'end': 1,
                    },
                  ],
                },
              ],
            },
        ],
      };
    case 'title':
      return <String, Object?>{
        ...echo,
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': payload['sessionId'],
            'text': '会话标题',
            'citations': <Object?>[
              <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 1},
            ],
          },
        ],
      };
  }
  throw StateError('未知任务：$task');
}

LlmHttpResponse _status(int status) =>
    LlmHttpResponse(statusCode: status, headers: const <String, String>{}, body: '{}');

void main() {
  late EchoDatabase db;
  late SemanticStore store;
  late InMemorySecretStore secrets;
  late _Transport transport;
  late LlmSettings settings;
  late _FakeClock clock;
  late SemanticProcessor processor;

  Future<void> seedSession() => db.into(db.sessions).insert(
        const SessionRow(
          id: 's1',
          placeholderTitle: '录音 2026-11-18',
          createdAtUtc: 1000,
          state: 'IDLE',
          durationMs: 0,
          gapCount: 0,
          audioBytes: 0,
        ),
      );

  Future<void> seedText({
    required String segmentId,
    required int ordinal,
    required String text,
    required int readyAtUtcMs,
    int capturedEndMs = 1000,
  }) async {
    await db.into(db.segments).insert(
          SegmentRow(
            id: segmentId,
            sessionId: 's1',
            ordinal: ordinal,
            kind: 'TEXT',
            sourceFinalIds: jsonEncode(<String>['final-$segmentId']),
            capturedStartMs: capturedEndMs - 1000,
            capturedEndMs: capturedEndMs,
            chunkIds: jsonEncode(<String>['chunk-1']),
          ),
        );
    await db.into(db.versions).insert(
          VersionRow(
            id: '$segmentId:v0',
            segmentId: segmentId,
            kind: 'ASR',
            layer: 0,
            text$: text,
            createdAtUtc: readyAtUtcMs,
            finalizedAtUtc: readyAtUtcMs,
            captureStartMs: capturedEndMs - 1000,
            captureEndMs: capturedEndMs,
            sourceVersions: '[]',
          ),
        );
  }

  Future<void> seedGap({
    required String segmentId,
    required int ordinal,
    int capturedStartMs = 1000,
    int capturedEndMs = 2000,
  }) =>
      db.into(db.segments).insert(
            SegmentRow(
              id: segmentId,
              sessionId: 's1',
              ordinal: ordinal,
              kind: 'GAP',
              sourceFinalIds: '[]',
              capturedStartMs: capturedStartMs,
              capturedEndMs: capturedEndMs,
              chunkIds: '[]',
              gapReason: 'ASR_OVERLOAD',
            ),
          );

  Future<void> notify() async {
    db.notifySemanticChange();
    await processor.settle();
  }

  Future<void> waitFor(bool Function() predicate) async {
    for (int index = 0; index < 400; index++) {
      if (predicate()) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('条件未在预期轮次内成立');
  }

  Future<SemanticSnapshot> snapshot() => SemanticProjection(db).load('s1');

  List<String> tasks() => <String>[
        for (final Map<String, Object?> payload in transport.payloads)
          payload['task']! as String,
      ];

  Future<void> configure({
    String? correction = 'corr',
    String? folding = 'fold',
    required BatchThresholds thresholds,
  }) async {
    await settings.saveByok(
      baseUrl: 'https://api.test/v1',
      correctionModel: correction,
      foldingModel: folding,
      apiKey: '',
      enabled: true,
      hostConsent: true,
    );
    await settings.setBatchThresholds(thresholds);
  }

  const BatchThresholds defaults = BatchThresholds(
    l1Chars: 50,
    l1Seconds: 10,
    l2Chars: 300,
    l2Seconds: 60,
    l3Chars: 300,
    l3Seconds: 360,
  );

  setUp(() async {
    db = EchoDatabase.inMemory();
    await seedSession();
    store = SemanticStore(db);
    secrets = InMemorySecretStore(initialApiKey: 'k');
    transport = _Transport(
      (Map<String, Object?> payload) async => _chatResponse(_autoPayload(payload)),
    );
    settings = LlmSettings(
      db,
      secrets,
      client: LlmClient(transport: transport, retryDelays: const <Duration>[]),
    );
    await settings.saveByok(
      baseUrl: 'https://api.test/v1',
      correctionModel: 'corr',
      foldingModel: 'fold',
      apiKey: 'k',
      enabled: true,
      hostConsent: true,
    );
    await settings.setBatchThresholds(defaults);
    clock = _FakeClock(1000000);
    processor = SemanticProcessor(store: store, settings: settings, clock: clock);
    await processor.start();
  });

  tearDown(() async {
    await processor.dispose();
    settings.dispose();
    await db.close();
  });

  test('50 字整点不发，51 字立即只发一次', () async {
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 25,
      readyAtUtcMs: clock.value,
    );
    await seedText(
      segmentId: 'seg2',
      ordinal: 1,
      text: '字' * 25,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(transport.payloads, isEmpty);

    await seedText(
      segmentId: 'seg3',
      ordinal: 2,
      text: '字',
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks(), <String>['l1']);
    expect((transport.payloads.single['sources']! as List<Object?>).length, 3);
  });

  test('等待恰好 10 秒不发，超过 1 毫秒才发', () async {
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 5,
      readyAtUtcMs: clock.value - 10000,
    );
    await notify();
    expect(transport.payloads, isEmpty);

    clock.advance(const Duration(milliseconds: 1));
    await processor.settle();
    expect(tasks(), <String>['l1']);
  });

  test('GAP 不计字数、不进 payload，也不跨缺口合批', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '甲甲甲',
      readyAtUtcMs: clock.value,
    );
    await seedGap(segmentId: 'gap1', ordinal: 1);
    await seedText(
      segmentId: 'seg2',
      ordinal: 2,
      text: '乙乙乙',
      readyAtUtcMs: clock.value,
      capturedEndMs: 3000,
    );
    await notify();
    expect(transport.payloads.length, 2);
    for (final Map<String, Object?> payload in transport.payloads) {
      expect((payload['sources']! as List<Object?>).length, 1);
      expect(jsonEncode(payload).contains('...'), isFalse);
    }
    expect(
      jsonEncode(transport.payloads).contains('gap1'),
      isFalse,
    );
  });

  test('L1 提交后 L2 才可入队，L2 提交即产生折叠产物', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 1000,
        l3Seconds: 1000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks(), <String>['l1', 'l2']);
    final SemanticSnapshot before = await snapshot();
    expect(before.chains.single.l1Text, '数据库管理');
    expect(before.chains.single.l2Text, 'l2:5');
  });

  test('L3 任务进行中保留有效 L2', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 1,
        l3Seconds: 1000,
      ),
    );
    Completer<LlmHttpResponse>? l3Completion;
    transport.responder = (Map<String, Object?> payload) async {
      if (payload['task'] == 'l3') {
        l3Completion = Completer<LlmHttpResponse>();
        final Map<String, Object?> l3Payload = payload;
        return l3Completion!.future.then(
          (LlmHttpResponse _) => _chatResponse(_autoPayload(l3Payload)),
        );
      }
      return _chatResponse(_autoPayload(payload));
    };
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    db.notifySemanticChange();
    await waitFor(() => l3Completion != null);

    final SemanticSnapshot during = await snapshot();
    expect(during.chains.single.l2Text, 'l2:5');
    expect(during.chains.single.l3Text, isNull);

    l3Completion!.complete(_status(200));
    await processor.settle();
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l3Text, isNotNull);
  });

  test('冲刷把未达阈值内容一路送到末层并生成标题', () async {
    await configure(thresholds: defaults);
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await processor.flush('s1', throughCapturedMs: 1000);
    expect(tasks(), containsAllInOrder(<String>['l1', 'title', 'l2', 'l3']));
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l3Text, isNotNull);
    final TitleRow? title = await (db.select(db.titles)
          ..where((Titles table) => table.sessionId.equals('s1')))
        .getSingleOrNull();
    expect(title?.latestTitle, '会话标题');
  });

  test('flush 水位只处理 capturedEndMs 及以前的输入', () async {
    await configure(thresholds: defaults);
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '甲甲甲甲甲',
      readyAtUtcMs: clock.value,
      capturedEndMs: 1000,
    );
    await seedText(
      segmentId: 'seg2',
      ordinal: 1,
      text: '乙乙乙乙乙',
      readyAtUtcMs: clock.value,
      capturedEndMs: 2000,
    );
    await processor.flush('s1', throughCapturedMs: 1000);
    expect(tasks(), containsAllInOrder(<String>['l1', 'title', 'l2', 'l3']));
    for (final Map<String, Object?> payload in transport.payloads) {
      expect(
        (payload['sources']! as List<Object?>)
            .any((Object? source) => (source! as Map)['segmentId'] == 'seg2'),
        isFalse,
      );
    }
    final SemanticSnapshot after = await snapshot();
    expect(after.chains[0].l1Text, isNotNull);
    expect(after.chains[1].l1Text, isNull);
  });

  test('无折叠模型时不发 L2/L3/标题，只发 L1', () async {
    await configure(
      correction: 'corr',
      folding: null,
      thresholds: defaults,
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await processor.flush('s1', throughCapturedMs: 1000);
    expect(tasks(), <String>['l1']);
  });

  test('两个角色都空时不发任何请求', () async {
    await configure(
      correction: null,
      folding: null,
      thresholds: defaults,
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();
    await processor.flush('s1', throughCapturedMs: 1000);
    expect(transport.payloads, isEmpty);
  });

  test('ASR 过载暂停后台任务，恢复后继续', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    processor.setAsrOverloaded(true);
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(transport.payloads, isEmpty);

    processor.setAsrOverloaded(false);
    await processor.settle();
    expect(tasks(), <String>['l1']);
  });

  test('配置变更时丢弃在途结果并标记 CONFIG_CHANGED', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    Completer<LlmHttpResponse>? pending;
    transport.responder = (Map<String, Object?> payload) async {
      if (pending == null) {
        pending = Completer<LlmHttpResponse>();
        final Map<String, Object?> l1Payload = payload;
        return pending!.future.then(
          (LlmHttpResponse _) => _chatResponse(_autoPayload(l1Payload)),
        );
      }
      return _chatResponse(_autoPayload(payload));
    };
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    db.notifySemanticChange();
    await waitFor(() => pending != null);

    await settings.saveByok(
      baseUrl: 'https://api.test/v1',
      correctionModel: 'corr2',
      foldingModel: 'fold',
      apiKey: '',
      enabled: true,
      hostConsent: true,
    );
    pending!.complete(_status(200));
    await processor.settle();

    final List<JobRow> rows = await db.select(db.jobs).get();
    expect(rows.single.state, 'FAILED');
    expect(rows.single.errorCategory, 'CONFIG_CHANGED');
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text, isNull);
  });

  test('401 终态失败后显式重试成功', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    int calls = 0;
    transport.responder = (Map<String, Object?> payload) async {
      calls++;
      if (calls == 1) return _status(401);
      return _chatResponse(_autoPayload(payload));
    };
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();
    final List<JobRow> failed = await db.select(db.jobs).get();
    expect(failed.single.state, 'FAILED');
    expect(failed.single.errorCategory, 'unauthorized');
    expect((await snapshot()).chains.single.l1Text, isNull);

    await processor.retry('s1', 'seg1');
    await processor.settle();
    expect((await snapshot()).chains.single.l1Text, '数据库管理');
  });

  test('标题在稳定 L1 超过 300 字后生成，新增量不足不重复', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    for (int index = 0; index < 3; index++) {
      await seedText(
        segmentId: 'seg$index',
        ordinal: index,
        text: '字' * 150,
        readyAtUtcMs: clock.value,
      );
    }
    await notify();
    expect(tasks(), <String>['l1', 'title']);
    final List<ArtifactRow> titleArtifacts = await (db.select(db.artifacts)
          ..where((Artifacts table) => table.layer.equals(4)))
        .get();
    expect(titleArtifacts.length, 1);
    expect(titleArtifacts.single.state, 'READY');

    await seedText(
      segmentId: 'seg3',
      ordinal: 3,
      text: '字' * 10,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks(), <String>['l1', 'title', 'l1']);
    // 来源增长后旧标题被标记失效，但新增量不足 300 字，不再产生新标题产物。
    final List<ArtifactRow> afterSmallGrowth = await (db.select(db.artifacts)
          ..where((Artifacts table) => table.layer.equals(4)))
        .get();
    expect(afterSmallGrowth.length, 1);

    await seedText(
      segmentId: 'seg4',
      ordinal: 4,
      text: '字' * 301,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks().where((task) => task == 'l1').length, 3);
    expect(tasks().where((task) => task == 'title').length, 2);
  });

  test('标题少于 300 字时普通扫描不触发', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 200,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks(), <String>['l1']);
  });

  test('L2 长源按不超过 500 字的自然单元投递并合并语句', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 1200,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks(), containsAllInOrder(<String>['l1', 'title', 'l2']));
    final List<Object?> sources = transport.payloads
        .lastWhere((payload) => payload['task'] == 'l2')['sources']! as List<Object?>;
    expect(sources.length, 3);
    expect(
      sources.map((Object? source) => ((source! as Map)['text']! as String).length),
      <int>[500, 500, 200],
    );
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l2Text, 'l2:500\nl2:500\nl2:200');
  });

  test('单源超过 6000 单位时按连续区间分片，全片有效才提交', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 7000,
      readyAtUtcMs: clock.value,
    );
    await notify();
    expect(tasks().toSet(), <String>{'l1', 'title'});
    expect(
      transport.payloads
          .where((Map<String, Object?> payload) => payload['task'] == 'l1')
          .map((Map<String, Object?> payload) =>
              ((payload['sources']! as List<Object?>).single as Map)['text'])
          .map((Object? text) => (text! as String).length),
      <int>[6000, 1000],
    );
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text?.length, 7000);
  });

  test('分片请求任一失败则整段不提交', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 100000,
        l2Seconds: 100000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    int calls = 0;
    transport.responder = (Map<String, Object?> payload) async {
      calls++;
      if (calls == 2) return _status(401);
      return _chatResponse(_autoPayload(payload));
    };
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '字' * 7000,
      readyAtUtcMs: clock.value,
    );
    await notify();
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text, isNull);
    final List<JobRow> rows = await db.select(db.jobs).get();
    expect(rows.single.state, 'FAILED');
  });

  test('提供商以代码围栏返回时，L1/L2 仍提交且段视图不再标记失败', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    transport.responder = (Map<String, Object?> payload) async =>
        _fencedChatResponse(_autoPayload(payload));
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();

    expect(tasks(), <String>['l1', 'l2']);
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text, '数据库管理');
    expect(after.chains.single.l2Text, 'l2:5');
    final List<SegmentView> views =
        SemanticProjection(db).segmentViews(after);
    expect(views.single.processingFailed, isFalse);
    expect(views.single.visibleText, 'l2:5');
    final List<JobRow> jobs = await db.select(db.jobs).get();
    expect(jobs.every((JobRow job) => job.state == 'SUCCEEDED'), isTrue);
  });

  test('一次通知后 L1 提交即进入 L2，L2 提交即进入 L3', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 1,
        l3Seconds: 1000,
      ),
    );
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '数据库管理',
      readyAtUtcMs: clock.value,
    );
    await notify();

    expect(tasks(), <String>['l1', 'l2', 'l3']);
    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text, '数据库管理');
    expect(after.chains.single.l2Text, isNotNull);
    expect(after.chains.single.l3Text, isNotNull);
    expect(
      (await db.select(db.jobs).get())
          .every((JobRow job) => job.state == 'SUCCEEDED'),
      isTrue,
      reason: '相邻层应在同一轮内依次提交，不得留下重复或卡住的任务',
    );
  });

  test('请求期间来源变化：旧批作废，新来源随后自动重新处理', () async {
    await configure(
      thresholds: const BatchThresholds(
        l1Chars: 1,
        l1Seconds: 1000,
        l2Chars: 1,
        l2Seconds: 1000,
        l3Chars: 100000,
        l3Seconds: 100000,
      ),
    );
    Completer<LlmHttpResponse>? inFlight;
    transport.responder = (Map<String, Object?> payload) async {
      if (payload['task'] == 'l1' && inFlight == null) {
        inFlight = Completer<LlmHttpResponse>();
        final Map<String, Object?> captured = payload;
        return inFlight!.future.then(
          (LlmHttpResponse _) => _chatResponse(_autoPayload(captured)),
        );
      }
      return _chatResponse(_autoPayload(payload));
    };
    await seedText(
      segmentId: 'seg1',
      ordinal: 0,
      text: '旧文字',
      readyAtUtcMs: clock.value,
    );
    db.notifySemanticChange();
    await waitFor(() => inFlight != null);

    await TranscriptStore(db).saveRecognition(
      segmentId: 'seg1',
      text: '新文字。',
      modelId: 'm',
      modelVersion: '1',
      start: 0,
      end: 1000,
      createdAt: clock.value + 1000,
    );
    expect((await snapshot()).chains.single.l1Text, isNull);

    inFlight!.complete(_status(200));
    await processor.settle();

    final SemanticSnapshot after = await snapshot();
    expect(after.chains.single.l1Text, '新文字。');
    expect(
      after.chains.single.l2Text,
      isNotNull,
      reason: '新 L1 提交后下一轮应及时进入 L2',
    );
    final List<JobRow> jobs = await db.select(db.jobs).get();
    expect(jobs.any((JobRow job) => job.state == 'SUPERSEDED'), isTrue);
    expect(jobs.any((JobRow job) => job.state == 'SUCCEEDED'), isTrue);
    final List<Map<String, Object?>> l1Payloads = <Map<String, Object?>>[
      for (final Map<String, Object?> payload in transport.payloads)
        if (payload['task'] == 'l1') payload,
    ];
    expect(l1Payloads.last['sources'], isNotNull);
    expect(
      jsonEncode(l1Payloads.last).contains('新文字。'),
      isTrue,
      reason: '重新规划必须基于新来源，而不是旧快照',
    );
  });
}