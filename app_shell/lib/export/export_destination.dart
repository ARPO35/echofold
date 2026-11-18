/// 导出内容的系统保存边界。
///
/// 生产实现使用 Android 系统文档保存选择器；用户取消返回 null，不算失败。
/// 音频只读取原生已验证的缓存产物，读完即交给选择器，不伪造“已保存”。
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

  /// 音频走同一选择器；大文件读取失败必须抛错，不能返回假成功。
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