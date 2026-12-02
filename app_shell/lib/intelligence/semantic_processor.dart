/// 分层语义调度：把已提交的有效来源攒成批、按阈值与水位派发、校验后原子提交。
///
/// 只持有 [SemanticStore] 与 [LlmSettings]：单调时钟与定时器可注入，网络经
/// `settings.client`（可注入 transport），因此测试不需要真实时间或真实 Key。
/// 单 worker 串行执行，所有入口都排进同一条串行链，避免并发放大请求。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../app/app_contract.dart';
import '../data/semantic_projection.dart';
import '../data/semantic_store.dart';
import '../domain/models.dart';
import '../domain/semantic_processing.dart';
import 'llm_client.dart';
import 'llm_settings.dart';
import 'prompt_contract.dart';

/// 单调调度钟：UTC 只用于估算已等待时长，定时只按相对延时安排。
abstract interface class ProcessingClock {
  int nowUtcMs();

  /// 安排一次唤醒；再次调用会取消上一次。
  void schedule(Duration delay, void Function() callback);

  void cancelSchedule();
}

/// 生产时钟：`Timer` 本身是单调推进的，不受系统墙钟跳变影响。
final class SystemProcessingClock implements ProcessingClock {
  Timer? _timer;

  @override
  int nowUtcMs() => DateTime.now().millisecondsSinceEpoch;

  @override
  void schedule(Duration delay, void Function() callback) {
    _timer?.cancel();
    _timer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        _timer = null;
        callback();
      },
    );
  }

  @override
  void cancelSchedule() {
    _timer?.cancel();
    _timer = null;
  }
}

/// 按层攒批与派发；单 worker、串行入口、无轮询。
final class SemanticProcessor {
  SemanticProcessor({
    required this.store,
    required this.settings,
    ProcessingClock? clock,
  }) : clock = clock ?? SystemProcessingClock();

  /// 标题触发所需的稳定 L1 增量字数（严格大于）。
  static const int titleStableChars = 300;

  /// 单个请求最多投递的正文源数量。
  static const int maxSourcesPerRequest = 16;

  /// 单个请求最多投递的正文 UTF-16 单位数。
  static const int maxUnitsPerRequest = 6000;

  /// L2 单段折叠单元的软上限；在自然标点处优先切分。
  static const int l2UnitChars = 500;

  final SemanticStore store;
  final LlmSettings settings;
  final ProcessingClock clock;

  Future<void> _chain = Future<void>.value();
  StreamSubscription<void>? _changes;
  bool _running = false;
  bool _disposed = false;
  bool _queued = false;
  bool _userForced = false;
  bool _overloaded = false;

  /// 启动：加载设置与恢复队列，安排应触发的任务；不请求模型列表。
  Future<void> start() async {
    if (_running || _disposed) return;
    await settings.load();
    await store.recoverJobs();
    _running = true;
    _changes = store.changes.listen((_) => _requestDrain());
    settings.revision.addListener(_onSettingsChanged);
    _requestDrain();
  }

  /// 暂停/停止冲刷：只处理 `capturedEndMs <= throughCapturedMs` 的输入及其下游，
  /// 直到本次范围内的内容全部出队或终态；新到的更大水位 FINAL 不附带进来。
  Future<void> flush(
    String sessionId, {
    required int throughCapturedMs,
  }) =>
      _serialize(
        () => _drain(
          flushSession: sessionId,
          flushThroughMs: throughCapturedMs,
        ),
      );

  /// 显式重试：只重置当前失败任务并触发一次扫描；不阻塞等待网络。
  Future<void> retry(String sessionId, String segmentId) async {
    await store.retryFailed(sessionId, segmentId);
    _requestDrain(userForced: true);
  }

  /// 用户手动为指定历史会话生成/重新生成标题。
  ///
  /// 严格绑定该会话、沿用现有 BYOK/隐私门禁（启用、主机同意、Key、折叠模型），
  /// 绕过自动任务的 300 字阈值，但不绕过来源/输出校验。返回 `null` 表示标题已
  /// 提交，否则为可直接展示的失败原因；不伪造成功。
  Future<String?> generateTitle(String sessionId) {
    return _serialize(() async {
      if (_disposed) return '应用已关闭，无法生成标题。';
      final ByokUiState config = settings.state.value;
      if (!config.enabled) return 'AI 处理未启用，请先在设置中开启。';
      if (!config.hasKey) return '未配置 API Key，无法生成标题。';
      if (!config.hostConsentGranted) return '尚未同意把文字发送到 AI 主机。';
      final String? model = settings.modelFor(ProcessingStage.title);
      if (model == null) return '未配置折叠模型，无法生成标题。';
      final String? endpointIdentity = settings.endpointIdentity;
      if (endpointIdentity == null) return 'AI 端点无效，请重新保存设置。';

      final SemanticSnapshot snapshot = await store.projection.load(sessionId);
      final List<SemanticInput> pending =
          await store.pending(sessionId, ProcessingStage.title);
      final List<SemanticInput> inputs = pending.isNotEmpty
          ? pending
          : <SemanticInput>[
              for (final SemanticChain chain in snapshot.chains)
                if (chain.l1Source != null &&
                    chain.l1Text != null &&
                    chain.l1Text!.trim().isNotEmpty)
                  SemanticInput(
                    segmentId: chain.segment.id,
                    source: chain.l1Source!,
                    text: chain.l1Text!,
                    readyAtUtcMs: chain.l1ReadyAtUtcMs ?? 0,
                    capturedEndMs: chain.segment.capturedEndMs,
                  ),
            ];
      if (inputs.isEmpty) {
        return snapshot.chains.isEmpty
            ? '该会话还没有转写文字，无法生成标题。'
            : '该会话还没有可用于标题的有效文字（需要先完成 L1 矫正）。';
      }
      final SemanticBatch batch = _makeBatch(
        sessionId: sessionId,
        stage: ProcessingStage.title,
        inputs: inputs,
        model: model,
        identity: _speakerRefs(snapshot),
        nonce: 'manual-${DateTime.now().microsecondsSinceEpoch}',
        userInitiated: true,
      );
      final bool stored = await store.enqueue(batch);
      if (!stored) return '标题任务队列已满，请稍后再试。';
      final SemanticBatch? claimed = await store.claimByKey(batch.idempotencyKey);
      if (claimed == null) return '标题任务未能启动，请稍后再试。';
      return _execute(claimed);
    });
  }

  /// ASR 过载时暂停后台任务；恢复后重新扫描。冲刷与显式重试不受影响。
  void setAsrOverloaded(bool value) {
    if (_overloaded == value) return;
    _overloaded = value;
    if (value) {
      clock.cancelSchedule();
    } else {
      _requestDrain();
    }
  }

  /// 停止调度；在途结果在提交前因 [_disposed] 被丢弃，任务留给下次启动恢复。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _running = false;
    clock.cancelSchedule();
    await _changes?.cancel();
    _changes = null;
    settings.revision.removeListener(_onSettingsChanged);
  }

  /// 等待当前串行链上的调度轮次结束；供测试与有序关闭使用。
  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    Future<void> observed;
    do {
      observed = _chain;
      await observed;
      await Future<void>.delayed(Duration.zero);
    } while (!identical(observed, _chain));
  }

  // ---- 调度 ----

  void _onSettingsChanged() {
    _requestDrain();
  }

  void _requestDrain({bool userForced = false}) {
    if (_disposed || !_running) return;
    _userForced |= userForced;
    if (_queued) return;
    _queued = true;
    _chain = _chain.then((_) async {
      final bool forced = _userForced;
      _userForced = false;
      _queued = false;
      try {
        await _drain(userForced: forced);
      } catch (_) {
        // 单轮调度异常不终止后续；具体任务失败已按批落库。
      }
    });
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final Completer<T> completer = Completer<T>();
    _chain = _chain.then((_) async {
      try {
        final T value = await action();
        if (!completer.isCompleted) completer.complete(value);
      } catch (error, stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<void> _drain({
    bool userForced = false,
    String? flushSession,
    int? flushThroughMs,
  }) async {
    if (_disposed) return;
    final bool flush = flushThroughMs != null;
    if (!settings.state.value.configured) {
      await _scheduleWake();
      return;
    }
    if (!flush && !userForced && _overloaded) {
      await _scheduleWake();
      return;
    }
    while (!_disposed) {
      await _plan(flushSession: flushSession, flushThroughMs: flushThroughMs);
      final SemanticBatch? batch = await store.claimNext();
      if (batch == null) break;
      await _execute(batch);
    }
    await _scheduleWake();
  }

  /// 按会话与层顺序规划；标题优先于阅读层，用户重试由排序时间自然前置。
  Future<void> _plan({String? flushSession, int? flushThroughMs}) async {
    final List<String> sessions = flushSession != null
        ? <String>[flushSession]
        : await store.schedulableSessions();
    for (final String sessionId in sessions) {
      await _planSession(
        sessionId,
        flushThroughMs: flushThroughMs,
      );
    }
  }

  Future<void> _planSession(
    String sessionId, {
    int? flushThroughMs,
  }) async {
    final bool flush = flushThroughMs != null;
    for (final ProcessingStage stage in const <ProcessingStage>[
      ProcessingStage.title,
      ProcessingStage.l1,
      ProcessingStage.l2,
      ProcessingStage.l3,
    ]) {
      if (_disposed) return;
      final String? model = settings.modelFor(stage);
      if (model == null) continue;
      final List<SemanticInput> all = await store.pending(sessionId, stage);
      if (all.isEmpty) continue;
      final List<SemanticInput> inputs = flush
          ? all
              .where((SemanticInput input) =>
                  input.capturedEndMs <= flushThroughMs)
              .toList(growable: false)
          : all;
      if (inputs.isEmpty) continue;
      if (stage == ProcessingStage.title) {
        if (!await _titleEligible(sessionId, inputs, flush: flush)) continue;
      } else if (!flush && !_triggerMet(stage, inputs)) {
        continue;
      }
      final SemanticSnapshot snapshot =
          await store.projection.load(sessionId);
      final List<List<SemanticInput>> groups =
          _groupInputs(stage, inputs, snapshot);
      final List<SourceVersionRef> identity = _speakerRefs(snapshot);
      for (final List<SemanticInput> group in groups) {
        final SemanticBatch batch = _makeBatch(
          sessionId: sessionId,
          stage: stage,
          inputs: group,
          model: model,
          identity: identity,
        );
        final bool stored = await store.enqueue(batch);
        if (!stored) {
          // 有界队列已满；尾部来源保留，完成当前任务后再扫描。
          return;
        }
      }
    }
  }

  /// 字数与时间都严格大于阈值才触发；GAP 无有效来源，根本不在输入里。
  bool _triggerMet(ProcessingStage stage, List<SemanticInput> inputs) {
    final BatchThresholds thresholds = settings.thresholds;
    final (int chars, int seconds) = switch (stage) {
      ProcessingStage.l1 => (thresholds.l1Chars, thresholds.l1Seconds),
      ProcessingStage.l2 => (thresholds.l2Chars, thresholds.l2Seconds),
      ProcessingStage.l3 => (thresholds.l3Chars, thresholds.l3Seconds),
      ProcessingStage.title => (titleStableChars, 0),
    };
    final int total = inputs.fold<int>(
      0,
      (int sum, SemanticInput input) => sum + input.text.length,
    );
    if (total > chars) return true;
    if (seconds <= 0) return false;
    final int now = clock.nowUtcMs();
    final int earliest = inputs
        .map((SemanticInput input) => input.readyAtUtcMs)
        .reduce(min);
    final int waited = max(0, now - earliest);
    return waited > seconds * 1000;
  }

  /// 标题：首版需要稳定 L1 超过 300 字；更新按“距上一代标题新增字数”判定。
  /// 冲刷时只要存在非空 L1 就触发。
  Future<bool> _titleEligible(
    String sessionId,
    List<SemanticInput> inputs, {
    required bool flush,
  }) async {
    final int total = inputs.fold<int>(
      0,
      (int sum, SemanticInput input) => sum + input.text.length,
    );
    if (total <= 0) return false;
    if (flush) return true;
    if (total <= titleStableChars) return false;
    final SemanticSnapshot snapshot = await store.projection.load(sessionId);
    return _titleDeltaChars(snapshot, inputs) > titleStableChars;
  }

  int _titleDeltaChars(SemanticSnapshot snapshot, List<SemanticInput> inputs) {
    final int total = inputs.fold<int>(
      0,
      (int sum, SemanticInput input) => sum + input.text.length,
    );
    SemanticArtifactRecord? latest;
    for (final SemanticArtifactRecord artifact in snapshot.artifacts) {
      // 来源增长会把上一代标题标为 STALE，但它仍是计算“新增字数”的基线。
      if (artifact.layer != ProcessingStage.title.persistedLayer) continue;
      if (latest == null || artifact.createdAtUtcMs >= latest.createdAtUtcMs) {
        latest = artifact;
      }
    }
    if (latest == null) return total;
    final List<SourceVersionRef> covered = latest.sourceVersions;
    if (covered.length > inputs.length) return total;
    for (int index = 0; index < covered.length; index++) {
      // 编辑或重排使旧前缀不再成立：整份重算。
      if (covered[index] != inputs[index].source) return total;
    }
    int delta = 0;
    for (int index = covered.length; index < inputs.length; index++) {
      delta += inputs[index].text.length;
    }
    return delta;
  }

  /// 有界连续源：标题必须整批（来源集逐项校验），其余按 GAP 与请求上限切组。
  List<List<SemanticInput>> _groupInputs(
    ProcessingStage stage,
    List<SemanticInput> inputs,
    SemanticSnapshot snapshot,
  ) {
    if (stage == ProcessingStage.title) {
      return <List<SemanticInput>>[inputs];
    }
    final Map<String, int> ordinals = <String, int>{
      for (final SemanticChain chain in snapshot.chains)
        chain.segment.id: chain.segment.ordinal,
    };
    final List<int> gapOrdinals = <int>[
      for (final SemanticChain chain in snapshot.chains)
        if (chain.isGap) chain.segment.ordinal,
    ]..sort();
    final List<List<SemanticInput>> groups = <List<SemanticInput>>[];
    List<SemanticInput> current = <SemanticInput>[];
    int chars = 0;
    for (final SemanticInput input in inputs) {
      if (current.isNotEmpty) {
        final SemanticInput previous = current.last;
        final bool tooMany = current.length >= maxSourcesPerRequest;
        final bool tooLong = chars + input.text.length > maxUnitsPerRequest;
        final bool crossesGap = _crossesGap(
          ordinals[previous.segmentId],
          ordinals[input.segmentId],
          gapOrdinals,
        );
        if (tooMany || tooLong || crossesGap) {
          groups.add(current);
          current = <SemanticInput>[];
          chars = 0;
        }
      }
      current.add(input);
      chars += input.text.length;
    }
    if (current.isNotEmpty) groups.add(current);
    return groups;
  }

  static bool _crossesGap(int? previous, int? next, List<int> gaps) {
    if (previous == null || next == null || next <= previous) return false;
    for (final int gap in gaps) {
      if (gap > previous && gap < next) return true;
    }
    return false;
  }

  SemanticBatch _makeBatch({
    required String sessionId,
    required ProcessingStage stage,
    required List<SemanticInput> inputs,
    required String model,
    required List<SourceVersionRef> identity,
    String? nonce,
    bool userInitiated = false,
  }) {
    final String endpointIdentity = settings.endpointIdentity!;
    final List<SourceVersionRef> ordered = <SourceVersionRef>[
      ...inputs.map((SemanticInput input) => input.source),
      ...identity,
    ];
    final String material = jsonEncode(<String, Object?>{
      'v': 1,
      'layer': stage.persistedLayer,
      'sources': ordered.map((SourceVersionRef ref) => ref.toJson()).toList(),
      'sourceSetHash': SourceSet(ordered).hash,
      'model': model,
      'endpoint': endpointIdentity,
      'prompt': promptVersionFor(stage),
      'maxSources': maxSourcesPerRequest,
      'maxUnits': maxUnitsPerRequest,
      'l2UnitChars': l2UnitChars,
      'manualNonce': ?nonce,
    });
    return SemanticBatch(
      sessionId: sessionId,
      layer: stage,
      inputs: inputs,
      model: model,
      promptVersion: promptVersionFor(stage),
      idempotencyKey:
          'job:${stage.name}:${sha256.convert(utf8.encode(material)).toString()}',
      userInitiated: userInitiated,
      endpointIdentity: endpointIdentity,
      identityDependencies: identity,
    );
  }

  static List<SourceVersionRef> _speakerRefs(SemanticSnapshot snapshot) {
    final List<String> ids = snapshot.speakerVersions.keys.toList()..sort();
    return <SourceVersionRef>[
      for (final String id in ids)
        SourceVersionRef(
          sourceId: id,
          versionId: snapshot.speakerVersions[id]!,
          sourceKind: SourceKind.speaker,
        ),
    ];
  }

  /// 领取到的任务在当前配置下执行；成功返回 null，失败返回可脱敏展示的原因。
  Future<String?> _execute(SemanticBatch batch) async {
    if (_disposed) return '应用已关闭，任务未执行。';
    final String? model = settings.modelFor(batch.layer);
    if (model == null) {
      await store.fail(batch, 'MODEL_UNCONFIGURED');
      return '未配置该层可用的模型。';
    }
    if (model != batch.model ||
        settings.endpointIdentity != batch.endpointIdentity) {
      await store.fail(batch, 'CONFIG_CHANGED');
      return 'AI 配置已改变，请重试。';
    }
    final int generation = settings.generation;
    final String? key = await settings.apiKey();
    if (key == null || key.isEmpty) {
      await store.fail(batch, 'NO_KEY');
      return '缺少 API Key，无法请求模型。';
    }
    final ApiRoot root;
    try {
      root = ApiRoot.parse(batch.endpointIdentity);
    } on LlmFailure {
      await store.fail(batch, 'CONFIG_CHANGED');
      return 'AI 端点已改变，请重试。';
    }
    List<SemanticOutput> outputs;
    try {
      outputs = await _runBatch(batch, root, key);
    } on LlmFailure catch (failure) {
      if (_disposed) return '应用已关闭，任务未执行。';
      await store.fail(batch, failure.code.name);
      return failure.message.trim().isEmpty
          ? 'AI 请求失败（${failure.code.name}）。'
          : failure.message;
    } on PromptContractFailure catch (failure) {
      if (_disposed) return '应用已关闭，任务未执行。';
      await store.fail(batch, failure.code);
      return '模型返回格式无法使用：${failure.code}。';
    }
    if (_disposed) return '应用已关闭，任务未执行。';
    if (!settings.isCurrent(
      generation: generation,
      layer: batch.layer,
      model: batch.model,
      endpointIdentity: batch.endpointIdentity,
    )) {
      // 关闭、改端点或改角色：丢弃在途结果，不自动重试。
      await store.fail(batch, 'CONFIG_CHANGED');
      return 'AI 配置已改变，请重试。';
    }
    final bool accepted = await store.commit(batch, outputs);
    if (!accepted) return '结果未通过来源或格式校验，请重试。';
    return null;
  }

  Future<List<SemanticOutput>> _runBatch(
    SemanticBatch batch,
    ApiRoot root,
    String apiKey,
  ) async {
    final SemanticSnapshot snapshot = await store.projection.load(batch.sessionId);
    final List<PromptUnit> units = _buildUnits(batch);
    if (units.isEmpty) {
      throw const PromptContractFailure('EMPTY_BATCH', '没有可投递的正文');
    }
    final List<PromptUnit> delivered =
        batch.layer == ProcessingStage.title ? _titlePrefix(units) : units;
    final List<List<PromptUnit>> groups =
        _groupUnits(batch, delivered, snapshot);
    final List<ParsedUnit> parsed = <ParsedUnit>[];
    for (final List<PromptUnit> group in groups) {
      final PromptRequest request = PromptRequest(
        layer: batch.layer,
        sessionId: batch.sessionId,
        sourceSet: batch.sourceSet,
        units: group,
      );
      parsed.addAll(await _requestUnits(batch, request, root, apiKey));
    }
    return assembleBatchOutputs(batch: batch, units: delivered, parsed: parsed);
  }

  /// 每段先拆成投递单元：L2 按 ≤500 字自然单元；越 6000 的单元再按连续区间分片。
  List<PromptUnit> _buildUnits(SemanticBatch batch) {
    final List<PromptUnit> units = <PromptUnit>[];
    for (int index = 0; index < batch.inputs.length; index++) {
      final SemanticInput input = batch.inputs[index];
      final int unitLimit =
          batch.layer == ProcessingStage.l2 ? l2UnitChars : maxUnitsPerRequest;
      units.addAll(_splitInput(index, input, unitLimit));
    }
    return units;
  }

  static List<PromptUnit> _splitInput(
    int inputIndex,
    SemanticInput input,
    int limit,
  ) {
    final String text = input.text;
    if (text.length <= limit) {
      return <PromptUnit>[
        PromptUnit(
          inputIndex: inputIndex,
          segmentId: input.segmentId,
          text: text,
          start: 0,
          end: text.length,
        ),
      ];
    }
    final List<PromptUnit> units = <PromptUnit>[];
    int start = 0;
    while (start < text.length) {
      final int end = naturalSliceEnd(text, start, limit);
      units.add(
        PromptUnit(
          inputIndex: inputIndex,
          segmentId: input.segmentId,
          text: text.substring(start, end),
          start: start,
          end: end,
        ),
      );
      start = end;
    }
    return units;
  }

  /// 标题只投递预算内的前缀来源，正文不截断到一半句子以外。
  static List<PromptUnit> _titlePrefix(List<PromptUnit> units) {
    final List<PromptUnit> prefix = <PromptUnit>[];
    int chars = 0;
    for (final PromptUnit unit in units) {
      if (prefix.isNotEmpty &&
          (prefix.length >= maxSourcesPerRequest ||
              chars + unit.text.length > maxUnitsPerRequest)) {
        break;
      }
      prefix.add(unit);
      chars += unit.text.length;
      if (chars >= maxUnitsPerRequest) break;
    }
    return prefix;
  }

  List<List<PromptUnit>> _groupUnits(
    SemanticBatch batch,
    List<PromptUnit> units,
    SemanticSnapshot snapshot,
  ) {
    if (batch.layer == ProcessingStage.title) {
      return <List<PromptUnit>>[units];
    }
    final Map<String, int> ordinals = <String, int>{
      for (final SemanticChain chain in snapshot.chains)
        chain.segment.id: chain.segment.ordinal,
    };
    final List<int> gapOrdinals = <int>[
      for (final SemanticChain chain in snapshot.chains)
        if (chain.isGap) chain.segment.ordinal,
    ]..sort();
    final List<List<PromptUnit>> groups = <List<PromptUnit>>[];
    List<PromptUnit> current = <PromptUnit>[];
    int chars = 0;
    PromptUnit? previous;
    for (final PromptUnit unit in units) {
      if (current.isNotEmpty && previous != null) {
        final bool tooMany = current.length >= maxSourcesPerRequest;
        final bool tooLong = chars + unit.text.length > maxUnitsPerRequest;
        final bool crossesGap = unit.inputIndex != previous.inputIndex &&
            _crossesGap(
              ordinals[previous.segmentId],
              ordinals[unit.segmentId],
              gapOrdinals,
            );
        if (tooMany || tooLong || crossesGap) {
          groups.add(current);
          current = <PromptUnit>[];
          chars = 0;
        }
      }
      current.add(unit);
      chars += unit.text.length;
      previous = unit;
    }
    if (current.isNotEmpty) groups.add(current);
    return groups;
  }

  /// 一次请求 + 唯一一次格式修复；响应结构不合法时不提交部分结果。
  Future<List<ParsedUnit>> _requestUnits(
    SemanticBatch batch,
    PromptRequest request,
    ApiRoot root,
    String apiKey,
  ) async {
    final String content = await settings.client.complete(
      root: root,
      apiKey: apiKey,
      model: batch.model,
      messages: buildMessages(request),
    );
    try {
      return parseBatchResponse(body: content, request: request);
    } on PromptContractFailure catch (failure) {
      if (_disposed) rethrow;
      final String repaired = await settings.client.complete(
        root: root,
        apiKey: apiKey,
        model: batch.model,
        messages: buildMessages(request, repairCode: failure.code),
      );
      return parseBatchResponse(body: repaired, request: request);
    }
  }

  // ---- 最早到期定时 ----

  Future<void> _scheduleWake() async {
    if (_disposed || !settings.state.value.configured || _overloaded) {
      clock.cancelSchedule();
      return;
    }
    final Duration? delay = await _nextDelay();
    if (_disposed) return;
    if (delay == null) {
      clock.cancelSchedule();
      return;
    }
    clock.schedule(delay, _requestDrain);
  }

  Future<Duration?> _nextDelay() async {
    final int now = clock.nowUtcMs();
    Duration? earliest;
    final List<String> sessions = await store.schedulableSessions();
    for (final String sessionId in sessions) {
      for (final ProcessingStage stage in const <ProcessingStage>[
        ProcessingStage.l1,
        ProcessingStage.l2,
        ProcessingStage.l3,
      ]) {
        if (settings.modelFor(stage) == null) continue;
        final List<SemanticInput> inputs = await store.pending(sessionId, stage);
        if (inputs.isEmpty) continue;
        final BatchThresholds thresholds = settings.thresholds;
        final int seconds = switch (stage) {
          ProcessingStage.l1 => thresholds.l1Seconds,
          ProcessingStage.l2 => thresholds.l2Seconds,
          ProcessingStage.l3 => thresholds.l3Seconds,
          ProcessingStage.title => 0,
        };
        final int earliestReady = inputs
            .map((SemanticInput input) => input.readyAtUtcMs)
            .reduce(min);
        // 严格大于：阈值整点不触发，多等 1ms 才进入下一轮判断。
        final int remaining = earliestReady + seconds * 1000 + 1 - now;
        final Duration delay =
            Duration(milliseconds: remaining < 1 ? 1 : remaining);
        if (earliest == null || delay < earliest) earliest = delay;
      }
    }
    return earliest;
  }
}