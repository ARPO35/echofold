/// 分层语义调度：把已提交的有效来源攒成批、按阈值与水位派发、校验后原子提交。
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

  void schedule(Duration delay, void Function() callback);

  void cancelSchedule();
}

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

  static const int titleStableChars = 300;
  static const int maxSourcesPerRequest = 16;
  static const int maxUnitsPerRequest = 6000;
  static const int l2UnitChars = 500;

  static const List<ProcessingStage> _planStages = <ProcessingStage>[
    ProcessingStage.title,
    ProcessingStage.l1,
    ProcessingStage.l2,
    ProcessingStage.l3,
  ];
  static const List<ProcessingStage> _delayStages = <ProcessingStage>[
    ProcessingStage.l1,
    ProcessingStage.l2,
    ProcessingStage.l3,
  ];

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

  Future<void> start() async {
    if (_running || _disposed) return;
    await settings.load();
    await store.recoverJobs();
    _running = true;
    _changes = store.changes.listen((_) => _requestDrain());
    settings.revision.addListener(_onSettingsChanged);
    _requestDrain();
  }

  /// 只处理 `capturedEndMs <= throughCapturedMs` 的输入及其下游。
  Future<void> flush(String sessionId, {required int throughCapturedMs}) =>
      _serialize(
        () => _drain(flushSession: sessionId, flushThroughMs: throughCapturedMs),
      );

  Future<void> retry(String sessionId, String segmentId) async {
    await store.retryFailed(sessionId, segmentId);
    _requestDrain(userForced: true);
  }

  /// 用户手动为指定会话生成/重新生成标题；返回 null 表示已提交。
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

      final SemanticPlanSnapshot plan = await store.planSnapshot(sessionId);
      final SemanticSnapshot snapshot = plan.snapshot;
      final List<SemanticInput> pending = plan.pending(ProcessingStage.title);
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
      if (!await store.enqueue(batch)) return '标题任务队列已满，请稍后再试。';
      final SemanticBatch? claimed = await store.claimByKey(batch.idempotencyKey);
      if (claimed == null) return '标题任务未能启动，请稍后再试。';
      return _execute(claimed);
    });
  }

  void setAsrOverloaded(bool value) {
    if (_overloaded == value) return;
    _overloaded = value;
    if (value) {
      clock.cancelSchedule();
    } else {
      _requestDrain();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _running = false;
    clock.cancelSchedule();
    await _changes?.cancel();
    _changes = null;
    settings.revision.removeListener(_onSettingsChanged);
  }

  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    Future<void> observed;
    do {
      observed = _chain;
      await observed;
      await Future<void>.delayed(Duration.zero);
    } while (!identical(observed, _chain));
  }

  void _onSettingsChanged() => _requestDrain();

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

  Future<void> _plan({String? flushSession, int? flushThroughMs}) async {
    if (flushSession != null) {
      await _planSession(
        await store.planSnapshot(flushSession),
        flushThroughMs: flushThroughMs,
      );
      return;
    }
    await store.forEachSchedulablePlan((SemanticPlanSnapshot plan) =>
        _planSession(plan));
  }

  Future<void> _planSession(
    SemanticPlanSnapshot plan, {
    int? flushThroughMs,
  }) async {
    final bool flush = flushThroughMs != null;
    final String sessionId = plan.sessionId;
    for (final ProcessingStage stage in _planStages) {
      if (_disposed) return;
      final String? model = settings.modelFor(stage);
      if (model == null) continue;
      final List<SemanticInput> all = plan.pending(stage);
      if (all.isEmpty) continue;
      final List<SemanticInput> inputs = flush
          ? all
              .where((SemanticInput input) => input.capturedEndMs <= flushThroughMs)
              .toList(growable: false)
          : all;
      if (inputs.isEmpty) continue;
      if (stage == ProcessingStage.title) {
        if (!_titleEligible(plan.snapshot, inputs, flush: flush)) continue;
      } else if (!flush && !_triggerMet(stage, inputs)) {
        continue;
      }
      final List<List<SemanticInput>> groups =
          _groupInputs(stage, inputs, plan.snapshot);
      final List<SourceVersionRef> identity = _speakerRefs(plan.snapshot);
      for (final List<SemanticInput> group in groups) {
        final SemanticBatch batch = _makeBatch(
          sessionId: sessionId,
          stage: stage,
          inputs: group,
          model: model,
          identity: identity,
        );
        if (!await store.enqueue(batch)) return;
      }
    }
  }

  bool _triggerMet(ProcessingStage stage, List<SemanticInput> inputs) {
    final (int chars, int seconds) = _thresholdsFor(stage);
    final int total = _totalChars(inputs);
    if (total > chars) return true;
    if (seconds <= 0) return false;
    final int now = clock.nowUtcMs();
    final int earliest =
        inputs.map((SemanticInput input) => input.readyAtUtcMs).reduce(min);
    return max(0, now - earliest) > seconds * 1000;
  }

  (int chars, int seconds) _thresholdsFor(ProcessingStage stage) {
    final BatchThresholds thresholds = settings.thresholds;
    return switch (stage) {
      ProcessingStage.l1 => (thresholds.l1Chars, thresholds.l1Seconds),
      ProcessingStage.l2 => (thresholds.l2Chars, thresholds.l2Seconds),
      ProcessingStage.l3 => (thresholds.l3Chars, thresholds.l3Seconds),
      ProcessingStage.title => (titleStableChars, 0),
    };
  }

  static int _totalChars(List<SemanticInput> inputs) =>
      inputs.fold<int>(0, (int sum, SemanticInput input) => sum + input.text.length);

  bool _titleEligible(
    SemanticSnapshot snapshot,
    List<SemanticInput> inputs, {
    required bool flush,
  }) {
    final int total = _totalChars(inputs);
    if (total <= 0) return false;
    if (flush) return true;
    if (total <= titleStableChars) return false;
    return _titleDeltaChars(snapshot, inputs, total) > titleStableChars;
  }

  int _titleDeltaChars(
    SemanticSnapshot snapshot,
    List<SemanticInput> inputs,
    int total,
  ) {
    SemanticArtifactRecord? latest;
    for (final SemanticArtifactRecord artifact in snapshot.artifacts) {
      if (artifact.layer != ProcessingStage.title.persistedLayer) continue;
      if (latest == null || artifact.createdAtUtcMs >= latest.createdAtUtcMs) {
        latest = artifact;
      }
    }
    if (latest == null) return total;
    final List<SourceVersionRef> covered = latest.sourceVersions;
    if (covered.length > inputs.length) return total;
    for (int index = 0; index < covered.length; index++) {
      if (covered[index] != inputs[index].source) return total;
    }
    int delta = 0;
    for (int index = covered.length; index < inputs.length; index++) {
      delta += inputs[index].text.length;
    }
    return delta;
  }

  List<List<SemanticInput>> _groupInputs(
    ProcessingStage stage,
    List<SemanticInput> inputs,
    SemanticSnapshot snapshot,
  ) {
    if (stage == ProcessingStage.title) return <List<SemanticInput>>[inputs];
    final _SegmentOrder order = _segmentOrder(snapshot);
    return _groupByLimits<SemanticInput>(
      inputs,
      lengthOf: (SemanticInput input) => input.text.length,
      crossesGap: (SemanticInput previous, SemanticInput current) => _crossesGap(
        order.ordinals[previous.segmentId],
        order.ordinals[current.segmentId],
        order.gapOrdinals,
      ),
    );
  }

  static _SegmentOrder _segmentOrder(SemanticSnapshot snapshot) {
    final Map<String, int> ordinals = <String, int>{};
    final List<int> gapOrdinals = <int>[];
    for (final SemanticChain chain in snapshot.chains) {
      ordinals[chain.segment.id] = chain.segment.ordinal;
      if (chain.isGap) gapOrdinals.add(chain.segment.ordinal);
    }
    gapOrdinals.sort();
    return (ordinals: ordinals, gapOrdinals: gapOrdinals);
  }

  static List<List<T>> _groupByLimits<T>(
    List<T> items, {
    required int Function(T item) lengthOf,
    required bool Function(T previous, T current) crossesGap,
  }) {
    final List<List<T>> groups = <List<T>>[];
    List<T> current = <T>[];
    int chars = 0;
    for (final T item in items) {
      if (current.isNotEmpty) {
        final T previous = current.last;
        final bool tooMany = current.length >= maxSourcesPerRequest;
        final bool tooLong = chars + lengthOf(item) > maxUnitsPerRequest;
        if (tooMany || tooLong || crossesGap(previous, item)) {
          groups.add(current);
          current = <T>[];
          chars = 0;
        }
      }
      current.add(item);
      chars += lengthOf(item);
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
    final String promptVersion = promptVersionFor(stage);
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
      'prompt': promptVersion,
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
      promptVersion: promptVersion,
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

  Future<String?> _fail(SemanticBatch batch, String code, String message) async {
    await store.fail(batch, code);
    return message;
  }

  Future<String?> _execute(SemanticBatch batch) async {
    if (_disposed) return '应用已关闭，任务未执行。';
    final String? model = settings.modelFor(batch.layer);
    if (model == null) {
      return _fail(batch, 'MODEL_UNCONFIGURED', '未配置该层可用的模型。');
    }
    if (model != batch.model ||
        settings.endpointIdentity != batch.endpointIdentity) {
      return _fail(batch, 'CONFIG_CHANGED', 'AI 配置已改变，请重试。');
    }
    final int generation = settings.generation;
    final String? key = await settings.apiKey();
    if (key == null || key.isEmpty) {
      return _fail(batch, 'NO_KEY', '缺少 API Key，无法请求模型。');
    }
    final ApiRoot root;
    try {
      root = ApiRoot.parse(batch.endpointIdentity);
    } on LlmFailure {
      return _fail(batch, 'CONFIG_CHANGED', 'AI 端点已改变，请重试。');
    }
    List<SemanticOutput> outputs;
    try {
      outputs = await _runBatch(batch, root, key);
    } on LlmFailure catch (failure) {
      if (_disposed) return '应用已关闭，任务未执行。';
      return _fail(
        batch,
        failure.code.name,
        failure.message.trim().isEmpty
            ? 'AI 请求失败（${failure.code.name}）。'
            : failure.message,
      );
    } on PromptContractFailure catch (failure) {
      if (_disposed) return '应用已关闭，任务未执行。';
      return _fail(batch, failure.code, '模型返回格式无法使用：${failure.code}。');
    }
    if (_disposed) return '应用已关闭，任务未执行。';
    if (!settings.isCurrent(
      generation: generation,
      layer: batch.layer,
      model: batch.model,
      endpointIdentity: batch.endpointIdentity,
    )) {
      return _fail(batch, 'CONFIG_CHANGED', 'AI 配置已改变，请重试。');
    }
    if (!await store.commit(batch, outputs)) {
      return '结果未通过来源或格式校验，请重试。';
    }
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
    final List<List<PromptUnit>> groups = _groupUnits(batch, delivered, snapshot);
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

  List<PromptUnit> _buildUnits(SemanticBatch batch) {
    final List<PromptUnit> units = <PromptUnit>[];
    for (int index = 0; index < batch.inputs.length; index++) {
      final SemanticInput input = batch.inputs[index];
      final int unitLimit = batch.layer == ProcessingStage.l2
          ? l2UnitChars
          : maxUnitsPerRequest;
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
    if (batch.layer == ProcessingStage.title) return <List<PromptUnit>>[units];
    final _SegmentOrder order = _segmentOrder(snapshot);
    return _groupByLimits<PromptUnit>(
      units,
      lengthOf: (PromptUnit unit) => unit.text.length,
      crossesGap: (PromptUnit previous, PromptUnit current) =>
          current.inputIndex != previous.inputIndex &&
          _crossesGap(
            order.ordinals[previous.segmentId],
            order.ordinals[current.segmentId],
            order.gapOrdinals,
          ),
    );
  }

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
    await store.forEachSchedulablePlan((SemanticPlanSnapshot plan) async {
      for (final ProcessingStage stage in _delayStages) {
        if (settings.modelFor(stage) == null) continue;
        final List<SemanticInput> inputs = plan.pending(stage);
        if (inputs.isEmpty) continue;
        final (_, int seconds) = _thresholdsFor(stage);
        final int earliestReady =
            inputs.map((SemanticInput input) => input.readyAtUtcMs).reduce(min);
        // 严格大于：阈值整点不触发，多等 1ms 才进入下一轮判断。
        final int remaining = earliestReady + seconds * 1000 + 1 - now;
        final Duration delay = Duration(milliseconds: remaining < 1 ? 1 : remaining);
        final Duration? current = earliest;
        if (current == null || delay < current) earliest = delay;
      }
    });
    return earliest;
  }
}

typedef _SegmentOrder = ({Map<String, int> ordinals, List<int> gapOrdinals});
