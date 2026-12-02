import 'dart:convert';

import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/domain/semantic_processing.dart';
import 'package:echofold_app/intelligence/llm_client.dart';
import 'package:echofold_app/intelligence/prompt_contract.dart';
import 'package:flutter_test/flutter_test.dart';

SemanticInput _input(String segmentId, String text) => SemanticInput(
      segmentId: segmentId,
      source: SourceVersionRef(
        sourceId: segmentId,
        versionId: '$segmentId:v1',
        sourceKind: SourceKind.finalSource,
      ),
      text: text,
      readyAtUtcMs: 1000,
      capturedEndMs: 2000,
    );

SemanticBatch _batch(
  ProcessingStage stage,
  List<SemanticInput> inputs, {
  String sessionId = 's1',
}) =>
    SemanticBatch(
      sessionId: sessionId,
      layer: stage,
      inputs: inputs,
      model: 'model',
      promptVersion: promptVersionFor(stage),
      idempotencyKey: 'job-${stage.name}',
      userInitiated: false,
      endpointIdentity: 'https://api.test:443/v1',
    );

PromptRequest _requestFor(
  SemanticBatch batch, {
  List<PromptUnit>? units,
  String? overrideText,
}) {
  final List<PromptUnit> resolved = units ??
      <PromptUnit>[
        for (int index = 0; index < batch.inputs.length; index++)
          PromptUnit(
            inputIndex: index,
            segmentId: batch.inputs[index].segmentId,
            text: overrideText ?? batch.inputs[index].text,
            start: 0,
            end: (overrideText ?? batch.inputs[index].text).length,
          ),
      ];
  return PromptRequest(
    layer: batch.layer,
    sessionId: batch.sessionId,
    sourceSet: batch.sourceSet,
    units: resolved,
  );
}

Map<String, Object?> _echo(PromptRequest request) => <String, Object?>{
      'sourceVersions': request.sourceSet.toJson(),
      'sourceSetHash': request.sourceSetHash,
    };

String _json(Map<String, Object?> payload) => jsonEncode(payload);

Matcher _throwsCode(String code) => throwsA(
      isA<PromptContractFailure>().having(
        (PromptContractFailure failure) => failure.code,
        'code',
        code,
      ),
    );

void main() {
  group('L1 操作应用', () {
    test('未覆盖区间原样保留，标注操作替换来源范围', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '啊好的我们使用SQLite数据库')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'operations': <Object?>[
              <String, Object?>{'type': 'deduplicate', 'start': 0, 'end': 1, 'text': ''},
              <String, Object?>{'type': 'keep', 'start': 1, 'end': 7, 'text': '好的我们使用'},
              <String, Object?>{'type': 'recognition', 'start': 7, 'end': 13, 'text': 'SQLite'},
            ],
          },
        ],
      });
      final List<ParsedUnit> parsed = parseBatchResponse(body: body, request: request);
      expect(parsed.single.text, '好的我们使用SQLite数据库');
      final List<SemanticOutput> outputs = assembleBatchOutputs(
        batch: batch,
        units: request.units,
        parsed: parsed,
      );
      expect(outputs.single.segmentId, 'seg1');
      expect(outputs.single.text, '好的我们使用SQLite数据库');
    });

    test('keep 改变原文被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'operations': <Object?>[
              <String, Object?>{'type': 'keep', 'start': 0, 'end': 2, 'text': '改写'},
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('KEEP_CHANGED'),
      );
    });

    test('重叠、越界与空区间都被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '一二三四五')],
      );
      final PromptRequest request = _requestFor(batch);

      String bodyWith(List<Map<String, Object?>> operations) => _json(<String, Object?>{
            ..._echo(request),
            'outputs': <Object?>[
              <String, Object?>{'segmentId': 'seg1', 'operations': operations},
            ],
          });

      expect(
        () => parseBatchResponse(
          body: bodyWith(<Map<String, Object?>>[
            <String, Object?>{'type': 'formalize', 'start': 0, 'end': 2, 'text': '甲'},
            <String, Object?>{'type': 'formalize', 'start': 1, 'end': 3, 'text': '乙'},
          ]),
          request: request,
        ),
        _throwsCode('OVERLAP'),
      );
      expect(
        () => parseBatchResponse(
          body: bodyWith(<Map<String, Object?>>[
            <String, Object?>{'type': 'formalize', 'start': 3, 'end': 9, 'text': '甲'},
          ]),
          request: request,
        ),
        _throwsCode('INVALID_RANGE'),
      );
      expect(
        () => parseBatchResponse(
          body: bodyWith(<Map<String, Object?>>[
            <String, Object?>{'type': 'formalize', 'start': 2, 'end': 2, 'text': '插入'},
          ]),
          request: request,
        ),
        _throwsCode('INVALID_RANGE'),
      );
    });

    test('操作范围切在代理对上被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '𝄞好')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'operations': <Object?>[
              <String, Object?>{'type': 'keep', 'start': 1, 'end': 3, 'text': '好'},
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('INVALID_BOUNDARY'),
      );
    });

    test('未声明的操作类型被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'operations': <Object?>[
              <String, Object?>{'type': 'summarize', 'start': 0, 'end': 2, 'text': '概括'},
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('OPERATION_TYPE'),
      );
    });

    test('删除全部内容得到空结果被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '啊嗯')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'operations': <Object?>[
              <String, Object?>{'type': 'deduplicate', 'start': 0, 'end': 2, 'text': '  '},
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('EMPTY_OUTPUT'),
      );
    });

    test('切片结果按偏移顺序拼回整段', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final List<PromptUnit> units = <PromptUnit>[
        const PromptUnit(
          inputIndex: 0,
          segmentId: 'seg1',
          text: '数据',
          start: 0,
          end: 2,
        ),
        const PromptUnit(
          inputIndex: 0,
          segmentId: 'seg1',
          text: '库管理',
          start: 2,
          end: 5,
        ),
      ];
      final List<SemanticOutput> outputs = assembleBatchOutputs(
        batch: batch,
        units: units,
        parsed: const <ParsedUnit>[
          ParsedUnit(text: '数据'),
          ParsedUnit(text: '库管理'),
        ],
      );
      expect(outputs.single.text, '数据库管理');
    });
  });

  group('来源回显与顶层结构', () {
    test('来源版本顺序或哈希不一致整批拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String wrongOrder = _json(<String, Object?>{
        'sourceVersions': request.sourceSet.toJson(),
        'sourceSetHash': 'deadbeef',
        'outputs': <Object?>[
          <String, Object?>{'segmentId': 'seg1', 'operations': <Object?>[]},
        ],
      });
      expect(
        () => parseBatchResponse(body: wrongOrder, request: request),
        _throwsCode('SOURCE_ECHO'),
      );
    });

    test('顶层多余键被拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[],
        'extra': true,
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('SCHEMA_KEYS'),
      );
    });

    test('输出数量与顺序必须和来源一一对应', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '甲'), _input('seg2', '乙')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{'segmentId': 'seg2', 'operations': <Object?>[]},
          <String, Object?>{'segmentId': 'seg1', 'operations': <Object?>[]},
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('SEGMENT_MISMATCH'),
      );
    });
  });

  group('L2/L3 引用校验', () {
    test('引用越界整批拒绝', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l2,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final PromptRequest request = _requestFor(batch);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'statements': <Object?>[
              <String, Object?>{
                'text': '数据库管理',
                'citations': <Object?>[
                  <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 99},
                ],
              },
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: body, request: request),
        _throwsCode('CITATION_RANGE'),
      );
    });

    test('引用必须非空且指向本来源', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l2,
        <SemanticInput>[_input('seg1', '甲乙')],
      );
      final PromptRequest request = _requestFor(batch);
      String bodyWith(Map<String, Object?> statement) => _json(<String, Object?>{
            ..._echo(request),
            'outputs': <Object?>[
              <String, Object?>{'segmentId': 'seg1', 'statements': <Object?>[statement]},
            ],
          });
      expect(
        () => parseBatchResponse(
          body: bodyWith(<String, Object?>{'text': '要点', 'citations': <Object?>[]}),
          request: request,
        ),
        _throwsCode('CITATIONS_TYPE'),
      );
      expect(
        () => parseBatchResponse(
          body: bodyWith(<String, Object?>{
            'text': '要点',
            'citations': <Object?>[
              <String, Object?>{'sourceIndex': 1, 'start': 0, 'end': 1},
            ],
          }),
          request: request,
        ),
        _throwsCode('CITATION_SOURCE'),
      );
    });

    test('切片引用换算回完整来源偏移并合并语句', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l2,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final List<PromptUnit> units = <PromptUnit>[
        const PromptUnit(
          inputIndex: 0,
          segmentId: 'seg1',
          text: '数据',
          start: 0,
          end: 2,
        ),
        const PromptUnit(
          inputIndex: 0,
          segmentId: 'seg1',
          text: '库管理',
          start: 2,
          end: 5,
        ),
      ];
      final PromptRequest request = _requestFor(batch, units: units);
      final String body = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'statements': <Object?>[
              <String, Object?>{
                'text': '数据',
                'citations': <Object?>[
                  <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 2},
                ],
              },
            ],
          },
          <String, Object?>{
            'segmentId': 'seg1',
            'statements': <Object?>[
              <String, Object?>{
                'text': '库管理',
                'citations': <Object?>[
                  <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 3},
                ],
              },
            ],
          },
        ],
      });
      final List<ParsedUnit> parsed = parseBatchResponse(body: body, request: request);
      final List<SemanticOutput> outputs = assembleBatchOutputs(
        batch: batch,
        units: units,
        parsed: parsed,
      );
      expect(outputs.single.text, '数据\n库管理');
      expect(outputs.single.citations.length, 2);
      expect(outputs.single.citations[0].start, 0);
      expect(outputs.single.citations[0].end, 2);
      expect(outputs.single.citations[1].start, 2);
      expect(outputs.single.citations[1].end, 5);
    });
  });

  group('标题输出', () {
    test('单产物、会话 ID 与引用校验', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.title,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final PromptRequest request = _requestFor(batch);
      final String ok = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 's1',
            'text': '数据库管理',
            'citations': <Object?>[
              <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 2},
            ],
          },
        ],
      });
      final List<ParsedUnit> parsed = parseBatchResponse(body: ok, request: request);
      final List<SemanticOutput> outputs = assembleBatchOutputs(
        batch: batch,
        units: request.units,
        parsed: parsed,
      );
      expect(outputs.single.segmentId, 's1');
      expect(outputs.single.text, '数据库管理');

      final String wrongSession = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 's2',
            'text': '标题',
            'citations': <Object?>[
              <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 1},
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: wrongSession, request: request),
        _throwsCode('SEGMENT_MISMATCH'),
      );
    });
  });

  group('提示词', () {
    test('消息包含有序来源与哈希，不出现缺口字面量', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final PromptRequest request = _requestFor(batch);
      final List<ChatMessage> messages = buildMessages(request);
      expect(messages.length, 2);
      expect(messages.first.role, 'system');
      expect(messages.last.role, 'user');
      final String payload = messages.last.content;
      expect(payload.contains(request.sourceSetHash), isTrue);
      expect(payload.contains('数据库管理'), isTrue);
      expect(payload.contains('...'), isFalse);
      final List<ChatMessage> repair = buildMessages(request, repairCode: 'OVERLAP');
      expect(repair.length, 3);
      expect(repair.last.content.contains('OVERLAP'), isTrue);
    });

    test('字素切片优先在标点后断开', () {
      const String text = '第一句。第二句。第三句。';
      final int end = naturalSliceEnd(text, 0, 6);
      expect(end, 4);
      expect(isGraphemeBoundary(text, end), isTrue);
    });
  });

  group('响应包裹', () {
    test('Markdown 代码围栏包裹的 JSON 可解析且正文反引号原样保留', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l2,
        <SemanticInput>[_input('seg1', '使用 USE test 选择数据库')],
      );
      final PromptRequest request = _requestFor(batch);
      final String payload = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'statements': <Object?>[
              <String, Object?>{
                'text': '通过 `USE test;` 选择数据库',
                'citations': <Object?>[
                  <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 2},
                ],
              },
            ],
          },
        ],
      });
      final List<ParsedUnit> parsed = parseBatchResponse(
        body: '```json\n$payload\n```',
        request: request,
      );
      expect(parsed.single.statements.single.text, '通过 `USE test;` 选择数据库');
    });

    test('前后说明文字包裹的 JSON 可解析', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String payload = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{'segmentId': 'seg1', 'operations': <Object?>[]},
        ],
      });
      final List<ParsedUnit> parsed = parseBatchResponse(
        body: '以下是结果：\n$payload\n（完）',
        request: request,
      );
      expect(parsed.single.text, '原文');
    });

    test('真正非 JSON 的响应仍报 INVALID_JSON，不被包裹兼容吞掉', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      expect(
        () => parseBatchResponse(body: '抱歉，我无法完成该请求。', request: request),
        _throwsCode('INVALID_JSON'),
      );
      expect(
        () => parseBatchResponse(body: '```json\n{"sourceVersions": [}\n```', request: request),
        _throwsCode('INVALID_JSON'),
      );
    });

    test('围栏内仍执行哈希与偏移校验，不因兼容包裹而放宽', () {
      final SemanticBatch l1Batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest l1Request = _requestFor(l1Batch);
      final String wrongHash = _json(<String, Object?>{
        'sourceVersions': l1Request.sourceSet.toJson(),
        'sourceSetHash': 'deadbeef',
        'outputs': <Object?>[
          <String, Object?>{'segmentId': 'seg1', 'operations': <Object?>[]},
        ],
      });
      expect(
        () => parseBatchResponse(body: '```json\n$wrongHash\n```', request: l1Request),
        _throwsCode('SOURCE_ECHO'),
      );

      final SemanticBatch l2Batch = _batch(
        ProcessingStage.l2,
        <SemanticInput>[_input('seg1', '数据库管理')],
      );
      final PromptRequest l2Request = _requestFor(l2Batch);
      final String outOfRange = _json(<String, Object?>{
        ..._echo(l2Request),
        'outputs': <Object?>[
          <String, Object?>{
            'segmentId': 'seg1',
            'statements': <Object?>[
              <String, Object?>{
                'text': '要点',
                'citations': <Object?>[
                  <String, Object?>{'sourceIndex': 0, 'start': 0, 'end': 99},
                ],
              },
            ],
          },
        ],
      });
      expect(
        () => parseBatchResponse(body: '```json\n$outOfRange\n```', request: l2Request),
        _throwsCode('CITATION_RANGE'),
      );
    });

    test('多个对象或多段围栏被明确拒绝，不静默取首', () {
      final SemanticBatch batch = _batch(
        ProcessingStage.l1,
        <SemanticInput>[_input('seg1', '原文')],
      );
      final PromptRequest request = _requestFor(batch);
      final String one = _json(<String, Object?>{
        ..._echo(request),
        'outputs': <Object?>[
          <String, Object?>{'segmentId': 'seg1', 'operations': <Object?>[]},
        ],
      });
      const String other = '{"note":"示例"}';
      // 两个裸对象拼接。
      expect(
        () => parseBatchResponse(body: '$other\n$one', request: request),
        _throwsCode('INVALID_JSON'),
      );
      // 前言含花括号的示例对象，再跟真实结果。
      expect(
        () => parseBatchResponse(body: '示例 $other，结果：\n$one', request: request),
        _throwsCode('INVALID_JSON'),
      );
      // 两段代码围栏。
      expect(
        () => parseBatchResponse(
          body: '```json\n$other\n```\n```json\n$one\n```',
          request: request,
        ),
        _throwsCode('INVALID_JSON'),
      );
      // 围栏外又追加一个对象。
      expect(
        () => parseBatchResponse(body: '```json\n$one\n```\n$other', request: request),
        _throwsCode('INVALID_JSON'),
      );
    });
  });
}