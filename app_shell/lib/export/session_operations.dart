/// 回听、导出与删除的会话操作服务。
///
/// 原生录音目录是录音与音频的权威：本服务只通过方法通道读取/删除/导出，不传路径、不反写索引；
/// 文本与 JSON 导出在同一个 Drift 读事务内取快照，禁止携带 API Key 或正文之外的秘密。
/// 原生 invoker、播放器、文件保存器、时钟与临时目录全部可注入，测试不触碰设备。
library;

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show QueryRow, Variable;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../data/echo_database.dart';
import '../diagnostics/platform_invoker.dart';
import '../domain/models.dart';
import '../native/platform_contracts.dart';
import '../playback/playback_driver.dart';
import '../playback/playback_media_source.dart';
import '../playback/playback_planner.dart';
import '../playback/recording_catalog.dart';
import '../playback/session_playback_service.dart' show PlaybackException;
import 'export_destination.dart';
import 'session_export.dart';
import 'session_export_loader.dart';

/// 导出格式；音频走原生单工导出，文本走系统文档保存选择器。
enum ExportFormat {
  markdown('Markdown', 'text/markdown', 'md'),
  json('JSON', 'application/json', 'json'),
  audio('音频', 'audio/mp4', 'm4a');

  const ExportFormat(this.label, this.mimeType, this.extension);

  final String label;
  final String mimeType;
  final String extension;
}

/// 导出结果；`destination == null` 表示用户在选择器中取消，不视为失败。
final class ExportResult {
  const ExportResult({
    required this.format,
    required this.destination,
    required this.bytes,
    this.durationMs,
    this.codec,
    this.bitRate,
    this.sampleRate,
  });

  final ExportFormat format;
  final Uri? destination;
  final int bytes;
  final int? durationMs;
  final String? codec;
  final int? bitRate;
  final int? sampleRate;

  bool get cancelled => destination == null;
}

/// 导出失败；音频稳定错误码透传原生，`REENCODE_REQUIRED` 需用户确认后重试。
final class ExportException implements Exception {
  const ExportException(this.code, this.message);

  final String code;
  final String message;

  bool get reencodeRequired => code == PlatformErrorCodes.reencodeRequired;

  @override
  String toString() => 'ExportException($code): $message';
}

/// 目录/删除失败；原生错误码（如 `SESSION_ACTIVE`、`SESSION_NOT_FOUND`）原样保留。
final class SessionOperationsException implements Exception {
  const SessionOperationsException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'SessionOperationsException($code): $message';
}

/// 一次回听：可播放计划与不可用区间。
final class PlaybackRun {
  const PlaybackRun(this.plan);

  final PlaybackPlan plan;

  bool get complete => plan.complete;

  List<PlaybackGap> get unavailable => plan.unavailable;
}

/// 会话操作入口。
final class SessionOperations {
  SessionOperations({
    required EchoDatabase database,
    required PlatformInvoker invoker,
    PlaybackDriver? playback,
    PlaybackMediaSource? mediaSource,
    ExportDestinationSaver? saver,
    Future<Directory> Function()? tempDirectory,
    DateTime Function()? nowUtc,
    String Function()? newExportId,
  })  : // 公开命名参数不能以下划线开头，私有字段只能显式赋值。
        // ignore: prefer_initializing_formals
        _database = database,
        // ignore: prefer_initializing_formals
        _invoker = invoker,
        // 默认 just_audio 驱动延迟到首次真实回听再构造，退出页面时未播放不碰音频子系统。
        _playback = playback ?? _LazyPlaybackDriver(),
        _mediaSource = mediaSource ?? NativePlaybackMediaSource(invoker: invoker),
        _saver = saver ?? const SystemExportDestinationSaver(),
        _tempDirectory = tempDirectory ?? _defaultTempDirectory,
        _nowUtc = nowUtc ?? DateTime.now,
        _newExportId = newExportId ?? (() => const Uuid().v4());

  final EchoDatabase _database;
  final PlatformInvoker _invoker;
  final PlaybackDriver _playback;
  final PlaybackMediaSource _mediaSource;
  final ExportDestinationSaver _saver;
  final Future<Directory> Function() _tempDirectory;
  final DateTime Function() _nowUtc;
  final String Function() _newExportId;

  String? _activeExportId;

  /// 读取原生目录；先按墓碑清 Drift（事务成功后才 ack），原生读取失败不触发删除。
  Future<List<RecordingCatalogEntry>> loadSessions() async {
    final RecordingCatalog catalog = await _readCatalog();
    for (final String sessionId in catalog.deletedSessionIds) {
      try {
        await _deleteSessionRows(sessionId);
        await _invoker.invoke(
          PlatformMethods.recordingsAckDeletion,
          <String, Object?>{'sessionId': sessionId},
        );
      } catch (_) {
        // 墓碑保留：下一次列表或重启继续对账，不能把一次失败当成已清理。
      }
    }
    return List<RecordingCatalogEntry>.unmodifiable(catalog.sessions);
  }

  /// 回听一段；录音进行中拒绝并提示先手动暂停，不自动暂停采集。
  ///
  /// 目录读取、块过滤、可播块转换与计划验证统一交给 [PlaybackMediaSource]；
  /// 这里只把它的稳定错误码原样转成 [PlaybackException]，保持 UI 的冲突/缺证据提示不变。
  Future<PlaybackRun> playSegment(String sessionId, String segmentId) async {
    if (sessionId.isEmpty || segmentId.isEmpty) {
      throw ArgumentError('sessionId 与 segmentId 不能为空');
    }
    final _SegmentRange? range = await _segmentRange(sessionId, segmentId);
    if (range == null) {
      throw const PlaybackException('SEGMENT_NOT_FOUND', '找不到该转写段的音频证据');
    }
    await _ensureNotRecording(sessionId);

    final PlaybackPlan plan;
    try {
      plan = await _mediaSource.loadPlan(
        sessionId,
        startMs: range.startMs,
        endMs: range.endMs,
        chunkIds: range.chunkIds,
      );
    } on PlaybackSourceException catch (error) {
      throw PlaybackException(error.code, error.message);
    }
    try {
      await _playback.play(plan);
    } on PlaybackException {
      rethrow;
    } catch (error) {
      throw PlaybackException('PLAYBACK_FAILED', '回听启动失败：$error');
    }
    return PlaybackRun(plan);
  }

  /// 导出会话；文本/JSON 与音频都交给系统文档保存选择器。
  Future<ExportResult> exportSession({
    required String sessionId,
    required ExportFormat format,
    bool allowReencode = false,
  }) async {
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', '不能为空');
    }
    if (format == ExportFormat.audio) {
      return _exportAudio(sessionId, allowReencode);
    }
    return _exportText(sessionId, format);
  }

  /// 取消在途音频导出；无在途导出时为空操作。
  Future<void> cancelExport() async {
    final String? exportId = _activeExportId;
    if (exportId == null) {
      return;
    }
    try {
      await _invoker.invoke(
        PlatformMethods.recordingsCancelExport,
        <String, Object?>{'exportId': exportId},
      );
    } on PlatformException catch (error) {
      throw ExportException(error.code, error.message ?? '取消音频导出失败');
    } on MissingPluginException {
      throw const ExportException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录通道不可用，无法取消导出',
      );
    }
  }

  /// 删除会话：原生意图成功 → Drift 级联事务 → ack（失败保留墓碑供重启重试）。
  Future<void> deleteSession(String sessionId) async {
    if (sessionId.isEmpty) {
      throw ArgumentError.value(sessionId, 'sessionId', '不能为空');
    }
    try {
      await _invoker.invoke(
        PlatformMethods.recordingsDelete,
        <String, Object?>{'sessionId': sessionId},
      );
    } on PlatformException catch (error) {
      throw SessionOperationsException(error.code, error.message ?? '删除录音失败');
    } on MissingPluginException {
      throw const SessionOperationsException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录通道不可用，无法删除录音',
      );
    }
    await _deleteSessionRows(sessionId);
    try {
      await _invoker.invoke(
        PlatformMethods.recordingsAckDeletion,
        <String, Object?>{'sessionId': sessionId},
      );
    } catch (_) {
      // 音频与数据库已删除；墓碑仍在，下一次 loadSessions 会补 ack。
    }
  }

  /// 应用退出/页面销毁时释放播放器并清掉本服务创建的工具临时产物。
  Future<void> dispose() => _playback.dispose();

  Future<RecordingCatalog> _readCatalog() async {
    final Object? raw;
    try {
      raw = await _invoker.invoke(PlatformMethods.recordingsList);
    } on PlatformException catch (error) {
      throw SessionOperationsException(error.code, error.message ?? '读取录音目录失败');
    } on MissingPluginException {
      throw const SessionOperationsException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录通道不可用',
      );
    }
    try {
      return RecordingCatalog.parse(raw);
    } on FormatException catch (error) {
      throw SessionOperationsException(
        PlatformErrorCodes.recordingsUnavailable,
        '录音目录字段非法：${error.message}',
      );
    }
  }

  Future<_SegmentRange?> _segmentRange(String sessionId, String segmentId) async {
    final List<QueryRow> rows = await _database.customSelect(
      'SELECT captured_start_ms, captured_end_ms, chunk_ids FROM segments '
      'WHERE id = ? AND session_id = ?',
      variables: <Variable<Object>>[
        Variable<String>(segmentId),
        Variable<String>(sessionId),
      ],
    ).get();
    if (rows.isEmpty) return null;
    final QueryRow row = rows.single;
    final Object? decoded = jsonDecode(row.read<String>('chunk_ids'));
    if (decoded is! List) {
      throw const FormatException('段的 chunkIds 必须是数组');
    }
    return _SegmentRange(
      startMs: row.read<int>('captured_start_ms'),
      endMs: row.read<int>('captured_end_ms'),
      chunkIds: decoded.map((Object? value) {
        if (value is! String) {
          throw const FormatException('段的 chunkIds 元素必须是字符串');
        }
        return value;
      }).toList(growable: false),
    );
  }

  Future<void> _ensureNotRecording(String sessionId) async {
    try {
      final Object? snapshot = await _invoker.invoke(PlatformMethods.recordingSnapshot);
      if (snapshot is Map) {
        final Object? activeSessionId = snapshot['sessionId'];
        final Object? status = snapshot['status'];
        if (activeSessionId is String &&
            activeSessionId.isNotEmpty &&
            status is String &&
            _isRecordingStatus(status)) {
          throw const PlaybackException(
            PlatformErrorCodes.sessionActive,
            '录音进行中，请先手动暂停录音后再回听',
          );
        }
      }
      return;
    } on PlatformException {
      // 快照通道异常：退回目录状态判断，绝不在活动会话上强行播放。
    } on MissingPluginException {
      // 同上。
    }
    final RecordingCatalogEntry? entry = (await _readCatalog()).byId(sessionId);
    if (entry != null && entry.isActive) {
      throw const PlaybackException(
        PlatformErrorCodes.sessionActive,
        '该会话正在录音或暂停中，请先手动暂停后再回听',
      );
    }
  }

  bool _isRecordingStatus(String status) {
    try {
      final SessionState state = SessionState.fromWireName(status);
      return state == SessionState.recording ||
          state == SessionState.paused ||
          state == SessionState.stopping;
    } on FormatException {
      return false;
    }
  }

  Future<ExportResult> _exportText(String sessionId, ExportFormat format) async {
    final SessionExportSnapshot snapshot;
    try {
      snapshot = await SessionExportLoader(_database).load(sessionId);
    } on ExportSnapshotException catch (error) {
      throw ExportException('SESSION_NOT_FOUND', error.message);
    }
    final String text = switch (format) {
      ExportFormat.markdown => exportSessionMarkdown(snapshot),
      ExportFormat.json => exportSessionJson(snapshot),
      ExportFormat.audio => throw StateError('音频导出不走文本路径'),
    };
    final Uint8List bytes = Uint8List.fromList(utf8.encode(text));
    final String fileName = _exportFileName(format, snapshot);
    final File temp = await _writeTemp(fileName, bytes);
    try {
      final Uri? destination = await _saver.saveBytes(
        fileName: fileName,
        bytes: bytes,
        mimeType: format.mimeType,
      );
      return ExportResult(format: format, destination: destination, bytes: bytes.length);
    } on PlatformException catch (error) {
      throw ExportException(error.code, error.message ?? '保存导出文件失败');
    } on FileSystemException catch (error) {
      throw ExportException('EXPORT_FAILED', '保存导出文件失败：${error.message}');
    } finally {
      await _deleteQuietly(temp);
    }
  }

  Future<ExportResult> _exportAudio(String sessionId, bool allowReencode) async {
    if (_activeExportId != null) {
      throw const ExportException(PlatformErrorCodes.exportBusy, '已有音频导出正在进行');
    }
    final String exportId = _newExportId();
    _activeExportId = exportId;
    String? productPath;
    try {
      final Object? raw;
      try {
        raw = await _invoker.invoke(
          PlatformMethods.recordingsExportAudio,
          <String, Object?>{
            'sessionId': sessionId,
            'exportId': exportId,
            'allowReencode': allowReencode,
          },
        );
      } on PlatformException catch (error) {
        throw ExportException(error.code, error.message ?? '音频导出失败');
      } on MissingPluginException {
        throw const ExportException(
          PlatformErrorCodes.recordingsUnavailable,
          '录音目录通道不可用，无法导出音频',
        );
      }
      final _AudioProduct product = _parseProduct(raw);
      productPath = product.path;
      final File file = File(product.path);
      final int bytes = await file.length();
      final Uri? destination = await _saver.saveAudioFile(
        fileName: _audioFileName(sessionId),
        sourcePath: product.path,
        mimeType: ExportFormat.audio.mimeType,
      );
      return ExportResult(
        format: ExportFormat.audio,
        destination: destination,
        bytes: bytes,
        durationMs: product.durationMs,
        codec: product.codec,
        bitRate: product.bitRate,
        sampleRate: product.sampleRate,
      );
    } on PlatformException catch (error) {
      throw ExportException(error.code, error.message ?? '保存音频失败');
    } on FileSystemException catch (error) {
      throw ExportException('EXPORT_FAILED', '读取音频导出产物失败：${error.message}');
    } finally {
      _activeExportId = null;
      if (productPath != null) {
        await _deleteQuietly(File(productPath));
      }
    }
  }

  _AudioProduct _parseProduct(Object? raw) {
    if (raw is! Map) {
      throw const ExportException('EXPORT_FAILED', '音频导出返回了非法结果');
    }
    final Object? path = raw['path'];
    final Object? durationMs = raw['durationMs'];
    final Object? codec = raw['codec'];
    final Object? bitRate = raw['bitRate'];
    final Object? sampleRate = raw['sampleRate'];
    if (path is! String || path.isEmpty || durationMs is! int || codec is! String || codec.isEmpty ||
        bitRate is! int || sampleRate is! int) {
      throw const ExportException('EXPORT_FAILED', '音频导出结果缺少路径或真实编码参数');
    }
    return _AudioProduct(
      path: path,
      durationMs: durationMs,
      codec: codec,
      bitRate: bitRate,
      sampleRate: sampleRate,
    );
  }

  Future<File> _writeTemp(String fileName, Uint8List bytes) async {
    final Directory directory = await _tempDirectory();
    final File file = File('${directory.path}${Platform.pathSeparator}$fileName');
    try {
      await file.writeAsBytes(bytes, flush: true);
    } on FileSystemException catch (error) {
      throw ExportException('EXPORT_FAILED', '写入导出临时文件失败：${error.message}');
    }
    return file;
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 工具临时产物清理失败不影响用户文件；下次导出/退出继续尝试。
    }
  }

  Future<void> _deleteSessionRows(String sessionId) async {
    // 外键级联在同一事务清掉 final/段/版本/产物/任务/标题/块索引/事件/说话人修订。
    await _database.transaction(() async {
      await (_database.delete(_database.sessions)
            ..where((tbl) => tbl.id.equals(sessionId)))
          .go();
    });
  }

  String _exportFileName(ExportFormat format, SessionExportSnapshot snapshot) {
    final String title = _safeName(snapshot.session.displayTitle);
    final String stamp = _stamp(snapshot.session.createdAtUtcMs);
    return 'echofold-$stamp-$title.${format.extension}';
  }

  String _audioFileName(String sessionId) =>
      'echofold-${_safeName(sessionId)}-${_stamp(_nowUtc().millisecondsSinceEpoch)}.m4a';

  String _stamp(int utcMs) {
    final DateTime local =
        DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}${two(local.month)}${two(local.day)}-${two(local.hour)}${two(local.minute)}';
  }

  /// 文件名不得包含路径分隔符或控制字符；中文与空格保留。
  String _safeName(String raw) {
    final String cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), '_').trim();
    final String truncated = cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
    return truncated.isEmpty ? '会话' : truncated;
  }
}

final class _SegmentRange {
  const _SegmentRange({
    required this.startMs,
    required this.endMs,
    required this.chunkIds,
  });

  final int startMs;
  final int endMs;
  final List<String> chunkIds;
}

/// 默认播放驱动的延迟外壳。
///
/// [JustAudioPlaybackDriver] 会立刻构造 `AudioPlayer`/音频会话；用户从未回听就退出时
/// 不应占用设备音频。首次真实 [play] 才构造，[dispose] 只释放已构造的实例。
/// 一旦开始 [dispose]，同步进入终态：dispose 前发起但尚未走到播放的请求只会失败，
/// 绝不重建播放器。
final class _LazyPlaybackDriver implements PlaybackDriver {
  PlaybackDriver? _delegate;
  Future<void>? _disposing;
  bool _disposed = false;

  PlaybackDriver _instance() {
    if (_disposed) {
      throw const PlaybackException('PLAYBACK_FAILED', '播放器已释放，无法开始回听');
    }
    return _delegate ??= JustAudioPlaybackDriver();
  }

  @override
  Future<void> play(PlaybackPlan plan) async {
    await _instance().play(plan);
  }

  @override
  Future<void> stop() async {
    if (_disposed) return;
    final PlaybackDriver? delegate = _delegate;
    if (delegate != null) await delegate.stop();
  }

  @override
  Future<void> dispose() {
    final Future<void>? ongoing = _disposing;
    if (ongoing != null) return ongoing;
    // 同步先标终态，再 await 已有实例释放；迟到的 play 不可能重新构造。
    _disposed = true;
    final PlaybackDriver? delegate = _delegate;
    _delegate = null;
    final Future<void> future =
        delegate == null ? Future<void>.value() : delegate.dispose();
    _disposing = future;
    return future;
  }
}

final class _AudioProduct {
  const _AudioProduct({
    required this.path,
    required this.durationMs,
    required this.codec,
    required this.bitRate,
    required this.sampleRate,
  });

  final String path;
  final int durationMs;
  final String codec;
  final int bitRate;
  final int sampleRate;
}

Future<Directory> _defaultTempDirectory() async {
  final Directory base = await getTemporaryDirectory();
  final Directory directory = Directory('${base.path}${Platform.pathSeparator}echofold-exports');
  if (!await directory.exists()) {
    await directory.create(recursive: true);
  }
  return directory;
}