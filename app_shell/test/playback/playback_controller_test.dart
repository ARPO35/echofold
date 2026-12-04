import 'dart:async';
import 'dart:math' as math;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/playback/playback_controller.dart';
import 'package:echofold_app/playback/playback_engine.dart';
import 'package:echofold_app/playback/playback_media_source.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_timeline.dart';
import 'package:echofold_app/playback/playback_waveform_source.dart';
import 'package:echofold_app/playback/scratch_audio.dart';
import 'package:flutter_test/flutter_test.dart';

AudioChunkRecord _chunk(int seq, int start, int end, String session) =>
    AudioChunkRecord(
      id: '$session-c$seq',
      sessionId: session,
      chunkSeq: seq,
      state: ChunkState.sealed,
      createdAtUtcMs: 0,
      tempPath: '',
      finalPath: '/data/$session-$seq.m4a',
      capturedStartMs: start,
      capturedEndMs: end,
    );

PlaybackPlan _plan(String session) => PlaybackPlanner.plan(
  chunks: <AudioChunkRecord>[
    _chunk(0, 0, 1000, session),
    _chunk(1, 2000, 3000, session),
  ],
  startMs: 0,
  endMs: 3000,
);

PlaybackPlan _contiguousPlan(String session) => PlaybackPlanner.plan(
  chunks: <AudioChunkRecord>[
    _chunk(0, 0, 1000, session),
    _chunk(1, 1000, 2000, session),
  ],
  startMs: 0,
  endMs: 2000,
);

final class _FakeEngine implements PlaybackAudioEngine {
  final StreamController<int> _positions = StreamController<int>.broadcast(
    sync: true,
  );
  final StreamController<bool> _playing = StreamController<bool>.broadcast(
    sync: true,
  );
  final List<int> seeks = <int>[];
  final List<double> speeds = <double>[];
  final List<String> loadedChunks = <String>[];
  int playCalls = 0;
  int unloadCalls = 0;
  bool _isPlaying = false;
  int position = 0;

  /// 只作用于下一次 seek；阻塞期间位置与完成顺序都可与后续操作交错。
  Completer<void>? seekGate;

  /// 只作用于下一次 pause；用于交错旧暂停回执与随后开始的新操作。
  Completer<void>? pauseGate;

  @override
  Stream<int> get positionSessionMs => _positions.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  int get positionMs => position;

  @override
  bool get isPlaying => _isPlaying;

  @override
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) async {
    loadedChunks
      ..clear()
      ..addAll(plan.clips.map((PlaybackClip clip) => clip.path));
    final PlaybackTimeline timeline = PlaybackTimeline(plan);
    position = timeline.locate(initialSessionMs).sessionMs;
    return LoadedPlayback(plan, timeline);
  }

  @override
  Future<void> play() async {
    playCalls += 1;
    _isPlaying = true;
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    final Completer<void>? gate = pauseGate;
    pauseGate = null;
    if (gate != null) await gate.future;
    _isPlaying = false;
    _playing.add(false);
  }

  @override
  Future<void> seekToSessionMs(int sessionMs) async {
    seeks.add(sessionMs);
    final Completer<void>? gate = seekGate;
    seekGate = null;
    if (gate != null) await gate.future;
    position = sessionMs;
  }

  @override
  Future<void> setSpeed(double speed) async => speeds.add(speed);

  void emitPosition(int sessionMs) {
    position = sessionMs;
    _positions.add(sessionMs);
  }

  @override
  Future<void> unload() async {
    unloadCalls += 1;
    position = 0;
  }

  @override
  Future<void> dispose() async {
    await _positions.close();
    await _playing.close();
  }
}

final class _FakeSource implements PlaybackMediaSource {
  _FakeSource(this.plans);

  final Map<String, PlaybackPlan> plans;
  final Map<String, Completer<void>> gates = <String, Completer<void>>{};
  final List<String> calls = <String>[];

  @override
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  }) async {
    calls.add(sessionId);
    final Completer<void>? gate = gates[sessionId];
    if (gate != null) await gate.future;
    final PlaybackPlan plan = plans[sessionId]!;
    if (startMs == null && endMs == null && chunkIds == null) return plan;
    return PlaybackPlanner.plan(
      chunks: <AudioChunkRecord>[
        for (int index = 0; index < plan.clips.length; index++)
          AudioChunkRecord(
            id: plan.clips[index].chunkId,
            sessionId: sessionId,
            chunkSeq: index,
            state: ChunkState.sealed,
            createdAtUtcMs: 0,
            tempPath: '',
            finalPath: plan.clips[index].path,
            capturedStartMs: plan.clips[index].sessionStartMs,
            capturedEndMs: plan.clips[index].sessionEndMs,
          ),
      ],
      startMs: startMs ?? plan.startMs,
      endMs: endMs ?? plan.endMs,
    );
  }
}

final class _FakeWaveform implements PlaybackWaveformSource {
  final List<AmplitudePoint> points = <AmplitudePoint>[
    const AmplitudePoint(monoNs: 0, capturedEndMs: 0, rms: 0.2, peak: 0.2),
    const AmplitudePoint(monoNs: 0, capturedEndMs: 1000, rms: 0.8, peak: 0.8),
    const AmplitudePoint(monoNs: 0, capturedEndMs: 2000, rms: 0.4, peak: 0.4),
  ];

  @override
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    if (shouldCancel?.call() ?? false) return const <AmplitudePoint>[];
    onProgress?.call(points);
    return points;
  }
}

final class _FakeScratch implements ScratchAudioPort {
  _FakeScratch({this.gate});

  /// 只作用于下一次 start；测试可在第二次拖动前替换。
  Completer<ScratchSession>? gate;

  /// 只作用于下一次 release；用于验证 TapeStop 结果迟到不覆盖新手势。
  Completer<int>? releaseGate;
  ScratchException? startError;
  bool positionUnavailable = false;
  final List<List<ScratchSegment>> startedSegments = <List<ScratchSegment>>[];
  final List<int> startedPositions = <int>[];
  final List<int> startedGestures = <int>[];
  final List<double> rates = <double>[];
  final List<bool> smoothing = <bool>[];
  final List<int> seekPositions = <int>[];
  int releaseCalls = 0;
  int stopCalls = 0;
  int releaseResult = 0;
  int currentPosition = 0;
  int releaseTapeStopMs = -1;
  int? _activeGesture;

  List<String> get startedPaths => startedSegments
      .expand((List<ScratchSegment> segments) => segments)
      .map((ScratchSegment segment) => segment.path)
      .toList(growable: false);

  @override
  Future<ScratchSession> start({
    required int gestureId,
    required String sessionId,
    required List<ScratchSegment> segments,
    required int positionMs,
    required double rate,
    bool smoothing = true,
  }) async {
    startedGestures.add(gestureId);
    startedSegments.add(segments);
    startedPositions.add(positionMs);
    this.smoothing.add(smoothing);
    if (startError != null) throw startError!;
    final Completer<ScratchSession>? pending = gate;
    if (pending != null) {
      final ScratchSession session = await pending.future;
      _activeGesture = gestureId;
      currentPosition = session.positionMs;
      return session;
    }
    _activeGesture = gestureId;
    currentPosition = positionMs;
    final int windowStart = math.max(
      segments.first.sessionStartMs,
      positionMs - 6000,
    );
    final int windowEnd = math.min(
      segments.last.sessionEndMs,
      positionMs + 15000,
    );
    return ScratchSession(
      positionMs: positionMs,
      windowStartMs: windowStart,
      windowEndMs: windowEnd,
    );
  }

  @override
  Future<void> setRate(
    double rate, {
    required int gestureId,
    bool smoothing = true,
  }) async {
    if (_activeGesture != gestureId) return;
    rates.add(rate);
    this.smoothing.add(smoothing);
  }

  @override
  Future<void> seek({
    required int gestureId,
    required int positionMs,
  }) async {
    if (_activeGesture != gestureId) return;
    currentPosition = positionMs;
    seekPositions.add(positionMs);
  }

  @override
  Future<int> release({
    required int gestureId,
    required int tapeStopMs,
    required TapeStopEasing easing,
  }) async {
    if (_activeGesture != gestureId) return currentPosition;
    releaseCalls += 1;
    releaseTapeStopMs = tapeStopMs;
    final Completer<int>? pending = releaseGate;
    releaseGate = null;
    final int result = pending != null ? await pending.future : releaseResult;
    // 只为仍属本手势的会话写回；旧手势的迟到结果不得改动已接管的新手势。
    if (_activeGesture == gestureId) {
      currentPosition = result;
      _activeGesture = null;
    }
    return result;
  }

  @override
  Future<int> stop({int? gestureId}) async {
    if (gestureId != null &&
        _activeGesture != null &&
        _activeGesture != gestureId) {
      return currentPosition;
    }
    stopCalls += 1;
    _activeGesture = null;
    return currentPosition;
  }

  @override
  Future<int> positionMs({required int gestureId}) async {
    if (positionUnavailable || _activeGesture != gestureId) return -1;
    return currentPosition;
  }

  @override
  Future<void> dispose() async {}
}

PlaybackController _controller({
  required _FakeEngine engine,
  required _FakeSource source,
  required _FakeScratch scratch,
  _FakeWaveform? waveform,
  ScratchConfig config = const ScratchConfig(),
}) => PlaybackController(
  engine: engine,
  source: source,
  waveformSource: waveform ?? _FakeWaveform(),
  scratch: scratch,
  scratchConfig: config,
);

void main() {
  group('PlaybackController 会话边界', () {
    test('打开会话加载真实片段落点但不自动播放', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startSession('s1');
      expect(engine.playCalls, 0);
      expect(engine.loadedChunks, <String>['/data/s1-0.m4a', '/data/s1-1.m4a']);
      expect(controller.value.sessionId, 's1');
      expect(controller.value.positionMs, 0);
      expect(controller.value.durationMs, 3000);
      await Future<void>.delayed(Duration.zero);
      expect(controller.value.amplitudes, isNotEmpty);
      expect(controller.value.playing, isFalse);
    });

    test('切到新会话后旧搓碟 start 迟到不写入新位置或路径', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
        's2': _plan('s2'),
      });
      final Completer<ScratchSession> gate = Completer<ScratchSession>();
      final _FakeScratch scratch = _FakeScratch(gate: gate);
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      final Future<void> pending = controller.beginScratch();
      // 原生 start 尚未返回时切换会话。
      await controller.startSession('s2');
      expect(controller.value.sessionId, 's2');
      expect(scratch.stopCalls, greaterThanOrEqualTo(1));
      gate.complete(
        const ScratchSession(
          positionMs: 999,
          windowStartMs: 0,
          windowEndMs: 2000,
        ),
      );
      await pending;

      expect(controller.value.sessionId, 's2');
      expect(controller.value.phase, isNot(PlaybackPhase.scratching));
      expect(controller.value.positionMs, 0, reason: '旧路径/位置不得应用到新会话');
      expect(engine.loadedChunks, <String>['/data/s2-0.m4a', '/data/s2-1.m4a']);
    });

    test('切到新会话后旧普通播放载入迟到不覆盖新会话', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
        's2': _plan('s2'),
      });
      final Completer<void> slow = Completer<void>();
      source.gates['s1'] = slow;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      final Future<void> pending = controller.startSession('s1');
      await Future<void>.delayed(Duration.zero);
      await controller.startSession('s2');
      slow.complete();
      await pending;

      expect(controller.value.sessionId, 's2');
      expect(engine.loadedChunks, <String>['/data/s2-0.m4a', '/data/s2-1.m4a']);
      expect(controller.value.positionMs, 0);
    });

    test('搓碟松手 TapeStop 后只同步位置且绝不自动播放', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..releaseResult = 1800;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.play();
      expect(engine.playCalls, 1);
      await controller.beginScratch();
      expect(engine.isPlaying, isFalse, reason: '有声搓碟从拖动开始暂停普通播放');
      expect(scratch.startedPositions.single, 2500);
      expect(scratch.startedSegments.single.single.path, '/data/s1-1.m4a');
      controller.updateScratchRate(-2);
      await Future<void>.delayed(Duration.zero);
      expect(scratch.rates.single, -2);
      await controller.endScratch();

      expect(controller.value.phase, PlaybackPhase.paused);
      expect(
        controller.value.positionMs,
        2500,
        reason: '暂停落点固定为最后的手指位置，不采用 TapeStop 滞后读头',
      );
      expect(engine.seeks.last, 2500);
      expect(scratch.releaseTapeStopMs, 180);
      expect(engine.playCalls, 1, reason: 'TapeStop 结束不得自动恢复普通播放');
    });

    test('搓碟越过块尾/块头时钳在真实音频边界，不回卷到文件本地 0', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..releaseResult = 99999;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2900);
      await controller.beginScratch();
      controller.updateScratchDisplacement(500);
      await controller.endScratch();
      expect(controller.value.positionMs, 3000, reason: '块尾钳制，不发生本地游标回卷');

      scratch.releaseResult = -500;
      await controller.startAt('s1', 2100);
      await controller.beginScratch();
      controller.updateScratchDisplacement(-500);
      await controller.endScratch();
      expect(
        controller.value.positionMs,
        2000,
        reason: '第二块块头对应绝对 2000ms，不是文件内 0',
      );
    });

    test('真实相邻块在搓碟窗口内可跨块继续拖动，不把分块当逻辑终点', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..releaseResult = 1500;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 900);
      await controller.beginScratch();
      // 900ms 靠近 1000ms 块边界，窗口应同时包含两块。
      expect(scratch.startedSegments.single, hasLength(2));
      expect(scratch.startedSegments.single.first.path, '/data/s1-0.m4a');
      expect(scratch.startedSegments.single.last.path, '/data/s1-1.m4a');
      controller.updateScratchDisplacement(600);
      await controller.endScratch();
      expect(controller.value.positionMs, 1500, reason: '可跨真实相邻块到 1.5 秒');
    });

    test('平台搓碟不可用时退化为静默拖动并在松手 seek 至目标', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()
        ..startError = const ScratchException('SCRATCH_UNAVAILABLE', '未注册');
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 500);
      await controller.beginScratch();
      expect(controller.value.phase, PlaybackPhase.scratching);
      expect(controller.value.scratchAvailable, isFalse);
      await controller.endScratch();
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(scratch.releaseCalls, 0, reason: '后备路径不调用原生 release');
      expect(engine.seeks.last, 500);
    });

    test('拖动只移动位置，松手只 seek 一次且保持暂停', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.play();
      final int seeksBefore = engine.seeks.length;
      await controller.beginScratch();
      controller.updateScratchDisplacement(-300);
      controller.updateScratchDisplacement(-200);
      expect(engine.seeks.length, seeksBefore, reason: '拖动过程不得频繁 seek');
      expect(controller.value.positionMs, 2000);
      await controller.endScratch();
      expect(engine.seeks.length, seeksBefore + 1);
      expect(engine.seeks.last, 2000);
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(engine.playCalls, 1, reason: '松手默认不恢复播放');
    });

    test('缺口定位吸附下一块，不落到文件本地起点', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 500);
      await controller.seek(1500);
      expect(engine.seeks.last, 2000);
      expect(controller.value.positionMs, 2000);
    });

    test('关闭搓碟缓动仍有变调拖动，只关插值与 TapeStop', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..releaseResult = 2600;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
        config: const ScratchConfig(enabled: false),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.beginScratch();
      expect(scratch.startedSegments, isNotEmpty);
      expect(scratch.smoothing.first, isFalse, reason: '起点不做速率插值');
      controller.updateScratchRate(-1.5);
      await Future<void>.delayed(Duration.zero);
      expect(scratch.smoothing.last, isFalse);
      expect(scratch.rates.last, -1.5);
      await controller.endScratch();
      expect(scratch.releaseTapeStopMs, 0, reason: '缓动关闭时立即停止');
    });

    test('挂起阶段按位移推进绝对位置，就绪后先 seek 再补发最新速率', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final Completer<ScratchSession> gate = Completer<ScratchSession>();
      final _FakeScratch scratch = _FakeScratch(gate: gate);
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      final Future<void> pending = controller.beginScratch();
      await Future<void>.delayed(Duration.zero);
      controller.updateScratchDisplacement(400);
      controller.updateScratchRate(-1.5);
      expect(scratch.rates, isEmpty, reason: '未就绪不得提前出声');
      expect(controller.value.positionMs, 1400);

      gate.complete(
        const ScratchSession(
          positionMs: 1000,
          windowStartMs: 0,
          windowEndMs: 2000,
        ),
      );
      await pending;

      expect(controller.value.phase, PlaybackPhase.scratching);
      expect(scratch.seekPositions.last, 1400, reason: '挂起位移要交接给采样游标');
      expect(scratch.rates.last, -1.5, reason: '就绪后补发本手势最新速率');
      expect(controller.value.positionMs, 1400, reason: '首个 poll 不得回跳');
    });

    test('短拖未就绪松手立即静默 seek 到目标且不调用 release', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final Completer<ScratchSession> gate = Completer<ScratchSession>();
      final _FakeScratch scratch = _FakeScratch(gate: gate);
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      final Future<void> pending = controller.beginScratch();
      await Future<void>.delayed(Duration.zero);
      controller.updateScratchDisplacement(320);
      await controller.endScratch();

      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.positionMs, 1320);
      expect(engine.seeks.last, 1320);
      expect(scratch.releaseCalls, 0, reason: '未就绪的短拖不等待 TapeStop');
      expect(scratch.rates, isEmpty);

      gate.complete(
        const ScratchSession(
          positionMs: 1000,
          windowStartMs: 0,
          windowEndMs: 2000,
        ),
      );
      await pending;
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.positionMs, 1320, reason: '迟到的 start 不得覆盖松手目标');
    });

    test('旧手势 start 迟到只停止自己，不污染已开始的新手势', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final Completer<ScratchSession> first = Completer<ScratchSession>();
      final Completer<ScratchSession> second = Completer<ScratchSession>();
      final _FakeScratch scratch = _FakeScratch(gate: first);
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      final Future<void> firstStart = controller.beginScratch();
      await Future<void>.delayed(Duration.zero);
      await controller.endScratch();

      scratch.gate = second;
      final Future<void> secondStart = controller.beginScratch();
      await Future<void>.delayed(Duration.zero);
      expect(controller.value.phase, PlaybackPhase.scratching);

      first.complete(
        const ScratchSession(
          positionMs: 500,
          windowStartMs: 0,
          windowEndMs: 2000,
        ),
      );
      await firstStart;
      expect(controller.value.phase, PlaybackPhase.scratching);
      expect(controller.value.positionMs, 1000, reason: '旧 start 的落点不得写入新手势');

      second.complete(
        const ScratchSession(
          positionMs: 1000,
          windowStartMs: 0,
          windowEndMs: 2000,
        ),
      );
      await secondStart;
      expect(controller.value.positionMs, 1000);
      expect(scratch.startedGestures.toSet(), hasLength(2));
    });

    test('从块头向左拖仍包含上一真实相邻块', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1050);
      await controller.beginScratch();
      expect(scratch.startedSegments.single, hasLength(2));
      expect(scratch.startedSegments.single.first.sessionEndMs, 1000);
      await controller.endScratch();
    });

    test('部分片段把块内 startMs 一起交给原生解码', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startSegment('s1', 'seg-1', startMs: 2500, endMs: 3000);
      await controller.beginScratch();
      final ScratchSegment segment = scratch.startedSegments.single.single;
      expect(segment.startMs, 500, reason: '2500ms 在 2000ms 起的块内偏移 500ms');
      expect(segment.sessionStartMs, 2500);
      await controller.endScratch();
    });

    test('已知无有声能力时仍用同一拖动方向静默定位', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()
        ..startError = const ScratchException('SCRATCH_UNAVAILABLE', '未注册');
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      // 第一次失败后能力标记为 false；第二次拖动不再尝试原生。
      await controller.beginScratch();
      await controller.endScratch();
      final int startsBefore = scratch.startedSegments.length;

      await controller.beginScratch();
      controller.updateScratchDisplacement(-300);
      controller.updateScratchRate(-2);
      expect(controller.value.positionMs, 700);
      await controller.endScratch();
      expect(scratch.startedSegments.length, startsBefore);
      expect(engine.seeks.last, 700);
    });

    test('倍速只接受正向值并下发给普通播放器', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 0);
      await controller.setSpeed(2);
      await controller.setSpeed(-1);
      expect(engine.speeds, <double>[2, 0.5]);
    });

    test('从转写段启动带范围且默认自动播放', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      await controller.startSegment('s1', 'seg-1', startMs: 2500, endMs: 3000);
      expect(controller.value.segmentId, 'seg-1');
      expect(controller.value.positionMs, 2500);
      expect(controller.value.durationMs, 3000);
      expect(engine.playCalls, 1);
    });

    test('跨块瞬间本地游标 0 不得把播放位置拉回文件起点', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: _FakeScratch(),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.play();
      engine.emitPosition(0);
      expect(controller.value.positionMs, 2500, reason: '块切换的本地 0 不能撞回会话起点');
      engine.emitPosition(2600);
      expect(controller.value.positionMs, 2600);
    });

    test('手势进行中原生读头漂移不改写画面位置', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      await controller.beginScratch();
      // 手指已把位置推进到 1000；后台读头此刻却停在一个不同值。
      controller.updateScratchDisplacement(-300);
      expect(controller.value.positionMs, 700);
      scratch.currentPosition = 1900;
      // 超过轮询周期，读头即使漂移也不得回写 _positionMs。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        controller.value.positionMs,
        700,
        reason: '手势进行中画面位置只来自手指，原生读头不得争夺位置',
      );
      await controller.endScratch();
    });

    test('旧手势 TapeStop 迟到结果不覆盖已开始的新手势', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final Completer<int> releaseGate = Completer<int>();
      final _FakeScratch scratch = _FakeScratch()..releaseGate = releaseGate;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      await controller.beginScratch();
      // 旧手势松手，但 TapeStop 结果尚未返回。
      final Future<void> ending = controller.endScratch();
      await Future<void>.delayed(Duration.zero);
      // 新手势已接手并被推进到 1200。
      await controller.beginScratch();
      controller.updateScratchDisplacement(200);
      expect(controller.value.positionMs, 1200);
      // 旧 TapeStop 现在返回一个陈旧落点。
      releaseGate.complete(500);
      await ending;
      expect(
        controller.value.positionMs,
        1200,
        reason: '旧手势的迟到结果不得把新手势位置拉回',
      );
      expect(controller.value.phase, PlaybackPhase.scratching);
    });
  });

  group('交错回执', () {
    test('阻塞中的旧 seek 回执不得覆盖随后暂停与新定位的公开状态', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      // 已知无有声能力：位置与播放态只走普通引擎，便于确定性阻塞。
      final _FakeScratch scratch = _FakeScratch()
        ..startError = const ScratchException('SCRATCH_UNAVAILABLE', '未注册');
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 500);
      await controller.play();
      expect(controller.value.phase, PlaybackPhase.playing);
      expect(engine.playCalls, 1);

      // 旧 seek 在引擎里阻塞；公开位置已先呈现其目标。
      final Completer<void> seekGate = Completer<void>();
      engine.seekGate = seekGate;
      final Future<void> oldSeek = controller.seek(1000);
      await Future<void>.delayed(Duration.zero);
      expect(controller.value.positionMs, 1000);

      // 新命令：暂停，随后再定位到更远处。
      final Completer<void> pauseGate = Completer<void>();
      engine.pauseGate = pauseGate;
      final Future<void> pausing = controller.pause();
      await Future<void>.delayed(Duration.zero);
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.playing, isFalse);

      final Future<void> newSeek = controller.seek(2000);
      await newSeek;
      expect(controller.value.positionMs, 2000);
      expect(controller.value.phase, PlaybackPhase.paused);

      // 放行旧 seek 与暂停回执：它们只能结束自己，不能改写新一轮结果。
      seekGate.complete();
      pauseGate.complete();
      await oldSeek;
      await pausing;

      expect(controller.value.positionMs, 2000);
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.playing, isFalse);
      expect(engine.isPlaying, isFalse, reason: '旧回执不得恢复播放');
      expect(engine.seeks.last, 2000);
      expect(engine.playCalls, 1, reason: '旧 seek 不得补发新的播放命令');
    });
  });
}
