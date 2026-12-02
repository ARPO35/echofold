/// 提示词合同：批请求构造、响应解析与客户端结构校验。
///
/// 这一层不懂网络也不写数据库：它只把一次请求要投递的有序来源变成 JSON，
/// 并把模型返回的 JSON 逐项校验成可提交的 [SemanticOutput]。结构合法不等于语义正确，
/// 这里只做可机械判定的范围、字素边界、来源回显与顺序检查。
library;

import 'dart:convert';

import 'package:flutter/widgets.dart' show StringCharacters;

import '../domain/models.dart';
import '../domain/semantic_processing.dart';
import 'llm_client.dart';

/// 提示词合同版本；进入任务幂等材料，任何提示词语义变化都必须提升。
const String promptContractVersion = 'echofold.prompt.v1';

/// 每层独立版本号，避免不同层共享同一幂等材料。
String promptVersionFor(ProcessingStage stage) =>
    '$promptContractVersion.${stage.name}';

/// 结构化响应未通过客户端校验；[code] 可进入失败类别与一次修复提示。
final class PromptContractFailure implements Exception {
  const PromptContractFailure(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PromptContractFailure($code): $message';
}

/// 一个实际投递的正文单元；切片时 [start]/[end] 是它在完整来源中的偏移。
final class PromptUnit {
  const PromptUnit({
    required this.inputIndex,
    required this.segmentId,
    required this.text,
    required this.start,
    required this.end,
  });

  /// 批内输入下标；响应引用与产物合并都按它对齐。
  final int inputIndex;
  final String segmentId;

  /// 本次实际发送的正文（可能是完整来源或其中一个连续切片）。
  final String text;

  /// 在完整来源正文中的 UTF-16 半开区间。
  final int start;
  final int end;

  Map<String, Object?> toJson() => <String, Object?>{
        'segmentId': segmentId,
        'sourceIndex': inputIndex,
        'start': start,
        'text': text,
      };
}

/// 一次请求：有序全集来源 + 本次实际发送的正文单元。
final class PromptRequest {
  PromptRequest({
    required this.layer,
    required this.sessionId,
    required this.sourceSet,
    required List<PromptUnit> units,
  }) : units = List<PromptUnit>.unmodifiable(units);

  final ProcessingStage layer;
  final String sessionId;
  final SourceSet sourceSet;
  final List<PromptUnit> units;

  String get sourceSetHash => sourceSet.hash;

  bool get isTitle => layer == ProcessingStage.title;

  Map<String, Object?> toJson() => <String, Object?>{
        'task': layer.name,
        'promptVersion': promptVersionFor(layer),
        'sessionId': sessionId,
        'sourceVersions': sourceSet.toJson(),
        'sourceSetHash': sourceSetHash,
        'sources': units.map((PromptUnit unit) => unit.toJson()).toList(),
      };
}

/// 一条折叠语句；引用已换算回完整来源正文的偏移。
final class PromptStatement {
  const PromptStatement({required this.text, required this.citations});

  final String text;
  final List<SemanticCitation> citations;
}

/// 一个正文单元校验后的结果。
final class ParsedUnit {
  const ParsedUnit({required this.text, this.statements = const <PromptStatement>[]});

  /// L1 为应用操作后的正文；标题为标题文字；L2/L3 为空串。
  final String text;

  /// L2/L3/标题的语句；L1 为空。
  final List<PromptStatement> statements;
}

/// 组装发往模型的聊天消息；[repairCode] 用于唯一一次格式修复，不含原文。
List<ChatMessage> buildMessages(PromptRequest request, {String? repairCode}) {
  final List<ChatMessage> messages = <ChatMessage>[
    ChatMessage(role: 'system', content: _systemPrompt(request.layer)),
    ChatMessage(role: 'user', content: jsonEncode(request.toJson())),
  ];
  if (repairCode != null) {
    messages.add(
      ChatMessage(
        role: 'system',
        content: '上一次响应未通过结构校验（$repairCode）。'
            '请重新只输出符合要求的 JSON，不要解释。',
      ),
    );
  }
  return messages;
}

/// 解析并校验一次响应；任何一项不合法都抛出 [PromptContractFailure]。
List<ParsedUnit> parseBatchResponse({
  required String body,
  required PromptRequest request,
}) {
  final Map<String, Object?> root = _asMap(_decode(body), '响应');
  _requireExactKeys(
    root,
    const <String>{'sourceVersions', 'sourceSetHash', 'outputs'},
    '响应顶层',
  );
  _verifyEcho(root, request);

  final Object? outputsRaw = root['outputs'];
  if (outputsRaw is! List) {
    throw const PromptContractFailure('OUTPUT_TYPE', 'outputs 必须是数组');
  }
  if (request.isTitle) {
    if (outputsRaw.length != 1) {
      throw const PromptContractFailure('OUTPUT_COUNT', '标题响应必须只有一个输出');
    }
    return <ParsedUnit>[_parseTitleOutput(outputsRaw.single, request)];
  }
  if (outputsRaw.length != request.units.length) {
    throw const PromptContractFailure(
      'OUTPUT_COUNT',
      '输出数量必须与来源数量一致',
    );
  }
  final List<ParsedUnit> parsed = <ParsedUnit>[];
  for (int index = 0; index < request.units.length; index++) {
    final PromptUnit unit = request.units[index];
    final Map<String, Object?> output = _asMap(outputsRaw[index], '输出');
    if (output['segmentId'] != unit.segmentId) {
      throw const PromptContractFailure('SEGMENT_MISMATCH', '输出段 ID 或顺序不一致');
    }
    switch (request.layer) {
      case ProcessingStage.l1:
        parsed.add(_parseL1Output(output, unit));
      case ProcessingStage.l2:
      case ProcessingStage.l3:
        parsed.add(_parseFoldedOutput(output, unit));
      case ProcessingStage.title:
        throw const PromptContractFailure('LAYER', '标题层不应进入逐段解析');
    }
  }
  return parsed;
}

/// 把逐单元结果合并成批产物；切片只有在全部请求成功后才会在这里合成整段。
List<SemanticOutput> assembleBatchOutputs({
  required SemanticBatch batch,
  required List<PromptUnit> units,
  required List<ParsedUnit> parsed,
}) {
  if (batch.layer == ProcessingStage.title) {
    if (parsed.length != 1 || units.isEmpty) {
      throw const PromptContractFailure('ASSEMBLE_TITLE', '标题结果必须只有一条');
    }
    final List<PromptStatement> statements = parsed.first.statements;
    if (statements.length != 1) {
      throw const PromptContractFailure('ASSEMBLE_TITLE', '标题结果必须只有一条');
    }
    return <SemanticOutput>[
      SemanticOutput(
        segmentId: batch.sessionId,
        text: statements.single.text,
        citations: statements.single.citations,
      ),
    ];
  }
  if (units.length != parsed.length) {
    throw const PromptContractFailure('ASSEMBLE_COUNT', '单元与结果数量不一致');
  }

  final Map<int, List<int>> unitIndicesByInput = <int, List<int>>{};
  for (int index = 0; index < units.length; index++) {
    (unitIndicesByInput[units[index].inputIndex] ??= <int>[]).add(index);
  }

  final List<SemanticOutput> outputs = <SemanticOutput>[];
  for (int inputIndex = 0; inputIndex < batch.inputs.length; inputIndex++) {
    final SemanticInput input = batch.inputs[inputIndex];
    final List<int>? indices = unitIndicesByInput[inputIndex];
    if (indices == null || indices.isEmpty) {
      throw PromptContractFailure(
        'ASSEMBLE_MISSING',
        '输入缺少结果：${input.segmentId}',
      );
    }
    if (batch.layer == ProcessingStage.l1) {
      final StringBuffer buffer = StringBuffer();
      for (final int index in indices) {
        buffer.write(parsed[index].text);
      }
      final String text = buffer.toString();
      if (text.trim().isEmpty) {
        throw const PromptContractFailure('EMPTY_OUTPUT', 'L1 结果为空');
      }
      outputs.add(SemanticOutput(segmentId: input.segmentId, text: text));
    } else {
      final List<String> texts = <String>[];
      final List<SemanticCitation> citations = <SemanticCitation>[];
      for (final int index in indices) {
        for (final PromptStatement statement in parsed[index].statements) {
          texts.add(statement.text);
          citations.addAll(statement.citations);
        }
      }
      final String text = texts.join('\n');
      if (text.trim().isEmpty) {
        throw const PromptContractFailure('EMPTY_OUTPUT', '折叠结果为空');
      }
      outputs.add(
        SemanticOutput(
          segmentId: input.segmentId,
          text: text,
          citations: citations,
        ),
      );
    }
  }
  return outputs;
}

/// 按 UTF-16 偏移判断是否落在字素簇边界；越界返回 false。
bool isGraphemeBoundary(String text, int offset) {
  if (offset < 0 || offset > text.length) return false;
  if (offset == 0 || offset == text.length) return true;
  int cursor = 0;
  for (final String cluster in text.characters) {
    cursor += cluster.length;
    if (cursor == offset) return true;
    if (cursor > offset) return false;
  }
  return false;
}

/// 不超过 [limit] 的最近字素边界；没有时返回 0。
int previousGraphemeBoundary(String text, int limit) {
  if (limit <= 0) return 0;
  if (limit >= text.length) return text.length;
  int cursor = 0;
  for (final String cluster in text.characters) {
    final int next = cursor + cluster.length;
    if (next > limit) return cursor;
    cursor = next;
  }
  return cursor;
}

/// 在 `[start, start + maxLength)` 内优先选自然标点后的边界，否则退到字素边界。
int naturalSliceEnd(String text, int start, int maxLength) {
  final int limit = start + maxLength;
  if (limit >= text.length) return text.length;
  const String punctuation = '。！？；，、：,.!?;:\n';
  for (int offset = limit; offset > start; offset--) {
    if (isGraphemeBoundary(text, offset) &&
        punctuation.contains(text.substring(offset - 1, offset))) {
      return offset;
    }
  }
  final int boundary = previousGraphemeBoundary(text, limit);
  if (boundary > start) return boundary;
  // 单个字素簇超过上限的极端情况：退化为取下一个完整字素。
  int cursor = start;
  for (final String cluster in text.substring(start).characters) {
    cursor += cluster.length;
    break;
  }
  return cursor > start ? cursor : text.length;
}

// ---- 解析细节 ----

ParsedUnit _parseL1Output(Map<String, Object?> output, PromptUnit unit) {
  _requireExactKeys(output, const <String>{'segmentId', 'operations'}, 'L1 输出');
  final Object? operationsRaw = output['operations'];
  if (operationsRaw is! List) {
    throw const PromptContractFailure('OPERATIONS_TYPE', 'operations 必须是数组');
  }
  int cursor = 0;
  final StringBuffer buffer = StringBuffer();
  for (final Object? item in operationsRaw) {
    final Map<String, Object?> operation = _asMap(item, '操作');
    _requireExactKeys(
      operation,
      const <String>{'type', 'start', 'end', 'text'},
      'L1 操作',
    );
    final Object? type = operation['type'];
    if (type is! String || !_l1OperationTypes.contains(type)) {
      throw const PromptContractFailure('OPERATION_TYPE', '不允许的操作类型');
    }
    final int start = _requireInt(operation['start'], 'start');
    final int end = _requireInt(operation['end'], 'end');
    final String text = _requireText(operation['text'], '操作文本');
    if (end <= start || end > unit.text.length) {
      throw const PromptContractFailure('INVALID_RANGE', '操作范围越界或为空');
    }
    if (start < cursor) {
      throw const PromptContractFailure('OVERLAP', '操作范围重叠或未按顺序');
    }
    if (!isGraphemeBoundary(unit.text, start) ||
        !isGraphemeBoundary(unit.text, end)) {
      throw const PromptContractFailure('INVALID_BOUNDARY', '操作范围未落在字素边界');
    }
    final String sourceSlice = unit.text.substring(start, end);
    if (type == 'keep' && text != sourceSlice) {
      throw const PromptContractFailure('KEEP_CHANGED', 'keep 操作改变了原文');
    }
    buffer.write(unit.text.substring(cursor, start));
    buffer.write(text);
    cursor = end;
  }
  buffer.write(unit.text.substring(cursor));
  final String result = buffer.toString();
  if (result.trim().isEmpty) {
    throw const PromptContractFailure('EMPTY_OUTPUT', 'L1 结果为空');
  }
  return ParsedUnit(text: result);
}

ParsedUnit _parseFoldedOutput(Map<String, Object?> output, PromptUnit unit) {
  _requireExactKeys(output, const <String>{'segmentId', 'statements'}, '折叠输出');
  final Object? statementsRaw = output['statements'];
  if (statementsRaw is! List || statementsRaw.isEmpty) {
    throw const PromptContractFailure('STATEMENTS_TYPE', 'statements 必须是非空数组');
  }
  final List<PromptStatement> statements = <PromptStatement>[];
  for (final Object? item in statementsRaw) {
    final Map<String, Object?> statement = _asMap(item, '语句');
    _requireExactKeys(statement, const <String>{'text', 'citations'}, '语句');
    final String text = _requireText(statement['text'], '语句文本').trim();
    if (text.isEmpty) {
      throw const PromptContractFailure('EMPTY_STATEMENT', '语句不能为空');
    }
    final Object? citationsRaw = statement['citations'];
    if (citationsRaw is! List || citationsRaw.isEmpty) {
      throw const PromptContractFailure('CITATIONS_TYPE', '语句必须带非空引用');
    }
    final List<SemanticCitation> citations = <SemanticCitation>[];
    for (final Object? raw in citationsRaw) {
      final Map<String, Object?> citation = _asMap(raw, '引用');
      _requireExactKeys(
        citation,
        const <String>{'sourceIndex', 'start', 'end'},
        '引用',
      );
      final int sourceIndex = _requireInt(citation['sourceIndex'], 'sourceIndex');
      final int start = _requireInt(citation['start'], 'start');
      final int end = _requireInt(citation['end'], 'end');
      if (sourceIndex != unit.inputIndex) {
        throw const PromptContractFailure('CITATION_SOURCE', '引用不属于该来源');
      }
      if (start < 0 || end <= start || end > unit.text.length) {
        throw const PromptContractFailure('CITATION_RANGE', '引用超出该来源正文');
      }
      citations.add(
        SemanticCitation(
          sourceIndex: unit.inputIndex,
          start: unit.start + start,
          end: unit.start + end,
        ),
      );
    }
    statements.add(PromptStatement(text: text, citations: citations));
  }
  return ParsedUnit(text: '', statements: statements);
}

ParsedUnit _parseTitleOutput(Object? raw, PromptRequest request) {
  final Map<String, Object?> output = _asMap(raw, '标题输出');
  _requireExactKeys(output, const <String>{'segmentId', 'text', 'citations'}, '标题输出');
  if (output['segmentId'] != request.sessionId) {
    throw const PromptContractFailure('SEGMENT_MISMATCH', '标题输出的会话 ID 不一致');
  }
  final String text = _requireText(output['text'], '标题').trim();
  if (text.isEmpty) {
    throw const PromptContractFailure('EMPTY_TITLE', '标题不能为空');
  }
  final Object? citationsRaw = output['citations'];
  if (citationsRaw is! List || citationsRaw.isEmpty) {
    throw const PromptContractFailure('CITATIONS_TYPE', '标题必须带非空引用');
  }
  final Map<int, PromptUnit> unitByInput = <int, PromptUnit>{
    for (final PromptUnit unit in request.units) unit.inputIndex: unit,
  };
  final List<SemanticCitation> citations = <SemanticCitation>[];
  for (final Object? item in citationsRaw) {
    final Map<String, Object?> citation = _asMap(item, '引用');
    _requireExactKeys(citation, const <String>{'sourceIndex', 'start', 'end'}, '引用');
    final int sourceIndex = _requireInt(citation['sourceIndex'], 'sourceIndex');
    final int start = _requireInt(citation['start'], 'start');
    final int end = _requireInt(citation['end'], 'end');
    final PromptUnit? unit = unitByInput[sourceIndex];
    if (unit == null) {
      throw const PromptContractFailure('CITATION_SOURCE', '标题引用了未投递的来源');
    }
    if (start < 0 || end <= start || end > unit.text.length) {
      throw const PromptContractFailure('CITATION_RANGE', '标题引用超出来源正文');
    }
    citations.add(
      SemanticCitation(
        sourceIndex: sourceIndex,
        start: unit.start + start,
        end: unit.start + end,
      ),
    );
  }
  return ParsedUnit(
    text: text,
    statements: <PromptStatement>[
      PromptStatement(text: text, citations: citations),
    ],
  );
}

void _verifyEcho(Map<String, Object?> root, PromptRequest request) {
  final Object? versionsRaw = root['sourceVersions'];
  if (versionsRaw is! List) {
    throw const PromptContractFailure('SOURCE_ECHO', 'sourceVersions 必须是数组');
  }
  final List<SourceVersionRef> refs;
  try {
    refs = versionsRaw.map(SourceVersionRef.fromJson).toList(growable: false);
  } on FormatException catch (error) {
    throw PromptContractFailure('SOURCE_ECHO', error.message);
  }
  final SourceSet echoed;
  try {
    echoed = SourceSet(refs);
  } on ArgumentError {
    throw const PromptContractFailure('SOURCE_ECHO', 'sourceVersions 含重复来源');
  }
  final List<SourceVersionRef> expected = request.sourceSet.ordered;
  if (echoed.ordered.length != expected.length) {
    throw const PromptContractFailure('SOURCE_ECHO', 'sourceVersions 数量不一致');
  }
  for (int index = 0; index < expected.length; index++) {
    if (echoed.ordered[index] != expected[index]) {
      throw const PromptContractFailure('SOURCE_ECHO', 'sourceVersions 逐项不一致');
    }
  }
  final Object? hash = root['sourceSetHash'];
  if (hash is! String || hash != request.sourceSetHash) {
    throw const PromptContractFailure('SOURCE_ECHO', 'sourceSetHash 不一致');
  }
}

const Set<String> _l1OperationTypes = <String>{
  'keep',
  'recognition',
  'punctuation',
  'deduplicate',
  'formalize',
};

/// 解析响应正文：纯 JSON 直接解码；否则仅接受“唯一一个完整 JSON 对象”，
/// 可来自唯一一段 Markdown 代码围栏，或对象前后仅有不含花括号的说明文字。
///
/// OpenAI 兼容提供商会把结构化结果包进代码围栏（```json … ```）或前后说明文字，
/// 标题这类短响应常返回裸 JSON，而较长的矫正/折叠响应更易被包裹。对象内字符串
/// 原样保留（反引号、花括号、转义引号等都不删除或替换）。刻意**不接受**多个对象
/// 或前言含花括号的歧义响应，遇到即按原错误抛 INVALID_JSON，避免静默取首。
Object? _decode(String body) {
  try {
    return jsonDecode(body);
  } on FormatException {
    // 整段不是纯 JSON，尝试唯一围栏或唯一裸对象。
  }
  final String? fenced = _singleFencedContent(body);
  if (fenced != null) {
    try {
      return jsonDecode(fenced);
    } on FormatException {
      throw const PromptContractFailure('INVALID_JSON', '响应不是合法 JSON');
    }
  }
  final String? object = _singleJsonObject(body);
  if (object != null) {
    try {
      return jsonDecode(object);
    } on FormatException {
      // 唯一对象仍无法解码，按原错误处理。
    }
  }
  throw const PromptContractFailure('INVALID_JSON', '响应不是合法 JSON');
}

/// 若 [text] 恰好含一段代码围栏且围栏外不含花括号，返回围栏内正文；否则返回 null。
///
/// 多于一段围栏、围栏未闭合或围栏外出现 `{`/`}` 都视为歧义，直接抛 INVALID_JSON。
String? _singleFencedContent(String text) {
  const String marker = '```';
  final int open = text.indexOf(marker);
  if (open < 0) return null;
  final int close = text.indexOf(marker, open + marker.length);
  if (close < 0) {
    throw const PromptContractFailure('INVALID_JSON', '响应代码围栏未闭合');
  }
  if (text.indexOf(marker, close + marker.length) >= 0) {
    throw const PromptContractFailure('INVALID_JSON', '响应包含多段代码围栏');
  }
  final String outside = text.substring(0, open) + text.substring(close + marker.length);
  if (outside.contains('{') || outside.contains('}')) {
    throw const PromptContractFailure('INVALID_JSON', '响应围栏外含额外 JSON 对象');
  }
  // 跳过围栏开头的语言标记行（```json / ```），内容从其后换行开始。
  final int newline = text.indexOf('\n', open + marker.length);
  if (newline < 0 || newline >= close) return '';
  return text.substring(newline + 1, close);
}

/// 若 [text] 恰好只有一个完整 JSON 对象（前后可有说明文字，但整体不得再有花括号），
/// 返回该对象文本；否则返回 null。字符串字面量内的花括号不参与配对。
String? _singleJsonObject(String text) {
  final int start = text.indexOf('{');
  if (start < 0) return null;
  int depth = 0;
  bool inString = false;
  bool escaped = false;
  int? end;
  for (int index = start; index < text.length; index++) {
    final String char = text[index];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (char == r'\') {
        escaped = true;
      } else if (char == '"') {
        inString = false;
      }
      continue;
    }
    if (char == '"') {
      inString = true;
    } else if (char == '{') {
      depth++;
    } else if (char == '}') {
      depth--;
      if (depth == 0) {
        end = index;
        break;
      }
    }
  }
  if (end == null) return null;
  // 对象之外不得再有花括号：拒绝多对象或前言含花括号的歧义输入。
  for (int index = 0; index < text.length; index++) {
    if (index >= start && index <= end) continue;
    final String char = text[index];
    if (char == '{' || char == '}') return null;
  }
  return text.substring(start, end + 1);
}

Map<String, Object?> _asMap(Object? value, String what) {
  if (value is! Map) {
    throw PromptContractFailure('SCHEMA_TYPE', '$what 必须是对象');
  }
  return value.map<String, Object?>(
    (Object? key, Object? value) => MapEntry<String, Object?>('$key', value),
  );
}

void _requireExactKeys(
  Map<String, Object?> map,
  Set<String> expected,
  String what,
) {
  final Set<String> actual = map.keys.toSet();
  if (actual.length != expected.length || !actual.containsAll(expected)) {
    throw PromptContractFailure('SCHEMA_KEYS', '$what 的键不合法');
  }
}

int _requireInt(Object? value, String what) {
  if (value is! int) {
    throw PromptContractFailure('SCHEMA_TYPE', '$what 必须是整数');
  }
  return value;
}

String _requireText(Object? value, String what) {
  if (value is! String) {
    throw PromptContractFailure('SCHEMA_TYPE', '$what 必须是字符串');
  }
  return value;
}

String _systemPrompt(ProcessingStage layer) {
  switch (layer) {
    case ProcessingStage.l1:
      return _l1Prompt;
    case ProcessingStage.l2:
      return _l2Prompt;
    case ProcessingStage.l3:
      return _l3Prompt;
    case ProcessingStage.title:
      return _titlePrompt;
  }
}

const String _responseShape = '只输出一个 JSON 对象，顶层键必须且只能是 '
    'sourceVersions、sourceSetHash、outputs；sourceVersions 与 sourceSetHash 必须原样回显。';

const String _l1Prompt = '你是 EchoFold 的 L1 矫正器。'
    '输入 JSON 的 sources[] 里，text 是本次处理的原文，start 是它在来源版本中的 UTF-16 起始偏移。'
    '$_responseShape '
    'outputs 必须与 sources 顺序一一对应，每项 {"segmentId":...,"operations":[...]}。'
    '每个 operation 为 {"type","start","end","text"}，start/end 是相对该 source.text 的 UTF-16 '
    '半开区间且必须落在字素边界；未覆盖区间原样保留。允许 type：'
    'keep（text 必须等于该区间原文）、recognition（纠正误识别）、punctuation（增删改标点）、'
    'deduplicate（删除口头重复）、formalize（口语转书面语）。'
    '操作不得重叠、不得跨 source、不得越界，不得返回空结果。'
    '只纠正表达，不改变事实：不得增删事实，不得改动数字、人名、否定和行动关系。';

const String _l2Prompt = '你是 EchoFold 的 L2 折叠器。'
    '输入 JSON 的 sources[] 里，text 是一段已经矫正的正文。'
    '$_responseShape '
    'outputs 必须与 sources 顺序一一对应，每项 '
    '{"segmentId":...,"statements":[{"text":...,"citations":[{"sourceIndex":...,"start":...,"end":...}]}]}。'
    'citations 的 sourceIndex 必须等于该输出的来源下标，start/end 是相对该 source.text 的 UTF-16 '
    '半开区间且必须非空并落在正文内。'
    '整理语序、调整为更适合阅读的描述，删除不必要的比喻、示例和自我否定的旧说法，只保留核心内容；'
    '每条 statement 至少一个引用，不新增事实，不改变数字、人名、否定和行动关系。';

const String _l3Prompt = '你是 EchoFold 的 L3 折叠器。'
    '输入 JSON 的 sources[] 里，text 是一段已经折叠过的 L2 正文。'
    '$_responseShape '
    'outputs 必须与 sources 顺序一一对应，每项 '
    '{"segmentId":...,"statements":[{"text":...,"citations":[{"sourceIndex":...,"start":...,"end":...}]}]}。'
    'citations 的 sourceIndex 必须等于该输出的来源下标，start/end 是相对该 source.text 的 UTF-16 '
    '半开区间且必须非空并落在正文内。'
    '在 L2 已表达的内容上进一步压缩，只保留最核心的要点，更短；'
    '不新增事实，不改变数字、人名、否定和行动关系。';

const String _titlePrompt = '你是 EchoFold 的标题生成器。'
    '输入 JSON 的 sources[] 是本次会话按顺序排列的有效 L1 正文。'
    '$_responseShape '
    'outputs 只能有一项：{"segmentId":<会话 ID>,"text":<标题>,"citations":[...]}。'
    '标题不超过 20 个汉字，不加引号、不换行；citations 必须非空，'
    'sourceIndex 是所依据来源的下标，start/end 是相对该 source.text 的 UTF-16 半开区间。'
    '标题只概括已给出的内容，不新增事实。';