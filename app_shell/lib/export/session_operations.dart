/// 导出与删除的会话操作服务。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../data/echo_database.dart';
import '../diagnostics/platform_invoker.dart';
import '../native/platform_contracts.dart';
import '../playback/recording_catalog.dart';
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

final class ExportException implements Exception {
  const ExportException(this.code, this.message);

  final String code;
  final String message;

  bool get reencodeRequired => code == PlatformErrorCodes.reencodeRequired;

  @override
  String toString() => 'ExportException($code): $message';
}

final class SessionOperationsException implements Exception {
  const SessionOperationsException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'SessionOperationsException($code): $message';
}

/// 会话操作入口。
final class SessionOperations {
  SessionOperations({
    required EchoDatabase database,
    required PlatformInvoker invoker,
    ExportDestinationSaver? saver,
    Future<Directory> Function()? tempDirectory,
    DateTime Function()? nowUtc,
    String Function()? newExportId,
  })  :
        // ignore: prefer_initializing_formals
        _database = database,
        // ignore: prefer_initializing_formals
        _invoker = invoker,
        _saver = saver ?? const SystemExportDestinationSaver(),
        _tempDirectory = tempDirectory ?? _defaultTempDirectory,
        _nowUtc = nowUtc ?? DateTime.now,
        _newExportId = newExportId ?? (() => const Uuid().v4());

  final EchoDatabase _database;
  final PlatformInvoker _invoker;
  final ExportDestinationSaver _saver;
  final Future<Directory> Function() _tempDirectory;
  final DateTime Function() _nowUtc;
  final String Function() _newExportId;

  String? _activeExportId;

  /// 读取原生目录；先按墓碑清 Drift（事务成功后才 ack），读取失败不删除。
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
        // 墓碑保留：下一次列表或重启继续对账。
      }
    }
    return List<RecordingCatalogEntry>.unmodifiable(catalog.sessions);
  }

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

  Future<void> cancelExport() async {
    final String? exportId = _activeExportId;
    if (exportId == null) return;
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
      final int bytes = await File(product.path).length();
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
      if (productPath != null) await _deleteQuietly(File(productPath));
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
    if (path is! String ||
        path.isEmpty ||
        durationMs is! int ||
        codec is! String ||
        codec.isEmpty ||
        bitRate is! int ||
        sampleRate is! int) {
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
      // 工具临时产物清理失败不影响用户文件。
    }
  }

  Future<void> _deleteSessionRows(String sessionId) async {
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
    return '${local.year}${two(local.month)}${two(local.day)}-'
        '${two(local.hour)}${two(local.minute)}';
  }

  /// 文件名不得包含路径分隔符或控制字符；中文与空格保留。
  String _safeName(String raw) {
    final String cleaned = raw.replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), '_').trim();
    final String truncated = cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
    return truncated.isEmpty ? '会话' : truncated;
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
  final Directory directory =
      Directory('${base.path}${Platform.pathSeparator}echofold-exports');
  if (!await directory.exists()) {
    await directory.create(recursive: true);
  }
  return directory;
}
