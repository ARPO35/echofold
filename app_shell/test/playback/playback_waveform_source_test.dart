import 'dart:async';

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_waveform_source.dart';
import 'package:echofold_app/playback/scratch_audio.dart'
    show MethodChannelScratchAudio;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const MethodChannel _channel = MethodChannel(
  MethodChannelScratchAudio.playbackScratchChannel,
);

PlaybackPlan _plan(List<PlaybackClip> clips) => PlaybackPlan(
  clips: clips,
  unavailable: const <PlaybackGap>[],
  complete: true,
  startMs: clips.first.sessionStartMs,
  endMs: clips.last.sessionEndMs,
);

Map<String, Object?> _waveformResponse({
  List<int> offsets = const <int>[0, 500, 1000, 1500, 2000],
  List<int>? ends,
  double rms = 0.5,
  double peak = 0.7,
}) => <String, Object?>{
  'sampleRate': 0,
  'points': <Map<String, Object?>>[
    for (int index = 0; index < offsets.length; index++)
      <String, Object?>{
        'offsetMs': offsets[index],
        if (ends != null && index < ends.length) 'endOffsetMs': ends[index],
        'rms': rms,
        'peak': peak,
      },
  ],
};

PlaybackClip _clip(
  int index, {
  int startMs = 0,
  int endMs = 1000,
  int? sessionStartMs,
  int? sessionEndMs,
}) => PlaybackClip(
  chunkId: 'c$index',
  path: '/audio/c$index.m4a',
  startMs: startMs,
  endMs: endMs,
  sessionStartMs: sessionStartMs ?? index * 1000,
  sessionEndMs: sessionEndMs ?? (sessionStartMs ?? index * 1000) + (endMs - startMs),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('片段按块内起点映射回会话毫秒，逐块交付已排序进度', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _channel,
      (MethodCall call) async => _waveformResponse(),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    const List<PlaybackClip> clips = <PlaybackClip>[
      PlaybackClip(
        chunkId: 'c1',
        path: '/audio/c1.m4a',
        startMs: 500,
        endMs: 1500,
        sessionStartMs: 10000,
        sessionEndMs: 11000,
      ),
      PlaybackClip(
        chunkId: 'c2',
        path: '/audio/c2.m4a',
        startMs: 0,
        endMs: 1000,
        sessionStartMs: 20000,
        sessionEndMs: 21000,
      ),
    ];
    final List<List<AmplitudePoint>> progress = <List<AmplitudePoint>>[];
    final List<AmplitudePoint> points = await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(_plan(clips), intervalMs: 500, onProgress: progress.add);

    expect(
      points.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[10500, 11000, 20500, 21000],
      reason: '原生 offset 是文件内偏移，块内片段必须先减 startMs 再映射回会话毫秒',
    );
    expect(
      points.every((AmplitudePoint point) => point.peak == 0.7),
      isTrue,
      reason: '峰值必须取原生同桶实测值，不能拿 rms 冒充',
    );
    expect(progress.length, 2, reason: '每解出一块就交付一次，长会话不必等整场');
    expect(
      progress[0].map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[10500, 11000],
    );
    expect(
      progress[1].map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[20500, 21000],
    );
    for (final List<AmplitudePoint> block in progress) {
      final List<int> ordered = block
          .map((AmplitudePoint point) => point.capturedEndMs)
          .toList();
      final List<int> sorted = List<int>.of(ordered)..sort();
      expect(ordered, sorted, reason: '每个进度片段必须已排序');
    }
  });

  test('非整点窄裁剪按真实包络桶重叠范围保留样本', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _channel,
      (MethodCall call) async => _waveformResponse(
        offsets: const <int>[400, 480, 520, 560],
        rms: 0.3,
        peak: 0.4,
      ),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    const PlaybackClip clip = PlaybackClip(
      chunkId: 'c1',
      path: '/audio/c1.m4a',
      startMs: 505,
      endMs: 535,
      sessionStartMs: 1000,
      sessionEndMs: 1030,
    );
    final List<AmplitudePoint> points = await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(_plan(<PlaybackClip>[clip]), intervalMs: 40);

    expect(
      points.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[1015, 1030],
      reason: '30ms 片段落在两个 40ms 桶中，应按桶的真实重叠各保留一个点，不能整段空白',
    );
    expect(points.length, 2);
    expect(
      points.every((AmplitudePoint point) => point.peak == 0.4),
      isTrue,
    );
    expect(
      points.every(
        (AmplitudePoint point) =>
            point.capturedEndMs >= 1000 && point.capturedEndMs <= 1030,
      ),
      isTrue,
      reason: '不得把桶的重叠范围映射到片段之外',
    );
  });

  test('末尾不满桶按真实音频结尾收口，不画满整个 interval', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _channel,
      (MethodCall call) async => _waveformResponse(
        offsets: const <int>[0],
        ends: const <int>[35],
      ),
    );
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    const PlaybackClip clip = PlaybackClip(
      chunkId: 'c1',
      path: '/audio/c1.m4a',
      startMs: 0,
      endMs: 40,
      sessionStartMs: 1000,
      sessionEndMs: 1040,
    );
    final List<AmplitudePoint> points = await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(_plan(<PlaybackClip>[clip]), intervalMs: 40);

    expect(
      points.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[1035],
      reason: '最后一个桶只有 35ms 真实音频，不能凭 interval 画到 1040',
    );
  });

  test('长会话只解码当前位置附近窗口，块按距离由近及远', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final List<String> decodedPaths = <String>[];
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      decodedPaths.add(
        (call.arguments as Map<Object?, Object?>)['path']! as String,
      );
      return _waveformResponse(offsets: const <int>[0, 40, 80, 120, 160, 200]);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final List<PlaybackClip> clips = <PlaybackClip>[
      for (int index = 0; index < 30; index++)
        _clip(
          index,
          endMs: 60000,
          sessionStartMs: index * 60000,
          sessionEndMs: (index + 1) * 60000,
        ),
    ];
    final PlaybackPlan plan = PlaybackPlan(
      clips: clips,
      unavailable: const <PlaybackGap>[],
      complete: true,
      startMs: 0,
      endMs: 30 * 60000,
    );
    final List<AmplitudePoint> points = await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(plan, priorityMs: 903000);

    expect(
      decodedPaths.length,
      5,
      reason: '30 分钟会话只解码 ±2 分钟窗口覆盖到的 5 条 60 秒块，不能整场扫一遍',
    );
    expect(
      decodedPaths.first,
      '/audio/c15.m4a',
      reason: '当前位置所在块必须最先解码',
    );
    expect(
      decodedPaths.contains('/audio/c0.m4a') ||
          decodedPaths.contains('/audio/c29.m4a'),
      isFalse,
      reason: '不能把与当前位置无关的旧区间拿来等',
    );
    expect(
      points.every(
        (AmplitudePoint point) =>
            point.capturedEndMs >= 783000 && point.capturedEndMs <= 1023000,
      ),
      isTrue,
    );
  });

  test('中心落在相邻块交界时优先解码右侧块', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final List<String> decodedPaths = <String>[];
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      decodedPaths.add(
        (call.arguments as Map<Object?, Object?>)['path']! as String,
      );
      return _waveformResponse(
        offsets: const <int>[0, 40, 80],
        ends: const <int>[40, 80, 120],
      );
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final PlaybackPlan plan = PlaybackPlan(
      clips: <PlaybackClip>[
        _clip(0, endMs: 60000, sessionStartMs: 0, sessionEndMs: 60000),
        _clip(1, endMs: 60000, sessionStartMs: 60000, sessionEndMs: 120000),
      ],
      unavailable: const <PlaybackGap>[],
      complete: true,
      startMs: 0,
      endMs: 120000,
    );
    await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(plan, priorityMs: 60000);

    expect(
      decodedPaths.first,
      '/audio/c1.m4a',
      reason: '交界处优先右侧块，播放跨过边界时先拿到真正要播放的块',
    );
  });

  test('同一块与 interval 的包络复用缓存，不重复解码', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    int decodes = 0;
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      decodes++;
      return _waveformResponse();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final List<PlaybackClip> clips = <PlaybackClip>[
      _clip(0, startMs: 0, endMs: 1000, sessionStartMs: 0, sessionEndMs: 1000),
      _clip(1, startMs: 0, endMs: 1000, sessionStartMs: 1000, sessionEndMs: 2000),
    ];
    final NativePlaybackWaveformSource source = NativePlaybackWaveformSource(
      channel: _channel,
    );
    final List<AmplitudePoint> first = await source.load(_plan(clips));
    final int afterFirst = decodes;
    final List<AmplitudePoint> second = await source.load(_plan(clips));

    expect(afterFirst, 2);
    expect(decodes, afterFirst, reason: '第二次加载必须命中已缓存包络');
    expect(
      second.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      first.map((AmplitudePoint point) => point.capturedEndMs).toList(),
    );
  });

  test('取消后旧请求最多等正在解码的一块，不再派发后续块', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final List<String> decodedPaths = <String>[];
    Completer<Object?>? gate;
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) {
      final String path =
          (call.arguments as Map<Object?, Object?>)['path']! as String;
      decodedPaths.add(path);
      if (path == '/audio/c1.m4a') {
        gate = Completer<Object?>();
        return gate!.future;
      }
      return Future<Object?>.value(_waveformResponse());
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    final List<PlaybackClip> clips = <PlaybackClip>[
      _clip(1, startMs: 0, endMs: 1000, sessionStartMs: 0, sessionEndMs: 1000),
      _clip(2, startMs: 0, endMs: 1000, sessionStartMs: 1000, sessionEndMs: 2000),
      _clip(3, startMs: 0, endMs: 1000, sessionStartMs: 2000, sessionEndMs: 3000),
    ];
    final NativePlaybackWaveformSource source = NativePlaybackWaveformSource(
      channel: _channel,
    );
    bool cancel = false;
    final Future<List<AmplitudePoint>> pending = source.load(
      _plan(clips),
      shouldCancel: () => cancel,
    );
    await Future<void>.delayed(Duration.zero);
    expect(decodedPaths, <String>['/audio/c1.m4a'], reason: '第一块正在解码');

    cancel = true;
    gate!.complete(_waveformResponse());
    final List<AmplitudePoint> stale = await pending;
    expect(stale, isEmpty);
    expect(
      decodedPaths,
      <String>['/audio/c1.m4a'],
      reason: '旧请求在正在解码的块返回后必须停止，不能继续派发后续块',
    );

    // 新位置的新请求可以立即使用同一 source 继续，无需等旧任务清空队列。
    final List<AmplitudePoint> fresh = await source.load(_plan(clips));
    expect(fresh, isNotEmpty);
    expect(
      decodedPaths,
      containsAll(<String>['/audio/c2.m4a', '/audio/c3.m4a']),
      reason: '新请求应继续解码当前位置附近的块',
    );
  });
}
