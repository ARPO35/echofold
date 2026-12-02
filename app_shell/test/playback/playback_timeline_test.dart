import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/playback_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

AudioChunkRecord _chunk(int seq, int start, int end) => AudioChunkRecord(
  id: 'c$seq',
  sessionId: 's1',
  chunkSeq: seq,
  state: ChunkState.sealed,
  createdAtUtcMs: 0,
  tempPath: '',
  finalPath: '/data/c$seq.m4a',
  capturedStartMs: start,
  capturedEndMs: end,
);

PlaybackPlan _plan() => PlaybackPlanner.plan(
  chunks: <AudioChunkRecord>[_chunk(0, 0, 1000), _chunk(1, 2000, 3000)],
  startMs: 0,
  endMs: 3000,
);

void main() {
  group('PlaybackTimeline', () {
    test('片段内绝对毫秒映射到块内偏移', () {
      final PlaybackTimeline timeline = PlaybackTimeline(_plan());
      final PlaybackLocation location = timeline.locate(2300);
      expect(location.clipIndex, 1);
      expect(location.clipMs, 300);
      expect(location.inGap, isFalse);
    });

    test('缺口向前吸附到下一片段起点', () {
      final PlaybackTimeline timeline = PlaybackTimeline(_plan());
      final PlaybackLocation location = timeline.locate(1500);
      expect(location.inGap, isTrue);
      expect(location.sessionMs, 2000);
      expect(location.clipMs, 0);
      expect(timeline.clampSeekMs(1500), 2000);
    });

    test('播放器连续毫秒映射回绝对毫秒', () {
      final PlaybackTimeline timeline = PlaybackTimeline(_plan());
      expect(timeline.sessionMsForPlayerMs(0), 0);
      expect(timeline.sessionMsForPlayerMs(500), 500);
      expect(timeline.sessionMsForPlayerMs(1000), 1000);
      // 第二个片段的 200ms 落在连续播放器的 1200ms。
      expect(timeline.sessionMsForPlayerMs(1200), 2200);
      expect(timeline.sessionMsForPlayerMs(99999), 3000);
    });

    test('首尾越界钳制到可播放边界', () {
      final PlaybackTimeline timeline = PlaybackTimeline(_plan());
      expect(timeline.clampSeekMs(-100), 0);
      expect(timeline.clampSeekMs(99999), 3000);
      final PlaybackLocation before = timeline.locate(-50);
      expect(before.sessionMs, 0);
      expect(before.inGap, isTrue);
    });
  });
}
