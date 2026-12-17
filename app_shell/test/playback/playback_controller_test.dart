import 'dart:async';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/playback/playback_controller.dart';
import 'package:echofold_app/playback/playback_engine.dart';
import 'package:echofold_app/playback/playback_media_source.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_timeline.dart';
import 'package:echofold_app/playback/playback_waveform_source.dart';
import 'package:echofold_app/playback/scratch_audio.dart';
import 'package:flutter/foundation.dart';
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

PlaybackPlan _contiguousPlan(String session, {int chunks = 2}) =>
    PlaybackPlanner.plan(
      chunks: <AudioChunkRecord>[
        for (int index = 0; index < chunks; index++)
          _chunk(index, index * 1000, (index + 1) * 1000, session),
      ],
      startMs: 0,
      endMs: chunks * 1000,
    );

/// 10 条首尾相接的 60 秒块，覆盖 0..600000ms。
PlaybackPlan _longPlan(String session) => PlaybackPlan(
  clips: <PlaybackClip>[
    for (int index = 0; index < 10; index++)
      PlaybackClip(
        chunkId: '$session-$index',
        path: '/data/$session-$index.m4a',
        startMs: 0,
        endMs: 60000,
        sessionStartMs: index * 60000,
        sessionEndMs: (index + 1) * 60000,
      ),
  ],
  unavailable: const <PlaybackGap>[],
  complete: true,
  startMs: 0,
  endMs: 600000,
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

  /// 模拟 just_audio：play() 的 Future 直到停止才 resolve。
  bool hangPlay = false;

  /// false 时 play() 不立即推送 playing=true，便于模拟迟到的旧暂停事件。
  bool emitPlayingOnPlay = true;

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
    return LoadedPlayback(timeline);
  }

  @override
  Future<void> play() {
    playCalls += 1;
    _isPlaying = true;
    if (emitPlayingOnPlay) _playing.add(true);
    return hangPlay ? Completer<void>().future : Future<void>.value();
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

  void emitPlaying(bool value) {
    _isPlaying = value;
    _playing.add(value);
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
  final List<int?> priorities = <int?>[];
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
    priorities.add(priorityMs);
    if (shouldCancel?.call() ?? false) return const <AmplitudePoint>[];
    onProgress?.call(points);
    return points;
  }
}

final class _FakeScratch implements ScratchAudioPort {
  _FakeScratch({this.gate});

  /// 只作用于下一次 start；测试可在下一次拖动前替换。
  Completer<ScratchSession>? gate;

  /// 只作用于下一次 transition；用于验证过渡进行中的轮询/接管。
  Completer<int>? transitionGate;

  /// gate 放行后再失败，用于模拟 start 迟到失败且用户已松手。
  bool failAfterGate = false;
  ScratchException? startError;
  bool positionUnavailable = false;

  /// 假读头立即跟随绝对目标，便于确定性断言落点。
  bool followDrag = true;

  /// 非空时 stop 返回该“最终已播位置”，用于验证交接不回跳。
  int? stopResult;

  final List<List<ScratchSegment>> startedSegments = <List<ScratchSegment>>[];
  final List<int> startedPositions = <int>[];
  final List<int> startedGestures = <int>[];
  final List<double> startRates = <double>[];
  final List<({int positionMs, int inertiaMs})> drags =
      <({int positionMs, int inertiaMs})>[];
  final List<({double targetRate, int durationMs})> transitions =
      <({double targetRate, int durationMs})>[];
  final List<int> seekPositions = <int>[];
  int stopCalls = 0;
  int currentPosition = 0;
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
  }) async {
    startedGestures.add(gestureId);
    startedSegments.add(segments);
    startedPositions.add(positionMs);
    startRates.add(rate);
    if (startError != null) throw startError!;
    _activeGesture = gestureId;
    final Completer<ScratchSession>? pending = gate;
    gate = null;
    if (pending != null) {
      final ScratchSession session = await pending.future;
      if (failAfterGate) {
        throw startError ??
            const ScratchException('SCRATCH_UNAVAILABLE', '启动失败');
      }
      if (_activeGesture == gestureId) currentPosition = session.positionMs;
      return session;
    }
    currentPosition = positionMs;
    return ScratchSession(positionMs: positionMs);
  }

  @override
  Future<void> drag({
    required int gestureId,
    required int positionMs,
    required int inertiaMs,
  }) async {
    if (_activeGesture != gestureId) return;
    drags.add((positionMs: positionMs, inertiaMs: inertiaMs));
    if (followDrag) currentPosition = positionMs;
  }

  @override
  Future<int> transition({
    required int gestureId,
    required double targetRate,
    required int durationMs,
  }) async {
    if (_activeGesture != gestureId) return -1;
    transitions.add((targetRate: targetRate, durationMs: durationMs));
    final Completer<int>? pending = transitionGate;
    transitionGate = null;
    if (pending != null) return pending.future;
    return currentPosition;
  }

  @override
  Future<int> stop({int? gestureId}) async {
    if (gestureId != null &&
        _activeGesture != null &&
        _activeGesture != gestureId) {
      return currentPosition;
    }
    stopCalls += 1;
    if (gestureId == null || _activeGesture == gestureId) {
      _activeGesture = null;
    }
    if (stopResult != null) currentPosition = stopResult!;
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
  ValueListenable<ScratchConfig>? settings,
}) => PlaybackController(
  engine: engine,
  source: source,
  waveformSource: waveform ?? _FakeWaveform(),
  scratch: scratch,
  scratchConfig: config,
  scratchSettings: settings,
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
      await controller.startSession('s2');
      expect(controller.value.sessionId, 's2');
      expect(scratch.stopCalls, greaterThanOrEqualTo(1));
      gate.complete(
        const ScratchSession(positionMs: 999),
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
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startSegment('s1', 'seg-1', startMs: 2500, endMs: 3000);
      expect(controller.value.segmentId, 'seg-1');
      expect(controller.value.positionMs, 2500);
      expect(controller.value.durationMs, 3000);
      expect(controller.value.phase, PlaybackPhase.playing);
      expect(scratch.transitions.single.targetRate, 1.0);
      expect(engine.playCalls, 0, reason: '1× 稳态留在同一原生音轨');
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
      await controller.setSpeed(1.5);
      await controller.play();
      engine.emitPosition(0);
      expect(controller.value.positionMs, 2500, reason: '块切换的本地 0 不能撞回会话起点');
      engine.emitPosition(2600);
      expect(controller.value.positionMs, 2600);
    });
  });

  group('点击启停过渡', () {
    test('点击播放先原生加速到当前倍速，再交接普通保音高引擎', () async {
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

      await controller.startAt('s1', 2500);
      await controller.setSpeed(1.5);
      await controller.play();
      expect(scratch.startRates.single, 0, reason: '暂停起手从 0 速率开始');
      expect(scratch.transitions.single.targetRate, 1.5);
      expect(scratch.transitions.single.durationMs, 180);
      expect(engine.playCalls, 1);
      expect(controller.value.phase, PlaybackPhase.playing);
      expect(engine.seeks.last, 2500);
    });

    test('播放意图立即反映，不被 just_audio 永不 resolve 的 play Future 卡住', () async {
      final _FakeEngine engine = _FakeEngine()..hangPlay = true;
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
      await controller.setSpeed(1.5);
      final Future<void> pending = controller.play();
      expect(controller.value.phase, PlaybackPhase.playing);
      await pending;
      expect(controller.value.playing, isTrue);
      expect(engine.playCalls, 1);
    });

    test('点击暂停立即呈暂停意图，并用 TapeStop 时长减速到 0', () async {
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

      await controller.startAt('s1', 2500);
      await controller.play();
      final Future<void> pausing = controller.pause();
      expect(controller.value.phase, PlaybackPhase.paused);
      await pausing;

      expect(
        scratch.startRates.last,
        0,
        reason: '1× 稳态直接在读头上减速，不重启会话',
      );
      expect(scratch.startedGestures, hasLength(1));
      expect(scratch.transitions.last.targetRate, 0);
      expect(scratch.transitions.last.durationMs, 180);
      expect(engine.isPlaying, isFalse);
      expect(controller.value.playing, isFalse);
      expect(controller.value.phase, PlaybackPhase.paused);
    });

    test('EOF 不保留假播放状态，再播放从首个可播点重来', () async {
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
      await controller.setSpeed(1.5);
      await controller.play();
      engine.emitPosition(3000);
      engine.emitPlaying(false);
      expect(controller.value.phase, PlaybackPhase.ended);
      expect(controller.value.playing, isFalse);

      await controller.play();
      expect(engine.seeks, contains(0));
      expect(controller.value.phase, PlaybackPhase.playing);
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
  });

  group('搓碟手势', () {
    test('暂停中拖动松手保持暂停，目标 0 用拖动惯性时长', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
        config: const ScratchConfig(dragInertiaMs: 100, tapeStopMs: 180),
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.beginScratch();
      expect(controller.value.phase, PlaybackPhase.scratching);
      expect(scratch.startRates.single, 0, reason: '暂停起手 0 速率');
      final int seeksBefore = engine.seeks.length;
      controller.updateScratchDisplacement(-300);
      controller.updateScratchDisplacement(-200);
      expect(scratch.drags.last.positionMs, 2000);
      expect(scratch.drags.last.inertiaMs, 100);
      expect(engine.seeks.length, seeksBefore, reason: '拖动过程不得频繁 seek');
      await controller.endScratch();

      expect(controller.value.phase, PlaybackPhase.paused);
      expect(scratch.transitions.last.targetRate, 0);
      expect(scratch.transitions.last.durationMs, 100);
      expect(engine.seeks.length, seeksBefore + 1);
      expect(engine.seeks.last, 2000);
      expect(engine.playCalls, 0, reason: '原本暂停，松手不得自动播放');
    });

    test('播放中拖动松手恢复播放，目标倍速用 TapeStop 时长', () async {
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

      await controller.startAt('s1', 2500);
      await controller.setSpeed(1.5);
      await controller.play();
      await controller.beginScratch();
      expect(
        scratch.startRates.last,
        0,
        reason: '播放中先 0 速预热，原生就绪后再让普通播放器让位',
      );
      controller.updateScratchDisplacement(-200);
      await controller.endScratch();

      expect(controller.value.phase, PlaybackPhase.playing);
      expect(scratch.transitions.last.targetRate, 1.5);
      expect(scratch.transitions.last.durationMs, 180);
      expect(engine.playCalls, 2, reason: '松手后交接普通引擎继续播放');
      expect(controller.value.positionMs, 2300);
    });

    test('画面位置只跟随原生实际读头，不被手指目标强制改写', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..followDrag = false;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      await controller.beginScratch();
      controller.updateScratchDisplacement(-300);
      expect(scratch.drags.last.positionMs, 700);
      expect(
        controller.value.positionMs,
        1000,
        reason: '原生读头尚未推进时画面不得直接跳到手指目标',
      );
      scratch.currentPosition = 650;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.positionMs, 650, reason: '实际音频位置优先');
      await controller.endScratch();
    });

    test('start 未就绪时累计绝对目标，就绪后补发一次 drag', () async {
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
      expect(scratch.drags, isEmpty, reason: '未就绪不得提前出声');
      expect(controller.value.positionMs, 1000, reason: '不强行跟指');

      gate.complete(
        const ScratchSession(positionMs: 1000),
      );
      await pending;
      expect(scratch.drags.last.positionMs, 1400, reason: '就绪后补发累计目标');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.positionMs, 1400);
      await controller.endScratch();
    });

    test('短拖 start 未就绪松手静默落到手势目标且不完成过渡', () async {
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
      expect(engine.seeks, isEmpty, reason: 'start 未返回前不能伪造落点');

      gate.complete(
        const ScratchSession(positionMs: 1000),
      );
      await pending;
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.positionMs, 1320);
      expect(engine.seeks.last, 1320, reason: '短拖保证手势落点');
      expect(scratch.transitions, isEmpty, reason: '未出声的短拖直接静默落点');
      expect(scratch.stopCalls, greaterThanOrEqualTo(1));
    });

    test('真实相邻块在搓碟窗口内可跨块继续拖动，不把分块当逻辑终点', () async {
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

      await controller.startAt('s1', 900);
      await controller.beginScratch();
      expect(scratch.startedSegments.single, hasLength(2));
      controller.updateScratchDisplacement(600);
      await controller.endScratch();
      expect(controller.value.positionMs, 1500);
      expect(engine.seeks.last, 1500);
    });

    test('向原生传锚点所在的全部连续 clip，而不是只解全会话内存', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1', chunks: 6),
      });
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.beginScratch();
      expect(scratch.startedSegments.single, hasLength(6));
      expect(scratch.startedSegments.single.first.path, '/data/s1-0.m4a');
      expect(scratch.startedSegments.single.last.path, '/data/s1-5.m4a');
      await controller.endScratch();
    });

    test('真实缺口只有锚点连续片段，跨缺口拖动钳在片段边界', () async {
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

      await controller.startAt('s1', 500);
      await controller.beginScratch();
      expect(scratch.startedSegments.single, hasLength(1));
      controller.updateScratchDisplacement(2000);
      expect(scratch.drags.last.positionMs, 1000, reason: '不得把缺口当连续音频');
      await controller.endScratch();
      expect(controller.value.positionMs, 1000);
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

      await controller.startSegment(
        's1',
        'seg-1',
        startMs: 2500,
        endMs: 3000,
        autoPlay: false,
      );
      await controller.beginScratch();
      final ScratchSegment segment = scratch.startedSegments.single.single;
      expect(segment.startMs, 500, reason: '2500ms 在 2000ms 起的块内偏移 500ms');
      expect(segment.sessionStartMs, 2500);
      await controller.endScratch();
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
      controller.updateScratchDisplacement(-300);
      expect(controller.value.positionMs, 200);
      await controller.endScratch();
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(engine.seeks.last, 200);
      expect(scratch.transitions, isEmpty, reason: '后备路径不做原生过渡');
    });

    test('已知无有声能力时第二次拖动不再尝试原生', () async {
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
      await controller.beginScratch();
      await controller.endScratch();
      final int startsBefore = scratch.startedSegments.length;

      await controller.beginScratch();
      controller.updateScratchDisplacement(-300);
      expect(controller.value.positionMs, 700);
      await controller.endScratch();
      expect(scratch.startedSegments.length, startsBefore);
      expect(engine.seeks.last, 700);
    });

    test('原生读头失效立即降级为静默定位，不卡在假播放', () async {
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
      controller.updateScratchDisplacement(-300);
      scratch.positionUnavailable = true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.scratchAvailable, isFalse);
      await controller.endScratch();
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(engine.seeks.last, 700);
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
        const ScratchSession(positionMs: 500),
      );
      await firstStart;
      expect(controller.value.phase, PlaybackPhase.scratching);
      expect(controller.value.positionMs, 1000, reason: '旧 start 的落点不得写入新手势');

      second.complete(
        const ScratchSession(positionMs: 1000),
      );
      await secondStart;
      expect(controller.value.positionMs, 1000);
      expect(scratch.startedGestures.toSet(), hasLength(2));
      await controller.endScratch();
    });

    test('旧手势过渡结果迟到不覆盖已开始的新手势', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _contiguousPlan('s1'),
      });
      final Completer<int> transitionGate = Completer<int>();
      final _FakeScratch scratch = _FakeScratch()
        ..transitionGate = transitionGate;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      await controller.beginScratch();
      final Future<void> ending = controller.endScratch();
      await Future<void>.delayed(Duration.zero);
      // 新手势接手并被推进到 1200。
      await controller.beginScratch();
      controller.updateScratchDisplacement(200);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.positionMs, 1200);
      // 旧过渡现在返回一个陈旧落点。
      transitionGate.complete(500);
      await ending;
      expect(
        controller.value.positionMs,
        1200,
        reason: '旧手势的迟到结果不得把新手势位置拉回',
      );
      expect(controller.value.phase, PlaybackPhase.scratching);
      await controller.endScratch();
    });

    test('新的点击意图可接管正在进行的松手过渡', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final Completer<int> transitionGate = Completer<int>();
      final _FakeScratch scratch = _FakeScratch();
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.play();
      await controller.beginScratch();
      // 只为本次松手过渡安装闸门；点击播放自己的过渡已在上一步完成。
      scratch.transitionGate = transitionGate;
      final Future<void> ending = controller.endScratch();
      await Future<void>.delayed(Duration.zero);
      // 过渡仍在等待时点击暂停：新命令接管，旧结果不得再恢复播放。
      await controller.pause();
      expect(controller.value.phase, PlaybackPhase.paused);
      transitionGate.complete(9999);
      await ending;
      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.positionMs, isNot(9999));
      expect(scratch.transitions.last.targetRate, 0);
    });

    test('搓碟配置由设置 Listenable 实时驱动过渡时长与惯性', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch();
      final ValueNotifier<ScratchConfig> settings =
          ValueNotifier<ScratchConfig>(
            const ScratchConfig(dragInertiaMs: 0, tapeStopMs: 0),
          );
      addTearDown(settings.dispose);
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
        settings: settings,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.beginScratch();
      controller.updateScratchDisplacement(-200);
      expect(scratch.drags.last.inertiaMs, 0);
      await controller.endScratch();
      expect(scratch.transitions.last.durationMs, 0);

      settings.value = const ScratchConfig(dragInertiaMs: 120, tapeStopMs: 240);
      expect(controller.value.scratch.dragInertiaMs, 120);
      await controller.beginScratch();
      controller.updateScratchDisplacement(100);
      expect(scratch.drags.last.inertiaMs, 120);
      await controller.endScratch();
      expect(scratch.transitions.last.durationMs, 120);
    });

    test('松手过渡进行中也刷新波形预取', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _longPlan('s1'),
      });
      final _FakeWaveform waveform = _FakeWaveform();
      final Completer<int> transitionGate = Completer<int>();
      final _FakeScratch scratch = _FakeScratch()
        ..transitionGate = transitionGate
        ..followDrag = false;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
        waveform: waveform,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 1000);
      await controller.beginScratch();
      controller.updateScratchDisplacement(200000);
      final Future<void> ending = controller.endScratch();
      await Future<void>.delayed(Duration.zero);
      scratch.currentPosition = 201000;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.positionMs, 201000);
      expect(
        waveform.priorities.last,
        201000,
        reason: '活动过渡中的实际位置也要驱动新波形窗口',
      );
      transitionGate.complete(201000);
      await ending;
      expect(controller.value.phase, PlaybackPhase.paused);
    });

    test('1× 稳态不交接普通引擎，读头继续推进并在真实边界再交接', () async {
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

      await controller.startAt('s1', 2500);
      await controller.play();
      expect(engine.playCalls, 0, reason: '1× 稳态优先同一原生音轨');
      expect(scratch.startedGestures, hasLength(1));
      scratch.currentPosition = 2600;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.value.positionMs, 2600);

      // 到达锚点连续片段真实尾端后交给普通引擎处理 EOF/缺口。
      scratch.currentPosition = 2990;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(engine.playCalls, 1);
      expect(engine.seeks.last, 2990);
      expect(controller.value.phase, PlaybackPhase.playing);

      // just_audio 在处理 EOF 时推送 playing=false：不能保留原生假播放。
      engine.emitPosition(3000);
      engine.emitPlaying(false);
      expect(controller.value.phase, PlaybackPhase.ended);
      expect(controller.value.playing, isFalse);
    });

    test('1× 稳态切换非 1× 倍速时无回跳交接普通引擎', () async {
      final _FakeEngine engine = _FakeEngine();
      final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
        's1': _plan('s1'),
      });
      final _FakeScratch scratch = _FakeScratch()..stopResult = 2680;
      final PlaybackController controller = _controller(
        engine: engine,
        source: source,
        scratch: scratch,
      );
      addTearDown(controller.dispose);

      await controller.startAt('s1', 2500);
      await controller.play();
      scratch.currentPosition = 2600;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await controller.setSpeed(1.5);

      expect(engine.speeds.last, 1.5);
      expect(engine.seeks.last, 2680, reason: '用 stop 返回的最终已播位置交接');
      expect(engine.playCalls, 1);
      expect(controller.value.phase, PlaybackPhase.playing);
    });

    test('松手交接采用 stop 的最终已播位置，不被旧过渡结果拉回', () async {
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

      await controller.startAt('s1', 2500);
      await controller.setSpeed(1.5);
      await controller.play();
      await controller.beginScratch();
      controller.updateScratchDisplacement(-300);
      // 过渡返回与轮询都会偏旧，stop 才是停止时真实已播位置。
      scratch.stopResult = 2150;
      await controller.endScratch();

      expect(scratch.transitions.last.targetRate, 1.5);
      expect(engine.seeks.last, 2150);
      expect(controller.value.positionMs, 2150);
      expect(controller.value.phase, PlaybackPhase.playing);
    });

    test('start 迟到失败且用户已松手时仍落到手势目标并恢复意图', () async {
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

      scratch
        ..failAfterGate = true
        ..startError = const ScratchException('SCRATCH_UNAVAILABLE', '启动失败');
      gate.complete(
        const ScratchSession(positionMs: 1000),
      );
      await pending;

      expect(controller.value.phase, PlaybackPhase.paused);
      expect(controller.value.phase, isNot(PlaybackPhase.scratching));
      expect(controller.value.positionMs, 1320);
      expect(engine.seeks.last, 1320);
      expect(controller.value.scratchAvailable, isFalse);
    });

    test('播放中搓碟不可用时松手恢复播放，丢弃手势期间的旧暂停事件', () async {
      final _FakeEngine engine = _FakeEngine()..emitPlayingOnPlay = false;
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

      await controller.startAt('s1', 2500);
      await controller.setSpeed(1.5);
      await controller.play();
      await controller.beginScratch();
      expect(controller.value.phase, PlaybackPhase.scratching);
      controller.updateScratchDisplacement(-200);
      await controller.endScratch();

      expect(controller.value.phase, PlaybackPhase.playing);
      expect(engine.seeks.last, 2300);
      // 恢复播放已发出，但 playing=true 尚未到达：迟到的旧暂停不得清掉意图。
      engine.emitPlaying(false);
      expect(controller.value.phase, PlaybackPhase.playing);
      engine.emitPlaying(true);
      expect(controller.value.phase, PlaybackPhase.playing);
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