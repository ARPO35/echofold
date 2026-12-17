/// 导出内容的系统保存边界。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

/// 把导出字节写到用户选择的位置；返回最终 URI，null 表示用户取消。
abstract interface class ExportDestinationSaver {
  Future<Uri?> saveBytes({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
  });

  Future<Uri?> saveAudioFile({
    required String fileName,
    required String sourcePath,
    required String mimeType,
  });
}

/// 生产实现：唯一接触 FilePicker 的入口。
final class SystemExportDestinationSaver implements ExportDestinationSaver {
  const SystemExportDestinationSaver();

  @override
  Future<Uri?> saveBytes({
    required String fileName,
    required Uint8List bytes,
    required String mimeType,
  }) =>
      FilePicker.saveFile(fileName: fileName, bytes: bytes, mimeType: mimeType);

  @override
  Future<Uri?> saveAudioFile({
    required String fileName,
    required String sourcePath,
    required String mimeType,
  }) async {
    final Uint8List bytes = await File(sourcePath).readAsBytes();
    return saveBytes(fileName: fileName, bytes: bytes, mimeType: mimeType);
  }
}
