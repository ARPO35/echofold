import 'dart:async';

import 'package:echofold_app/native/platform_contracts.dart';
import 'package:echofold_app/ui/recording/recording_platform.dart';
import 'package:flutter/services.dart';

final class FakeRecordingPlatform implements RecordingPlatform {
  final StreamController<Object?> sessionEvents = StreamController<Object?>.broadcast(sync: true);
  final StreamController<Object?> amplitudeEvents = StreamController<Object?>.broadcast(sync: true);
  final List<String> commands = <String>[];
  Map<Object?, Object?> snapshot = <Object?, Object?>{
    'sessionId': null, 'status': 'IDLE', 'dispatchState': 'BLOCKED',
    'capturedMs': 0, 'onlyRecording': true, 'errorCode': null,
    'errorMessage': null, 'sequence': 0,
  };
  bool granted = true;
  bool permanentlyDenied = false;
  bool sealFails = false;
  int starts = 0;
  int permissions = 0;
  int settingsOpened = 0;
  Completer<void>? commandGate;
  bool modelAvailable = false;
  bool importedModelAvailable = true;
  Object? modelStatusError;
  Object? modelImportError;
  Completer<void>? modelStatusGate;
  Completer<void>? modelImportGate;
  int modelStatusReads = 0;
  int modelImports = 0;
  final List<({String sessionId, int asrStartSeq})> reopened = <({String sessionId, int asrStartSeq})>[];
  final List<String> flushedAsr = <String>[];
  final Map<String, int> reopenedCapturedMs = <String, int>{};
  Object? reopenError;
  Completer<void>? reopenGate;
  Completer<void>? flushGate;
  /// 默认排空成功；[drainResults] 按调用顺序逐个消耗，模拟超时后重试。
  bool drained = true;
  final List<bool> drainResults = <bool>[];
  Object? flushError;

  @override
  Stream<Object?> get sessions => sessionEvents.stream;
  @override
  Stream<Object?> get amplitudes => amplitudeEvents.stream;

  void publish(String status, {String? sessionId, int? capturedMs, String? errorCode}) {
    snapshot = <Object?, Object?>{
      ...snapshot,
      'status': status,
      'dispatchState': status == 'RECORDING' && errorCode == null ? 'DISPATCHING' : 'BLOCKED',
      'sessionId': status == 'IDLE' ? null : sessionId ?? snapshot['sessionId'] ?? 'session-1',
      'capturedMs': capturedMs ?? snapshot['capturedMs'],
      'errorCode': errorCode,
      'errorMessage': errorCode == null ? null : '原生保存失败',
      'sequence': (snapshot['sequence']! as int) + 1,
    };
    sessionEvents.add(snapshot);
  }

  /// 单条便捷方法；[pushAmplitudes] 直接模拟原生批量事件。
  void amplitude(int monoNs, int capturedMs, {String sessionId = 'session-1'}) {
    pushAmplitudes(<Map<String, Object?>>[
      <String, Object?>{'sessionId': sessionId, 'monoNs': monoNs, 'capturedEndMs': capturedMs, 'rms': 0.3, 'peak': 0.6},
    ]);
  }

  /// 模拟原生一次 tick 的批量事件。
  void pushAmplitudes(List<Map<String, Object?>> batch) {
    amplitudeEvents.add(batch);
  }

  @override
  Future<Map<Object?, Object?>> invoke(String method, [Map<String, Object?>? arguments]) async {
    switch (method) {
      case PlatformMethods.modelStatus:
        modelStatusReads++;
        await modelStatusGate?.future;
        if (modelStatusError case final Object error) throw error;
        return <Object?, Object?>{
          'available': modelAvailable,
          'message': modelAvailable ? '本地转写模型已就绪' : '尚未安装本地转写模型',
        };
      case PlatformMethods.modelImport:
        modelImports++;
        await modelImportGate?.future;
        if (modelImportError case final Object error) throw error;
        modelAvailable = importedModelAvailable;
        return <Object?, Object?>{
          'available': modelAvailable,
          'message': modelAvailable ? '本地模型导入完成' : '导入的模型不可用',
        };
      case PlatformMethods.recordingSnapshot:
        return snapshot;
      case PlatformMethods.recordingReopen:
        await reopenGate?.future;
        if (reopenError case final Object error) throw error;
        final String sessionId = arguments!['sessionId']! as String;
        final int asrStartSeq = arguments['asrStartSeq']! as int;
        reopened.add((sessionId: sessionId, asrStartSeq: asrStartSeq));
        snapshot = <Object?, Object?>{
          ...snapshot,
          'sessionId': sessionId,
          'status': 'PAUSED',
          'dispatchState': 'BLOCKED',
          'capturedMs': reopenedCapturedMs[sessionId] ?? snapshot['capturedMs'] ?? 0,
          'errorCode': null,
          'errorMessage': null,
          'sequence': (snapshot['sequence']! as int) + 1,
        };
        sessionEvents.add(snapshot);
        return snapshot;
      case PlatformMethods.flushAsr:
        flushedAsr.add(arguments!['sessionId']! as String);
        await flushGate?.future;
        if (flushError case final Object error) throw error;
        final bool result = drainResults.isNotEmpty
            ? drainResults.removeAt(0)
            : drained;
        return <Object?, Object?>{'drained': result};
      case PlatformMethods.requestMicrophone:
        permissions++;
        return <Object?, Object?>{'granted': granted, 'permanentlyDenied': permanentlyDenied};
      case PlatformMethods.openAppSettings:
        settingsOpened++;
        return <Object?, Object?>{};
      case PlatformMethods.startRecording:
        starts++;
        await commandGate?.future;
        snapshot = <Object?, Object?>{...snapshot, 'onlyRecording': arguments!['onlyRecording']};
        publish('RECORDING', capturedMs: 0);
        return snapshot;
      case PlatformMethods.recordingCommand:
        final String command = arguments!['command']! as String;
        commands.add(command);
        await commandGate?.future;
        if (command == 'STOP' && sealFails) {
          publish('FAILED', errorCode: PlatformErrorCodes.sealFailed);
          throw PlatformException(code: PlatformErrorCodes.sealFailed, message: '封存失败');
        }
        publish(switch (command) {'PAUSE' => 'PAUSED', 'RESUME' => 'RECORDING', _ => 'IDLE'});
        return snapshot;
      default:
        throw StateError('未预期的方法：$method');
    }
  }

  Future<void> dispose() async {
    await sessionEvents.close();
    await amplitudeEvents.close();
  }
}
