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

Map<String, Object?> _waveformResponse() => <String, Object?>{
  'sampleRate': 0,
  'points': <Map<String, Object?>>[
    for (final int offsetMs in <int>[0, 500, 1000, 1500, 2000])
      <String, Object?>{'offsetMs': offsetMs, 'rms': 0.5},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('clip 相对裁剪按 startMs 加回原段偏移，进度只交付首个非空块', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      return _waveformResponse();
    });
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
    ).load(_plan(clips), onProgress: progress.add);

    expect(
      points.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[10000, 10500, 11000, 20000, 20500, 21000],
      reason: '原生 offset 是文件内偏移，块内片段必须先减 startMs 再映射回会话毫秒',
    );
    expect(progress.length, 1, reason: '渐进结果只交付一次，避免累积重复排序');
    expect(
      progress.single.map((AmplitudePoint point) => point.capturedEndMs).toList(),
      <int>[10000, 10500, 11000],
    );
  });

  test('取消后不再解码后续块', () async {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final List<String> decodedPaths = <String>[];
    messenger.setMockMethodCallHandler(_channel, (MethodCall call) async {
      decodedPaths.add((call.arguments as Map<Object?, Object?>)['path']! as String);
      return _waveformResponse();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    const List<PlaybackClip> clips = <PlaybackClip>[
      PlaybackClip(
        chunkId: 'c1',
        path: '/audio/c1.m4a',
        startMs: 0,
        endMs: 1000,
        sessionStartMs: 0,
        sessionEndMs: 1000,
      ),
      PlaybackClip(
        chunkId: 'c2',
        path: '/audio/c2.m4a',
        startMs: 0,
        endMs: 1000,
        sessionStartMs: 1000,
        sessionEndMs: 2000,
      ),
      PlaybackClip(
        chunkId: 'c3',
        path: '/audio/c3.m4a',
        startMs: 0,
        endMs: 1000,
        sessionStartMs: 2000,
        sessionEndMs: 3000,
      ),
    ];
    final List<AmplitudePoint> points = await NativePlaybackWaveformSource(
      channel: _channel,
    ).load(_plan(clips), shouldCancel: () => decodedPaths.isNotEmpty);

    expect(points, isEmpty);
    expect(decodedPaths, <String>['/audio/c1.m4a'], reason: '退出后不得启动后续块解码');
  });
}
