import 'package:echofold_app/diagnostics/platform_invoker.dart';
import 'package:echofold_app/playback/playback_media_source.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeInvoker implements PlatformInvoker {
  _FakeInvoker(this._onInvoke);

  final Future<Object?> Function() _onInvoke;

  @override
  Future<Object?> invoke(String method, [Map<String, Object?>? arguments]) =>
      _onInvoke();
}

Map<Object?, Object?> _catalog({
  String status = 'IDLE',
  int capturedMs = 120000,
  List<Map<String, Object?>> chunks = const <Map<String, Object?>>[],
}) =>
    <Object?, Object?>{
      'sessions': <Object?>[
        <Object?, Object?>{
          'sessionId': 's1',
          'status': status,
          'createdAtUtcMs': 1762800000000,
          'capturedMs': capturedMs,
          'chunks': chunks,
        },
      ],
      'deletedSessionIds': <Object?>[],
    };

Map<String, Object?> _chunk(
  String chunkId, {
  int start = 0,
  int end = 60000,
  String state = 'SEALED',
  String? path = '/data/chunk.m4a',
}) =>
    <String, Object?>{
      'chunkId': chunkId,
      'path': path,
      'state': state,
      'capturedStartMs': start,
      'capturedEndMs': end,
      'bytes': 1024,
      'checksum': 'sum',
    };

NativePlaybackMediaSource _source(Object? catalog) =>
    NativePlaybackMediaSource(invoker: _FakeInvoker(() async => catalog));

void main() {
  test('按请求区间裁剪并跨块拼接真实 offset', () async {
    final NativePlaybackMediaSource source = _source(
      _catalog(
        chunks: <Map<String, Object?>>[
          _chunk('c0', start: 0, end: 60000, path: '/data/c0.m4a'),
          _chunk('c1', start: 60000, end: 120000, path: '/data/c1.m4a'),
        ],
      ),
    );

    final PlaybackPlan plan = await source.loadPlan('s1', startMs: 30000, endMs: 90000);

    expect(plan.complete, isTrue);
    expect(plan.unavailable, isEmpty);
    expect(plan.startMs, 30000);
    expect(plan.endMs, 90000);
    expect(plan.clips, hasLength(2));
    expect(plan.clips[0].chunkId, 'c0');
    expect(plan.clips[0].startMs, 30000);
    expect(plan.clips[0].endMs, 60000);
    expect(plan.clips[0].sessionStartMs, 30000);
    expect(plan.clips[1].chunkId, 'c1');
    expect(plan.clips[1].startMs, 0);
    expect(plan.clips[1].endMs, 30000);
    expect(plan.totalDurationMs, 60000);
  });

  test('chunkIds 只保留指定块，其余区间标记缺口', () async {
    final NativePlaybackMediaSource source = _source(
      _catalog(
        chunks: <Map<String, Object?>>[
          _chunk('c0', start: 0, end: 60000, path: '/data/c0.m4a'),
          _chunk('c1', start: 60000, end: 120000, path: '/data/c1.m4a'),
        ],
      ),
    );

    final PlaybackPlan plan = await source.loadPlan('s1', chunkIds: <String>['c1']);

    expect(plan.complete, isFalse);
    expect(plan.clips, hasLength(1));
    expect(plan.clips.single.chunkId, 'c1');
    expect(plan.clips.single.sessionStartMs, 60000);
    expect(plan.unavailable.single.startMs, 0);
    expect(plan.unavailable.single.endMs, 60000);
  });

  test('密封但缺路径的块按损坏报告缺口并保留可播块', () async {
    final NativePlaybackMediaSource source = _source(
      _catalog(
        chunks: <Map<String, Object?>>[
          _chunk('c0', start: 0, end: 60000, path: null),
          _chunk('c1', start: 60000, end: 120000, path: '/data/c1.m4a'),
        ],
      ),
    );

    final PlaybackPlan plan = await source.loadPlan('s1');

    expect(plan.complete, isFalse);
    expect(plan.clips.single.chunkId, 'c1');
    expect(plan.unavailable.single.startMs, 0);
    expect(plan.unavailable.single.endMs, 60000);
  });

  test('录音中的会话拒绝回听且保留 SESSION_ACTIVE 语义', () async {
    final NativePlaybackMediaSource source = _source(
      _catalog(
        status: 'RECORDING',
        chunks: <Map<String, Object?>>[_chunk('c0')],
      ),
    );

    await expectLater(
      source.loadPlan('s1'),
      throwsA(
        isA<PlaybackSourceException>().having(
          (PlaybackSourceException error) => error.code,
          'code',
          'SESSION_ACTIVE',
        ),
      ),
    );
  });

  test('原生目录错误码原样透传', () async {
    final NativePlaybackMediaSource source = NativePlaybackMediaSource(
      invoker: _FakeInvoker(
        () async => throw PlatformException(
          code: 'RECORDINGS_BUSY',
          message: '索引忙',
        ),
      ),
    );

    await expectLater(
      source.loadPlan('s1'),
      throwsA(
        isA<PlaybackSourceException>()
            .having((PlaybackSourceException error) => error.code, 'code', 'RECORDINGS_BUSY')
            .having((PlaybackSourceException error) => error.message, 'message', '索引忙'),
      ),
    );
  });

  test('未知会话与无块分别报稳定错误码', () async {
    final NativePlaybackMediaSource missing = _source(
      <Object?, Object?>{'sessions': <Object?>[], 'deletedSessionIds': <Object?>[]},
    );
    await expectLater(
      missing.loadPlan('s1'),
      throwsA(
        isA<PlaybackSourceException>().having(
          (PlaybackSourceException error) => error.code,
          'code',
          'SESSION_NOT_FOUND',
        ),
      ),
    );

    final NativePlaybackMediaSource empty = _source(
      _catalog(chunks: <Map<String, Object?>>[_chunk('c0', state: 'OPEN', path: null)]),
    );
    await expectLater(
      empty.loadPlan('s1'),
      throwsA(
        isA<PlaybackSourceException>()
            .having((PlaybackSourceException error) => error.code, 'code', 'NO_AUDIO'),
      ),
    );
  });

  test('反向区间报 INVALID_RANGE，不进入计划器', () async {
    final NativePlaybackMediaSource source = _source(
      _catalog(chunks: <Map<String, Object?>>[_chunk('c0')]),
    );

    await expectLater(
      source.loadPlan('s1', startMs: 60000, endMs: 30000),
      throwsA(
        isA<PlaybackSourceException>().having(
          (PlaybackSourceException error) => error.code,
          'code',
          'INVALID_RANGE',
        ),
      ),
    );
  });
}
