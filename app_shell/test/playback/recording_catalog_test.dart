import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

/// 原生录音目录 DTO：字段严格解析，坏数据不得当成可播放目录。
void main() {
  Map<Object?, Object?> session({
    String sessionId = 's1',
    String status = 'IDLE',
    Object? chunks,
  }) =>
      <Object?, Object?>{
        'sessionId': sessionId,
        'status': status,
        'createdAtUtcMs': 1762800000000,
        'capturedMs': 60000,
        'chunks': chunks ??
            <Object?>[
              <Object?, Object?>{
                'chunkId': 'c0',
                'path': '/data/c0.m4a',
                'state': 'SEALED',
                'capturedStartMs': 0,
                'capturedEndMs': 60000,
                'bytes': 1024,
                'checksum': 'abc',
              },
            ],
      };

  test('解析会话、块与删除墓碑', () {
    final RecordingCatalog catalog = RecordingCatalog.parse(<Object?, Object?>{
      'sessions': <Object?>[session()],
      'deletedSessionIds': <Object?>['gone'],
    });

    expect(catalog.sessions, hasLength(1));
    final RecordingCatalogEntry entry = catalog.sessions.single;
    expect(entry.sessionId, 's1');
    expect(entry.state, SessionState.idle);
    expect(entry.capturedMs, 60000);
    expect(entry.chunks.single.chunkId, 'c0');
    expect(entry.chunks.single.state, ChunkState.sealed);
    expect(entry.chunks.single.path, '/data/c0.m4a');
    expect(entry.chunks.single.bytes, 1024);
    expect(entry.audioBytes, 1024);
    expect(entry.chunkById('c0')!.playable, isTrue);
    expect(catalog.deletedSessionIds, <String>['gone']);
  });

  test('活动会话按原生状态识别', () {
    final RecordingCatalog catalog = RecordingCatalog.parse(<Object?, Object?>{
      'sessions': <Object?>[
        session(sessionId: 'a', status: 'RECORDING'),
        session(sessionId: 'b', status: 'PAUSED'),
        session(sessionId: 'c', status: 'IDLE'),
      ],
      'deletedSessionIds': <Object?>[],
    });
    expect(catalog.byId('a')!.isActive, isTrue);
    expect(catalog.byId('b')!.isActive, isTrue);
    expect(catalog.byId('c')!.isActive, isFalse);
    expect(catalog.byId('missing'), isNull);
  });

  test('未密封块必须没有路径也不可播放', () {
    final RecordingCatalog catalog = RecordingCatalog.parse(<Object?, Object?>{
      'sessions': <Object?>[
        session(
          chunks: <Object?>[
            <Object?, Object?>{
              'chunkId': 'c0',
              'path': null,
              'state': 'OPEN',
              'capturedStartMs': null,
              'capturedEndMs': null,
              'bytes': null,
              'checksum': null,
            },
          ],
        ),
      ],
      'deletedSessionIds': <Object?>[],
    });
    final RecordingChunk chunk = catalog.sessions.single.chunks.single;
    expect(chunk.state, ChunkState.open);
    expect(chunk.playable, isFalse);
    expect(chunk.capturedStartMs, isNull);
    expect(chunk.bytes, isNull);
  });

  test('字段缺失、类型不符或未知状态一律抛 FormatException', () {
    expect(
      () => RecordingCatalog.parse(<Object?, Object?>{'sessions': 'x', 'deletedSessionIds': <Object?>[]}),
      throwsFormatException,
    );
    expect(
      () => RecordingCatalog.parse(<Object?, Object?>{'sessions': <Object?>[], 'deletedSessionIds': null}),
      throwsFormatException,
    );
    expect(
      () => RecordingCatalog.parse(<Object?, Object?>{
        'sessions': <Object?>[session(chunks: 'x')],
        'deletedSessionIds': <Object?>[],
      }),
      throwsFormatException,
    );
    expect(
      () => RecordingCatalog.parse(<Object?, Object?>{
        'sessions': <Object?>[
          <Object?, Object?>{
            'sessionId': '',
            'status': 'IDLE',
            'createdAtUtcMs': 1,
            'capturedMs': 0,
            'chunks': <Object?>[],
          },
        ],
        'deletedSessionIds': <Object?>[],
      }),
      throwsFormatException,
    );
  });

  test('未知块状态与会话状态不静默降级', () {
    expect(
      () => RecordingChunk.parse(<Object?, Object?>{
        'chunkId': 'c0',
        'state': 'BROKEN',
      }),
      throwsFormatException,
    );
    final RecordingCatalog catalog = RecordingCatalog.parse(<Object?, Object?>{
      'sessions': <Object?>[session(status: 'UNKNOWN')],
      'deletedSessionIds': <Object?>[],
    });
    expect(() => catalog.sessions.single.state, throwsFormatException);
  });
}