import 'dart:async';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/playback/playback_controller.dart';
import 'package:echofold_app/playback/playback_engine.dart';
import 'package:echofold_app/playback/playback_media_source.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_timeline.dart';
import 'package:echofold_app/playback/playback_waveform_source.dart';
import 'package:echofold_app/playback/scratch_audio.dart'
    show ScratchConfig;
import 'package:flutter_test/flutter_test.dart';

/// 10 条首尾相接的 60 秒块，覆盖 0..600000ms。
PlaybackPlan _longPlan(String sessionId) => PlaybackPlan(
  clips: <PlaybackClip>[
    for (int index = 0; index < 10; index++)
      PlaybackClip(
        chunkId: '$sessionId-$index',
        path: '/data/$sessionId-$index.m4a',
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
  int position = 0;

  @override
  Stream<int> get positionSessionMs => _positions.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  int get positionMs => position;

  @override
  bool get isPlaying => false;

  @override
  Future<LoadedPlayback> load(
    PlaybackPlan plan, {
    required int initialSessionMs,
  }) async {
    final PlaybackTimeline timeline = PlaybackTimeline(plan);
    position = timeline.locate(initialSessionMs).sessionMs;
    return LoadedPlayback(plan, timeline);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seekToSessionMs(int sessionMs) async => position = sessionMs;

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {
    await _positions.close();
    await _playing.close();
  }
}

final class _FakeSource implements PlaybackMediaSource {
  _FakeSource(this.plans);

  final Map<String, PlaybackPlan> plans;

  @override
  Future<PlaybackPlan> loadPlan(
    String sessionId, {
    int? startMs,
    int? endMs,
    List<String>? chunkIds,
  }) async => plans[sessionId]!;
}

/// 可控波形来源：立即交付当前位置附近的一小块，然后挂起等测试放行，
/// 用来模拟“旧块仍在解码”时用户跳到别处。
final class _ControlledWaveform implements PlaybackWaveformSource {
  final List<({String sessionId, int? priorityMs})> requests =
      <({String sessionId, int? priorityMs})>[];
  final Map<String, List<AmplitudePoint>> pointsByKey =
      <String, List<AmplitudePoint>>{};
  final Map<String, Completer<List<AmplitudePoint>>> _gates =
      <String, Completer<List<AmplitudePoint>>>{};

  static List<AmplitudePoint> _pointsAround(int target) => <AmplitudePoint>[
    for (int offset = 0; offset <= 2000; offset += 40)
      AmplitudePoint(
        monoNs: 0,
        capturedEndMs: target + offset,
        rms: 0.5,
        peak: 0.6,
      ),
  ];

  List<AmplitudePoint> _pointsFor(String sessionId, int target) =>
      pointsByKey['$sessionId#$target'] ?? _pointsAround(target);

  @override
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final String session = sessionId ?? '';
    requests.add((sessionId: session, priorityMs: priorityMs));
    final int target = priorityMs ?? plan.startMs;
    final List<AmplitudePoint> points = _pointsFor(session, target);
    onProgress?.call(points);
    final Completer<List<AmplitudePoint>> gate = Completer<List<AmplitudePoint>>();
    _gates['$session#$target'] = gate;
    final List<AmplitudePoint> result = await gate.future;
    if (shouldCancel?.call() ?? false) return const <AmplitudePoint>[];
    return result;
  }

  void release(String sessionId, int target, {List<AmplitudePoint>? points}) {
    _gates
        .remove('$sessionId#$target')
        ?.complete(points ?? _pointsFor(sessionId, target));
  }
}

/// 总是失败的波形来源。
final class _FailingWaveform implements PlaybackWaveformSource {
  @override
  Future<List<AmplitudePoint>> load(
    PlaybackPlan plan, {
    int intervalMs = 40,
    String? sessionId,
    int? priorityMs,
    void Function(List<AmplitudePoint> points)? onProgress,
    bool Function()? shouldCancel,
  }) async => throw const PlaybackWaveformException(
    'WAVEFORM_UNAVAILABLE',
    '无法解码历史波形',
  );
}

PlaybackController _controller({
  required _FakeEngine engine,
  required PlaybackMediaSource source,
  required PlaybackWaveformSource waveform,
}) => PlaybackController(
  engine: engine,
  source: source,
  waveformSource: waveform,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('跳到远处立刻发起新窗口，不等旧块解码完，且只保留有限窗口', () async {
    final _FakeEngine engine = _FakeEngine();
    final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
      's1': _longPlan('s1'),
    });
    final _ControlledWaveform waveform = _ControlledWaveform();
    final PlaybackController controller = _controller(
      engine: engine,
      source: source,
      waveform: waveform,
    );
    addTearDown(controller.dispose);

    await controller.startSession('s1');
    expect(
      waveform.requests,
      <({String sessionId, int? priorityMs})>[
        (sessionId: 's1', priorityMs: 0),
      ],
    );

    await controller.seek(300000);
    expect(
      waveform.requests.length,
      2,
      reason: '跳到远处必须立即发起新窗口，不能继续等旧任务派发旧块',
    );
    expect(waveform.requests.last.priorityMs, 300000);
    expect(
      controller.value.amplitudes.every(
        (AmplitudePoint point) => point.capturedEndMs >= 150000,
      ),
      isTrue,
      reason: '新窗口合并时丢弃离当前位置过远的旧点，保持有限窗口',
    );

    // 旧块现在才解码完，迟到结果不得把旧区间塞回来。
    waveform.release('s1', 0);
    await Future<void>.delayed(Duration.zero);
    expect(
      controller.value.amplitudes.every(
        (AmplitudePoint point) => point.capturedEndMs >= 150000,
      ),
      isTrue,
      reason: '迟到旧窗口结果必须被 generation/request 令牌挡住',
    );

    waveform.release('s1', 300000);
    await Future<void>.delayed(Duration.zero);
    expect(controller.value.amplitudes, isNotEmpty);
  });

  test('换会话后旧会话的波形结果不污染新会话', () async {
    final _FakeEngine engine = _FakeEngine();
    final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
      's1': _longPlan('s1'),
      's2': _longPlan('s2'),
    });
    final _ControlledWaveform waveform = _ControlledWaveform();
    final PlaybackController controller = _controller(
      engine: engine,
      source: source,
      waveform: waveform,
    );
    addTearDown(controller.dispose);
    waveform.pointsByKey['s1#0'] = const <AmplitudePoint>[
      AmplitudePoint(monoNs: 0, capturedEndMs: 111, rms: 0.9, peak: 0.9),
    ];
    waveform.pointsByKey['s2#0'] = const <AmplitudePoint>[
      AmplitudePoint(monoNs: 0, capturedEndMs: 222, rms: 0.4, peak: 0.4),
    ];

    await controller.startSession('s1');
    await controller.startSession('s2');
    expect(controller.value.sessionId, 's2');
    expect(
      controller.value.amplitudes
          .map((AmplitudePoint point) => point.capturedEndMs),
      isNot(contains(111)),
      reason: '换会话必须清空旧波形',
    );

    waveform.release('s1', 0);
    waveform.release('s2', 0);
    await Future<void>.delayed(Duration.zero);

    final List<int> ends = controller.value.amplitudes
        .map((AmplitudePoint point) => point.capturedEndMs)
        .toList();
    expect(ends, contains(222));
    expect(ends, isNot(contains(111)), reason: '旧会话迟到的 111 不得出现在新会话');
  });

  test('波形失败只在空波形时给出可见消息，不阻塞回放', () async {
    final _FakeEngine engine = _FakeEngine();
    final _FakeSource source = _FakeSource(<String, PlaybackPlan>{
      's1': _longPlan('s1'),
    });
    final PlaybackController controller = _controller(
      engine: engine,
      source: source,
      waveform: _FailingWaveform(),
    );
    addTearDown(controller.dispose);

    await controller.startSession('s1');
    await Future<void>.delayed(Duration.zero);

    expect(controller.value.amplitudes, isEmpty);
    expect(controller.value.waveformMessage, '无法解码历史波形');
    expect(controller.value.waveformLoading, isFalse);
    expect(controller.value.failure, isNull, reason: '波形失败不是播放失败');
    expect(controller.value.canPlay, isTrue, reason: '波形缺失不能阻塞播放');
  });

  test('视口内没有真实包络时即使远处有点也判为空白', () {
    const PlaybackUi ui = PlaybackUi(
      sessionId: 's1',
      segmentId: null,
      phase: PlaybackPhase.paused,
      playing: false,
      positionMs: 100000,
      durationMs: 200000,
      speed: 1,
      amplitudes: <AmplitudePoint>[
        AmplitudePoint(monoNs: 0, capturedEndMs: 0, rms: 0.5, peak: 0.5),
        AmplitudePoint(monoNs: 0, capturedEndMs: 200000, rms: 0.5, peak: 0.5),
      ],
      waveformLoading: false,
      scratch: ScratchConfig(),
      scratchAvailable: true,
    );
    expect(
      ui.hasWaveformNear(100000, 6200),
      isFalse,
      reason: '远处缓存点不能让当前空白视口被误判为有波形',
    );
    expect(ui.hasWaveformNear(0, 6200), isTrue);
    expect(ui.hasWaveformNear(200000, 6200), isTrue);
  });
}
