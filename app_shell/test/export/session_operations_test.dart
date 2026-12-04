import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:echofold_app/data/echo_database.dart';
import 'package:echofold_app/data/transcript_store.dart';
import 'package:echofold_app/diagnostics/platform_invoker.dart';
import 'package:echofold_app/export/export_destination.dart';
import 'package:echofold_app/export/session_operations.dart';
import 'package:echofold_app/native/asr_event.dart';
import 'package:echofold_app/playback/playback_driver.dart';
import 'package:echofold_app/playback/playback_planner.dart';
import 'package:echofold_app/playback/session_playback_service.dart';
import 'package:echofold_app/playback/recording_catalog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Call {
  _Call(this.method, this.arguments);

  final String method;
  final Map<String, Object?>? arguments;
}

final class _FakeInvoker implements PlatformInvoker {
  final List<_Call> calls = <_Call>[];
  final Map<String, Future<Object?> Function()> handlers =
      <String, Future<Object?> Function()>{};

  @override
  Future<Object?> invoke(String method, [Map<String, Object?>? arguments]) {
    calls.add(_Call(method, arguments));
    final Future<Object?> Function()? handler = handlers[method];
    if (handler == null) {
      return Future<Object?>.error(MissingPluginException('未实现：$method'));
    }
    return handler();
  }

  List<_Call> callsTo(String method) =>
      calls.where((_Call call) => call.method == method).toList(growable: false);
}

final class _FakeSaver implements ExportDestinationSaver {
  Uri? nextDestination = Uri.parse('content://echofold/saved');
  String? lastFileName;
  String? lastMimeType;
  Uint8List? lastBytes;
  String? lastAudioSourcePath;
  int audioCalls = 0;
  Exception? nextError;

  @override
  Future<Uri?> saveBytes({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
  }) async {
    lastFileName = fileName;
    lastMimeType = mimeType;
    lastBytes = bytes;
    final Exception? error = nextError;
    if (error != null) throw error;
    return nextDestination;
  }

  @override
  Future<Uri?> saveAudioFile({
    required String fileName,
    required String sourcePath,
    required String mimeType,
  }) async {
    audioCalls += 1;
    lastFileName = fileName;
    lastMimeType = mimeType;
    lastAudioSourcePath = sourcePath;
    final Exception? error = nextError;
    if (error != null) throw error;
    return nextDestination;
  }
}

final class _FakeDriver implements PlaybackDriver {
  final List<PlaybackPlan> plans = <PlaybackPlan>[];
  bool disposed = false;

  @override
  Future<void> play(PlaybackPlan plan) async => plans.add(plan);

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  late EchoDatabase database;
  late TranscriptStore store;
  late _FakeInvoker invoker;
  late _FakeSaver saver;
  late _FakeDriver driver;
  late Directory tempDir;
  late SessionOperations operations;

  setUp(() async {
    database = EchoDatabase.inMemory();
    store = TranscriptStore(database);
    invoker = _FakeInvoker();
    saver = _FakeSaver();
    driver = _FakeDriver();
    tempDir = await Directory.systemTemp.createTemp('echofold-export-test');
    operations = SessionOperations(
      database: database,
      invoker: invoker,
      playback: driver,
      saver: saver,
      tempDirectory: () async => tempDir,
      nowUtc: () => DateTime.fromMillisecondsSinceEpoch(1762800000000, isUtc: true),
      newExportId: () => '123e4567-e89b-42d3-a456-426614174000',
    );
    invoker.handlers['recording.snapshot'] =
        () async => <String, Object?>{'sessionId': null, 'status': 'IDLE'};
  });

  tearDown(() async {
    await database.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  AsrFinal finalEvent({
    String sessionId = 's1',
    int seq = 1,
    String finalId = 'f1',
    String text = '第一段。',
    int start = 0,
    int end = 120000,
    List<String> chunkIds = const <String>['c0', 'c1'],
  }) =>
      AsrFinal(
        sessionId: sessionId,
        generation: 0,
        seq: seq,
        finalId: finalId,
        text: text,
        finalizedAtUtcMs: 5000,
        captureStartedMonoNs: start * 1000000,
        captureEndedMonoNs: end * 1000000,
        capturedStartMs: start,
        capturedEndMs: end,
        chunkIds: chunkIds,
        modelId: 'm',
        modelVersion: '1',
      );

  Map<Object?, Object?> catalog({
    List<String> deleted = const <String>[],
    String status = 'IDLE',
    List<Map<String, Object?>> chunks = const <Map<String, Object?>>[],
  }) =>
      <Object?, Object?>{
        'sessions': <Object?>[
          <Object?, Object?>{
            'sessionId': 's1',
            'status': status,
            'createdAtUtcMs': 1762800000000,
            'capturedMs': 120000,
            'chunks': chunks,
          },
        ],
        'deletedSessionIds': deleted,
      };

  Map<String, Object?> sealedChunk(
    String chunkId, {
    int start = 0,
    int end = 60000,
    String path = '/data/chunk.m4a',
    String state = 'SEALED',
  }) =>
      <String, Object?>{
        'chunkId': chunkId,
        'path': state == 'SEALED' ? path : null,
        'state': state,
        'capturedStartMs': start,
        'capturedEndMs': end,
        'bytes': 1024,
        'checksum': 'sum',
      };

  group('loadSessions', () {
    test('原生目录读取后按墓碑清 Drift 再 ack，且保留其他会话', () async {
      await database.into(database.sessions).insert(
            SessionsCompanion.insert(
              id: 'gone',
              placeholderTitle: '旧会话',
              createdAtUtc: 1,
              state: 'IDLE',
            ),
          );
      await database.into(database.sessions).insert(
            SessionsCompanion.insert(
              id: 'keep',
              placeholderTitle: '保留',
              createdAtUtc: 2,
              state: 'IDLE',
            ),
          );
      invoker.handlers['recordings.list'] =
          () async => catalog(deleted: <String>['gone']);
      int? rowsSeenAtAck;
      invoker.handlers['recordings.ackDeletion'] = () async {
        rowsSeenAtAck = await database
            .customSelect(
              'SELECT COUNT(*) AS n FROM sessions WHERE id = ?',
              variables: <Variable<Object>>[const Variable<String>('gone')],
            )
            .getSingle()
            .then((row) => row.read<int>('n'));
        return <String, Object?>{'sessionId': 'gone', 'cleared': true};
      };

      final List<RecordingCatalogEntry> entries = await operations.loadSessions();

      expect(entries.single.sessionId, 's1');
      expect(rowsSeenAtAck, 0, reason: 'ack 必须发生在 Drift 事务提交之后');
      expect(await database.customSelect('SELECT COUNT(*) AS n FROM sessions WHERE id = ?',
              variables: <Variable<Object>>[const Variable<String>('gone')]).getSingle().then(
              (row) => row.read<int>('n')), 0);
      expect(await database.customSelect('SELECT COUNT(*) AS n FROM sessions WHERE id = ?',
              variables: <Variable<Object>>[const Variable<String>('keep')]).getSingle().then(
              (row) => row.read<int>('n')), 1);
      final List<_Call> ackCalls = invoker.callsTo('recordings.ackDeletion');
      expect(ackCalls.single.arguments!['sessionId'], 'gone');
      expect(
        invoker.calls.map((_Call call) => call.method).toList(),
        <String>['recordings.list', 'recordings.ackDeletion'],
      );
    });

    test('原生读取失败不触发任何删除', () async {
      await database.into(database.sessions).insert(
            SessionsCompanion.insert(
              id: 'gone',
              placeholderTitle: '旧会话',
              createdAtUtc: 1,
              state: 'IDLE',
            ),
          );
      invoker.handlers['recordings.list'] = () async =>
          throw PlatformException(code: 'RECORDINGS_UNAVAILABLE', message: '索引损坏');

      await expectLater(
        operations.loadSessions(),
        throwsA(isA<SessionOperationsException>().having(
          (SessionOperationsException error) => error.code,
          'code',
          'RECORDINGS_UNAVAILABLE',
        )),
      );
      final int remaining = await database.customSelect('SELECT COUNT(*) AS n FROM sessions')
          .getSingle()
          .then((row) => row.read<int>('n'));
      expect(remaining, 1);
      expect(invoker.callsTo('recordings.ackDeletion'), isEmpty);
    });

    test('墓碑 ack 失败不阻塞列表，墓碑留给下次重试', () async {
      invoker.handlers['recordings.list'] =
          () async => catalog(deleted: <String>['gone']);
      invoker.handlers['recordings.ackDeletion'] = () async =>
          throw PlatformException(code: 'RECORDINGS_UNAVAILABLE', message: '忙碌');

      final List<RecordingCatalogEntry> entries = await operations.loadSessions();
      expect(entries.single.sessionId, 's1');
      expect(invoker.callsTo('recordings.ackDeletion'), hasLength(1));
    });
  });

  group('deleteSession', () {
    test('原生意图成功后级联清 Drift，最后 ack', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.delete'] =
          () async => <String, Object?>{'sessionId': 's1'};
      invoker.handlers['recordings.ackDeletion'] =
          () async => <String, Object?>{'sessionId': 's1'};

      await operations.deleteSession('s1');

      for (final String table in <String>['sessions', 'segments', 'versions', 'final_sources']) {
        final int count = await database.customSelect('SELECT COUNT(*) AS n FROM $table')
            .getSingle()
            .then((row) => row.read<int>('n'));
        expect(count, 0, reason: table);
      }
      expect(invoker.callsTo('recordings.delete').single.arguments!['sessionId'], 's1');
      expect(invoker.callsTo('recordings.ackDeletion'), hasLength(1));
      expect(
        invoker.calls.map((_Call call) => call.method).toList(),
        <String>['recordings.delete', 'recordings.ackDeletion'],
      );
    });

    test('活动会话被原生拒绝时保留数据库，且不 ack', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.delete'] = () async =>
          throw PlatformException(code: 'SESSION_ACTIVE', message: '会话正在使用');

      await expectLater(
        operations.deleteSession('s1'),
        throwsA(isA<SessionOperationsException>().having(
          (SessionOperationsException error) => error.code,
          'code',
          'SESSION_ACTIVE',
        )),
      );
      final int segments = await database.customSelect('SELECT COUNT(*) AS n FROM segments')
          .getSingle()
          .then((row) => row.read<int>('n'));
      expect(segments, 1);
      expect(invoker.callsTo('recordings.ackDeletion'), isEmpty);
    });

    test('ack 失败保留墓碑但不回滚已完成的删除', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.delete'] =
          () async => <String, Object?>{'sessionId': 's1'};
      invoker.handlers['recordings.ackDeletion'] = () async =>
          throw PlatformException(code: 'RECORDINGS_UNAVAILABLE', message: '忙碌');

      await operations.deleteSession('s1');
      final int sessions = await database.customSelect('SELECT COUNT(*) AS n FROM sessions')
          .getSingle()
          .then((row) => row.read<int>('n'));
      expect(sessions, 0);
    });
  });

  group('dispose', () {
    test('释放注入的播放驱动', () async {
      await operations.dispose();
      expect(driver.disposed, isTrue);
    });

    test('dispose 后迟到的回听请求以 PLAYBACK_FAILED 失败且不复活播放器', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.list'] = () async => catalog(
            chunks: <Map<String, Object?>>[
              sealedChunk('c0', start: 0, end: 60000, path: '/data/c0.m4a'),
              sealedChunk('c1', start: 60000, end: 120000, path: '/data/c1.m4a'),
            ],
          );
      final SessionOperations lazy = SessionOperations(
        database: database,
        invoker: invoker,
        saver: saver,
        tempDirectory: () async => tempDir,
      );
      await lazy.dispose();

      await expectLater(
        lazy.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>()
            .having((PlaybackException error) => error.code, 'code', 'PLAYBACK_FAILED')
            .having(
              (PlaybackException error) => error.message,
              'message',
              contains('播放器已释放'),
            )),
      );
    });
  });

  group('playSegment', () {
    test('跨暂停的两个密封块只含实际音频片段，不含暂停静音', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.list'] = () async => catalog(
            chunks: <Map<String, Object?>>[
              sealedChunk('c0', start: 0, end: 60000, path: '/data/c0.m4a'),
              sealedChunk('c1', start: 60000, end: 120000, path: '/data/c1.m4a'),
            ],
          );

      final PlaybackRun run = await operations.playSegment('s1', 'f1');

      expect(run.complete, isTrue);
      expect(run.unavailable, isEmpty);
      final PlaybackPlan plan = driver.plans.single;
      expect(plan.clips, hasLength(2));
      expect(plan.clips[0].path, '/data/c0.m4a');
      expect(plan.clips[0].startMs, 0);
      expect(plan.clips[0].endMs, 60000);
      expect(plan.clips[1].path, '/data/c1.m4a');
      expect(plan.clips[1].startMs, 0);
      expect(plan.clips[1].endMs, 60000);
      expect(plan.totalDurationMs, 120000);
    });

    test('录音进行中拒绝回听且不启动播放', () async {
      await store.append(finalEvent());
      invoker.handlers['recording.snapshot'] = () async => <String, Object?>{
            'sessionId': 's1',
            'status': 'RECORDING',
          };

      await expectLater(
        operations.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'SESSION_ACTIVE',
        )),
      );
      expect(driver.plans, isEmpty);
    });

    test('段不存在时不访问原生目录', () async {
      await expectLater(
        operations.playSegment('s1', 'missing'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'SEGMENT_NOT_FOUND',
        )),
      );
      expect(invoker.calls, isEmpty);
    });

    test('无密封块或缺路径时报明确错误', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.list'] = () async => catalog(
            chunks: <Map<String, Object?>>[sealedChunk('c0', state: 'OPEN')],
          );
      await expectLater(
        operations.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'NO_AUDIO',
        )),
      );

      invoker.handlers['recordings.list'] = () async => catalog(
            chunks: <Map<String, Object?>>[
              <String, Object?>{
                'chunkId': 'c0',
                'path': null,
                'state': 'SEALED',
                'capturedStartMs': 0,
                'capturedEndMs': 60000,
                'bytes': 1024,
                'checksum': 'sum',
              },
            ],
          );
      await expectLater(
        operations.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'NO_AUDIO',
        )),
      );
      expect(driver.plans, isEmpty);
    });

    test('部分块损坏时仍播放可验证片段并报告缺口', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.list'] = () async => catalog(
            chunks: <Map<String, Object?>>[
              sealedChunk('c0', start: 0, end: 60000, path: '/data/c0.m4a'),
              sealedChunk('c1', start: 60000, end: 120000, state: 'CORRUPT'),
            ],
          );

      final PlaybackRun run = await operations.playSegment('s1', 'f1');
      expect(run.complete, isFalse);
      expect(run.unavailable, hasLength(1));
      expect(run.unavailable.single.startMs, 60000);
      expect(run.unavailable.single.endMs, 120000);
      expect(driver.plans.single.clips, hasLength(1));
    });

    test('目录缺少会话时报会话不存在', () async {
      await store.append(finalEvent());
      invoker.handlers['recordings.list'] =
          () async => <Object?, Object?>{'sessions': <Object?>[], 'deletedSessionIds': <Object?>[]};
      await expectLater(
        operations.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'SESSION_NOT_FOUND',
        )),
      );
    });

    test('快照通道不可用时目录内的暂停会话仍拒绝回听', () async {
      await store.append(finalEvent());
      // 移除快照处理器：fake invoker 抛 MissingPluginException，走目录兜底。
      invoker.handlers.remove('recording.snapshot');
      invoker.handlers['recordings.list'] =
          () async => catalog(status: 'PAUSED');

      await expectLater(
        operations.playSegment('s1', 'f1'),
        throwsA(isA<PlaybackException>().having(
          (PlaybackException error) => error.code,
          'code',
          'SESSION_ACTIVE',
        )),
      );
      expect(driver.plans, isEmpty);
    });
  });

  group('exportSession', () {
    test('用户在选择器取消文本导出时不产生成功目的地且清理临时产物', () async {
      await store.append(finalEvent());
      saver.nextDestination = null;

      final ExportResult result = await operations.exportSession(
        sessionId: 's1',
        format: ExportFormat.markdown,
      );

      expect(result.cancelled, isTrue);
      expect(result.destination, isNull);
      expect(result.format, ExportFormat.markdown);
      expect(saver.lastFileName, endsWith('.md'));
      expect(saver.lastMimeType, 'text/markdown');
      expect(saver.lastBytes, isNotEmpty);
      expect(await tempDir.list().toList(), isEmpty);
    });

    test('文本保存空间不足抛 EXPORT_NO_SPACE 且清理临时产物', () async {
      await store.append(finalEvent());
      saver.nextError = PlatformException(code: 'EXPORT_NO_SPACE', message: '存储空间不足');

      await expectLater(
        operations.exportSession(sessionId: 's1', format: ExportFormat.json),
        throwsA(isA<ExportException>().having(
          (ExportException error) => error.code,
          'code',
          'EXPORT_NO_SPACE',
        )),
      );
      expect(await tempDir.list().toList(), isEmpty);
    });

    test('音频导出取消时删除原生临时产物且不返回成功目的地', () async {
      final File product = File('${tempDir.path}${Platform.pathSeparator}export.m4a')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);
      invoker.handlers['recordings.exportAudio'] = () async => <String, Object?>{
            'path': product.path,
            'durationMs': 120000,
            'codec': 'audio/mp4a-latm',
            'bitRate': 96000,
            'sampleRate': 48000,
          };
      saver.nextDestination = null;

      final ExportResult result = await operations.exportSession(
        sessionId: 's1',
        format: ExportFormat.audio,
      );

      expect(result.cancelled, isTrue);
      expect(result.destination, isNull);
      expect(result.bytes, 4);
      expect(result.durationMs, 120000);
      expect(saver.audioCalls, 1);
      expect(saver.lastAudioSourcePath, product.path);
      expect(await product.exists(), isFalse);
    });

    test('音频保存空间不足抛错并删除原生临时产物', () async {
      final File product = File('${tempDir.path}${Platform.pathSeparator}export.m4a')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);
      invoker.handlers['recordings.exportAudio'] = () async => <String, Object?>{
            'path': product.path,
            'durationMs': 120000,
            'codec': 'audio/mp4a-latm',
            'bitRate': 96000,
            'sampleRate': 48000,
          };
      saver.nextError = PlatformException(code: 'EXPORT_NO_SPACE', message: '存储空间不足');

      await expectLater(
        operations.exportSession(sessionId: 's1', format: ExportFormat.audio),
        throwsA(isA<ExportException>().having(
          (ExportException error) => error.code,
          'code',
          'EXPORT_NO_SPACE',
        )),
      );
      expect(await product.exists(), isFalse);
    });

    test('取消在途音频导出透传 exportId 且不产生成功文件', () async {
      final Completer<Object?> pendingExport = Completer<Object?>();
      invoker.handlers['recordings.exportAudio'] = () => pendingExport.future;
      invoker.handlers['recordings.cancelExport'] =
          () async => <String, Object?>{'exportId': '123e4567-e89b-42d3-a456-426614174000'};

      final Future<ExportResult> pending = operations.exportSession(
        sessionId: 's1',
        format: ExportFormat.audio,
      );
      await operations.cancelExport();

      expect(
        invoker.callsTo('recordings.cancelExport').single.arguments!['exportId'],
        '123e4567-e89b-42d3-a456-426614174000',
      );
      pendingExport.completeError(
        PlatformException(code: 'EXPORT_CANCELLED', message: '已取消'),
      );
      await expectLater(
        pending,
        throwsA(isA<ExportException>().having(
          (ExportException error) => error.code,
          'code',
          'EXPORT_CANCELLED',
        )),
      );
      expect(saver.audioCalls, 0);
    });
  });
}