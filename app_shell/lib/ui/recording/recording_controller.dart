/// 编排录音与本地转写；所有会话状态都由原生快照确认。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../../native/platform_contracts.dart';
import 'recording_platform.dart';

/// 最近一次录音通知的影响面；应用层据此区分高频重建与全局业务通知。
enum RecordingEmitKind {
  /// 只有原生振幅批变化。
  amplitude,

  /// 只有 elapsedMs/振幅等录音页时钟字段变化。
  clock,

  /// 状态、会话、存储、失败、dispatch、onlyRecording 或连接/忙碌等业务变化。
  state,
}

/// 一次原生 ASR 排空回执；false 表示超时/失败，绝不代表已确认。
final class AsrDrainResult {
  const AsrDrainResult({required this.drained, this.error});

  final bool drained;

  /// 通道异常或无效回执；超时为 null。
  final Object? error;

  bool get timedOut => !drained && error == null;
}

final class RecordingController extends ChangeNotifier {
  RecordingController({RecordingPlatform? platform})
      : _platform = platform ?? const ChannelRecordingPlatform();

  final RecordingPlatform _platform;
  StreamSubscription<Object?>? _sessions;
  StreamSubscription<Object?>? _amplitudes;
  RecordingUiState _snapshot = const RecordingUiState.idle();
  AppFailure? _failure;
  int _sequence = -1;
  int _lastMonoNs = -1;
  int _connection = 0;
  bool _pending = false;
  bool _connecting = false;
  bool _ready = false;
  bool _connected = false;
  bool _disposed = false;
  bool _permanentlyDenied = false;
  bool _pcmDispatching = false;
  bool _onlyRecording = true;
  bool _refreshingModel = false;
  RecordingEmitKind _lastEmitKind = RecordingEmitKind.state;
  String modelMessage = '尚未读取本地模型状态';
  bool modelAvailable = false;

  /// 最近一次通知的影响面；振幅/时钟变化可只重建录音页高频视图。
  RecordingEmitKind get lastEmitKind => _lastEmitKind;

  /// 最近一次成功命令确认的实际采集长度。
  ///
  /// IDLE 快照会在状态里把 `elapsedMs` 归零，但冲刷分层任务仍需要本次命令真正
  /// 覆盖到的音频 offset；因此在应用快照前保存会话与进度，只由显式命令更新。
  int? _confirmedCapturedMs;
  String? _confirmedCapturedSessionId;

  int? get confirmedCapturedMs => _confirmedCapturedMs;
  String? get confirmedCapturedSessionId => _confirmedCapturedSessionId;

  Future<void> refreshModel() async {
    if (_disposed || _refreshingModel || _pending) return;
    _refreshingModel = true;
    _emit();
    try {
      final result = await _platform.invoke(PlatformMethods.modelStatus);
      if (_disposed) return;
      _applyModel(result);
    } catch (error) {
      if (_disposed) return;
      modelAvailable = false;
      final String detail = error is PlatformException
          ? error.message ?? error.code : '请重试读取本地模型状态';
      modelMessage = '模型状态读取失败：$detail。仍可选择仅录音。';
    } finally {
      _refreshingModel = false;
      _emit();
    }
  }

  bool get canImportModel => !busy && !_disposed && _snapshot.canStart;

  Future<void> importModel() async {
    if (!canImportModel) return;
    await _perform(() async {
      try {
        final result = await _platform.invoke(PlatformMethods.modelImport);
        if (!_disposed) _applyModel(result);
      } on PlatformException catch (error) {
        // 关闭系统目录选择器是正常取消，保留已确认的模型状态。
        if (error.code != 'IMPORT_CANCELLED') rethrow;
      }
    });
  }

  /// 回滚到上一个已校验权重；源目录与哈希由原生复核。
  Future<void> rollbackModel() async {
    if (busy || _disposed) return;
    await _perform(() async {
      final Map<Object?, Object?> result =
          await _platform.invoke(PlatformMethods.modelRollback);
      if (!_disposed) _applyModel(result);
    });
  }

  /// 删除未在使用中的导入模型；只改动应用私有的模型目录。
  Future<void> deleteModel() async {
    if (busy || _disposed) return;
    await _perform(() async {
      final Map<Object?, Object?> result =
          await _platform.invoke(PlatformMethods.modelDelete);
      if (!_disposed) _applyModel(result);
    });
  }

  /// 重试此前失败的模型准备步骤。
  Future<void> retryModel() async {
    if (busy || _disposed) return;
    await _perform(() async {
      final Map<Object?, Object?> result =
          await _platform.invoke(PlatformMethods.modelRetry);
      if (!_disposed) _applyModel(result);
    });
  }

  void _applyModel(Map<Object?, Object?> result) {
    if (result['available'] is! bool || result['message'] is! String) {
      throw PlatformException(code: 'MODEL_STATUS_INVALID', message: '模型服务返回了无效状态');
    }
    modelAvailable = result['available']! as bool;
    modelMessage = result['message']! as String;
  }

  bool get onlyRecording => _onlyRecording;
  bool get waveformFrozen => _snapshot.waveformFrozen || !_pcmDispatching || !_connected;

  bool get ready => _ready && !_disposed;
  bool get connected => _connected;
  bool get permanentlyDenied => _permanentlyDenied;
  bool get recoveryRequired =>
      _failure?.code == 'RECORDING_RECOVERY_REQUIRED' ||
      _snapshot.failure?.code == 'RECORDING_RECOVERY_REQUIRED';
  bool get busy => _pending || _connecting || _refreshingModel;
  bool get canStart => ready && connected && !busy && _snapshot.canStart;
  bool get canPause => ready && connected && !busy && _snapshot.canPause;
  bool get canResume => ready && connected && !busy && _snapshot.canResume;
  bool get canStop => ready && connected && !busy && !recoveryRequired &&
      (_snapshot.canStop ||
          (_snapshot.state == SessionState.failed && _snapshot.sessionId != null));

  bool get modelReady => modelAvailable;

  RecordingUiState get state => RecordingUiState(
        state: _snapshot.state,
        sessionId: _snapshot.sessionId,
        elapsedMs: _snapshot.elapsedMs,
        amplitudes: _snapshot.amplitudes,
        transcriptAvailable: false,
        storageWarning: _snapshot.storageWarning,
        failure: _failure ?? _snapshot.failure,
        isDispatching: busy,
      );

  /// 首次显示、回到前台或用户重新连接时，重订阅并读取权威快照。
  Future<void> connect() async {
    if (_disposed || _connecting) return;
    _connecting = true;
    _connected = false;
    final int connection = ++_connection;
    _emit();
    try {
      await _sessions?.cancel();
      await _amplitudes?.cancel();
      if (_disposed || connection != _connection) return;
      _sessions = _platform.sessions.listen(
        _receiveSnapshot,
        onError: (Object error) => _connectionLost(error, connection),
        onDone: () => _connectionLost(null, connection),
      );
      _amplitudes = _platform.amplitudes.listen(
        _receiveAmplitude,
        onError: (Object error) => _connectionLost(error, connection),
        onDone: () => _connectionLost(null, connection),
      );
      _connected = true;
      await _refresh();
      if (_failure?.code == 'EVENTS_DISCONNECTED' ||
          _failure?.code == 'RECORDING_CONNECTION_FAILED') {
        _failure = null;
      }
    } catch (error) {
      _connected = false;
      _failure = _describe(error);
    } finally {
      _connecting = false;
      _emit();
    }
  }

  void _connectionLost(Object? error, int connection) {
    if (_disposed || connection != _connection) return;
    _connected = false;
    _failure = const AppFailure(
      code: 'EVENTS_DISCONNECTED',
      message: '录音状态连接已断开。请点击“重新连接”确认当前录音状态。',
    );
    _emit();
  }

  Future<void> _refresh() async {
    final Map<Object?, Object?> result =
        await _platform.invoke(PlatformMethods.recordingSnapshot);
    if (_disposed) return;
    _applySnapshot(result);
    _ready = true;
  }

  /// 模型可用时直接启动本地转写，不自动降级为仅录音。
  Future<void> start() async {
    if (!modelReady) return;
    await _start(onlyRecording: false);
  }

  /// 只由用户在确认弹窗明确选择“仅录音”后调用。
  Future<void> startOnlyRecording() => _start(onlyRecording: true);

  Future<void> _start({required bool onlyRecording}) async {
    if (!canStart) return;
    await _perform(() async {
      final Map<Object?, Object?> permission =
          await _platform.invoke(PlatformMethods.requestMicrophone);
      if (_disposed) return;
      if (permission['granted'] != true) {
        _permanentlyDenied = permission['permanentlyDenied'] == true;
        throw PlatformException(
          code: PlatformErrorCodes.microphoneDenied,
          message: _permanentlyDenied
              ? '麦克风权限已被拒绝，请前往系统设置允许麦克风后重试。'
              : '未获得麦克风权限，尚未开始录音。请允许麦克风后重试。',
        );
      }
      _permanentlyDenied = false;
      final Map<Object?, Object?> result = await _platform.invoke(
        PlatformMethods.startRecording,
        <String, Object?>{'commandId': const Uuid().v4(), 'onlyRecording': onlyRecording},
      );
      if (!_disposed) _applySnapshot(result);
    });
  }

  Future<void> pause() => _command('PAUSE', canPause);
  Future<void> resume() => _command('RESUME', canResume);
  Future<void> stop() => _command('STOP', canStop);

  /// 把已存在的会话绑定为可续录暂停；不新建 ID、不覆写旧块。
  ///
  /// 成功后 [state] 为 PAUSED 且 sessionId 与入参一致；失败时保留原会话并返回 false。
  Future<bool> openExisting(String sessionId, {required int asrStartSeq}) async {
    if (_disposed || sessionId.isEmpty || busy) return false;
    bool opened = false;
    await _perform(() async {
      final Map<Object?, Object?> result = await _platform.invoke(
        PlatformMethods.recordingReopen,
        <String, Object?>{
          'commandId': const Uuid().v4(),
          'sessionId': sessionId,
          'asrStartSeq': asrStartSeq,
        },
      );
      if (_disposed) return;
      _applySnapshot(result);
      opened = _snapshot.sessionId == sessionId;
    });
    return opened && _failure == null;
  }

  /// 保存前等待该会话最后一批 ASR 事件已交付 Flutter；超时或失败绝不伪造成功。
  ///
  /// `drained` 只以原生回执为准：原生在确认共享缓冲与该会话后备 FINAL 都清空后
  /// 才返回 true，超时返回 false；通道异常则保留 [AsrDrainResult.error]。
  Future<AsrDrainResult> flushAsr(String sessionId) async {
    if (_disposed || sessionId.isEmpty) {
      return const AsrDrainResult(drained: false);
    }
    try {
      final Map<Object?, Object?> result = await _platform.invoke(
          PlatformMethods.flushAsr, <String, Object?>{'sessionId': sessionId});
      final Object? drained = result['drained'];
      if (drained is! bool) {
        return const AsrDrainResult(
          drained: false,
          error: '原生排空回执缺少 drained 布尔值',
        );
      }
      return AsrDrainResult(drained: drained);
    } catch (error) {
      return AsrDrainResult(drained: false, error: error);
    }
  }

  Future<void> _command(String command, bool allowed) async {
    if (!allowed) return;
    final String? sessionId = _snapshot.sessionId;
    await _perform(() async {
      final Map<Object?, Object?> result = await _platform.invoke(
        PlatformMethods.recordingCommand,
        <String, Object?>{'commandId': const Uuid().v4(), 'command': command},
      );
      if (_disposed) return;
      _recordCommandWatermark(result, sessionId);
      _applySnapshot(result);
    });
  }

  /// 原生命令返回的是执行后的权威快照；在 IDLE 清零 `elapsedMs` 之前保留本次
  /// 实际冲刷水位，供暂停/停止后的分层任务使用。无效命令不会走到这里。
  void _recordCommandWatermark(Map<Object?, Object?> result, String? sessionId) {
    final Object? captured = result['capturedMs'];
    if (captured is! int || captured < 0) return;
    final Object? returnedSession = result['sessionId'];
    final String? effectiveSession = returnedSession is String && returnedSession.isNotEmpty
        ? returnedSession
        : sessionId;
    if (effectiveSession == null || effectiveSession.isEmpty) return;
    _confirmedCapturedMs = captured;
    _confirmedCapturedSessionId = effectiveSession;
  }

  Future<void> openSettings() async {
    if (busy || _disposed) return;
    await _perform(() async {
      await _platform.invoke(PlatformMethods.openAppSettings);
    });
  }

  Future<void> _perform(Future<void> Function() action) async {
    _pending = true;
    _failure = null;
    _emit();
    try {
      await action();
    } catch (error) {
      if (_disposed) return;
      final AppFailure failure = _describe(error);
      // 命令失败后仍读取实际状态，尤其不能把封存失败当成空闲。
      try {
        await _refresh();
      } catch (_) {
        // 保留最后确认的会话，并展示最初的操作失败。
      }
      if (_disposed) return;
      _failure = failure;
    } finally {
      _pending = false;
      _emit();
    }
  }

  void _receiveSnapshot(Object? payload) {
    if (_disposed) return;
    try {
      if (payload is! Map) throw const FormatException('无效快照');
      final bool wasReady = _ready;
      final RecordingEmitKind? kind = _applySnapshot(payload);
      _ready = true;
      // 原生 100ms 重投同 sequence、暂停期重复同值快照都不应触发任何重建；
      // 只改变时钟字段的快照只推录音页视图；业务变化仍走全局通知。
      if (kind != null) {
        _emit(kind: kind);
      } else if (!wasReady) {
        _emit();
      }
    } catch (error) {
      _failure = _describe(error);
      _emit();
    }
  }

  RecordingEmitKind? _applySnapshot(Map<Object?, Object?> map) {
    final Object? sequence = map['sequence'];
    final Object? captured = map['capturedMs'];
    final Object? id = map['sessionId'];
    final Object? status = map['status'];
    final Object? dispatch = map['dispatchState'];
    if (sequence is! int || sequence < 0 || captured is! int || captured < 0 ||
        (id != null && (id is! String || id.isEmpty)) || status is! String ||
        (dispatch != 'BLOCKED' && dispatch != 'DISPATCHING') ||
        map['onlyRecording'] is! bool ||
        (map['errorCode'] != null && map['errorCode'] is! String) ||
        (map['errorMessage'] != null && map['errorMessage'] is! String)) {
      throw const FormatException('录音快照格式不正确');
    }
    final SessionState next = SessionState.fromWireName(status);
    // 只拒绝更旧的 sequence；同 sequence 重投仍允许应用幂等的业务字段。
    if (sequence < _sequence) return null;
    final RecordingUiState before = _snapshot;
    final bool beforeOnlyRecording = _onlyRecording;
    final bool beforeDispatching = _pcmDispatching;
    _onlyRecording = map['onlyRecording']! as bool;
    _pcmDispatching = dispatch == 'DISPATCHING';
    final bool newSession = id != _snapshot.sessionId;
    // 原生结束后会保留旧会话最终 capturedMs；它不属于新的空闲录音面。
    // 只在权威 IDLE 快照确认会话释放后清空当前态，失败仍保留旧会话。
    final bool idle = next == SessionState.idle;
    if (newSession) _lastMonoNs = -1;
    final String? code = map['errorCode'] as String?;
    final String? message = map['errorMessage'] as String?;
    _snapshot = RecordingUiState(
      state: next,
      sessionId: id as String?,
      elapsedMs: idle ? 0 : captured,
      amplitudes: idle || newSession ? const <AmplitudePoint>[] : _snapshot.amplitudes,
      transcriptAvailable: false,
      storageWarning: next == SessionState.lowStoragePaused
          ? '可用空间不足，录音已暂停。请释放空间后结束并保存。'
          : null,
      isDispatching: false,
      failure: code != null
          ? _describe(PlatformException(code: code, message: message))
          : next == SessionState.recording && dispatch == 'BLOCKED'
              ? const AppFailure(code: 'CAPTURE_BLOCKED', message: '录音采集已中断。请结束并保存当前录音后重试。')
              : null,
    );
    _sequence = sequence;
    if (!_sameSnapshotStructure(before, _snapshot) ||
        beforeOnlyRecording != _onlyRecording ||
        beforeDispatching != _pcmDispatching) {
      return RecordingEmitKind.state;
    }
    if (before.elapsedMs != _snapshot.elapsedMs ||
        !identical(before.amplitudes, _snapshot.amplitudes)) {
      return RecordingEmitKind.clock;
    }
    return null;
  }

  /// 业务字段比较（不含 elapsedMs 与振幅历史），决定是否需要全局通知。
  static bool _sameSnapshotStructure(RecordingUiState a, RecordingUiState b) =>
      a.state == b.state &&
      a.sessionId == b.sessionId &&
      a.transcriptAvailable == b.transcriptAvailable &&
      a.storageWarning == b.storageWarning &&
      a.isDispatching == b.isDispatching &&
      a.failure?.code == b.failure?.code &&
      a.failure?.message == b.failure?.message;

  /// 处理原生批量振幅事件：一次 tick 可能携带多个按序样本。
  ///
  /// 批内任一样本有效即应用该批；顺序由原生保证（同队列按序排空），
  /// 批内样本按 `capturedEndMs` 升序进入状态。
  void _receiveAmplitude(Object? payload) {
    if (_disposed || waveformFrozen || _snapshot.sessionId == null) return;
    final List<Object?>? batch = switch (payload) {
      Map single => <Object?>[single],
      List batch => batch,
      _ => null,
    };
    if (batch == null || batch.isEmpty) return;
    final List<AmplitudePoint> accepted = <AmplitudePoint>[];
    for (final Object? item in batch) {
      if (item is! Map || item['sessionId'] != _snapshot.sessionId) continue;
      final Object? mono = item['monoNs'];
      final Object? captured = item['capturedEndMs'];
      final Object? rms = item['rms'];
      final Object? peak = item['peak'];
      if (mono is! int || mono <= _lastMonoNs || captured is! int || captured < 0 ||
          rms is! num || peak is! num || !rms.isFinite || !peak.isFinite ||
          (_snapshot.amplitudes.isNotEmpty &&
              captured < _snapshot.amplitudes.last.capturedEndMs)) {
        continue;
      }
      _lastMonoNs = mono;
      accepted.add(AmplitudePoint(monoNs: mono, capturedEndMs: captured,
          rms: rms.toDouble(), peak: peak.toDouble()));
    }
    if (accepted.isEmpty) return;
    final int windowMs = accepted.last.capturedEndMs - 8000;
    final List<AmplitudePoint> points = <AmplitudePoint>[
      ..._snapshot.amplitudes.where((AmplitudePoint p) => p.capturedEndMs >= windowMs),
      ...accepted,
    ];
    const int capacity = 400;
    if (points.length > capacity) points.removeRange(0, points.length - capacity);
    _snapshot = RecordingUiState(
      state: _snapshot.state,
      sessionId: _snapshot.sessionId,
      elapsedMs: _snapshot.elapsedMs,
      amplitudes: List<AmplitudePoint>.unmodifiable(points),
      transcriptAvailable: false,
      storageWarning: _snapshot.storageWarning,
      failure: _snapshot.failure,
      isDispatching: false,
    );
    _emit(kind: RecordingEmitKind.amplitude);
  }

  AppFailure _describe(Object error) {
    if (error is PlatformException) {
      final String message = switch (error.code) {
        'MODEL_IMPORT_FAILED' || 'IMPORT_BUSY' || 'MODEL_STATUS_INVALID' =>
          '本地模型导入失败：${error.message ?? error.code}',
        'RECORDING_RECOVERY_REQUIRED' =>
          '当前录音需要恢复，音频文件已保留。此版本尚未提供恢复入口，请保留应用数据，等待恢复功能处理后再开始新录音。',
        PlatformErrorCodes.sealFailed =>
          '保存失败，当前录音仍保留。请释放存储空间后点击“重试保存”，不要开始新录音。',
        PlatformErrorCodes.storageLow =>
          '存储空间不足。请先释放空间，再重试当前操作。',
        PlatformErrorCodes.microphoneDenied => _permanentlyDenied
            ? '麦克风权限已被拒绝，请前往系统设置允许麦克风后重试。'
            : '未获得麦克风权限，尚未开始录音。请允许麦克风后重试。',
        PlatformErrorCodes.foregroundUnavailable =>
          '录音服务暂时无法启动。请保持应用在前台后重试。',
        _ => error.message ?? '录音操作失败，请重新连接确认状态后重试。',
      };
      return AppFailure(code: error.code, message: message);
    }
    return const AppFailure(
      code: 'RECORDING_CONNECTION_FAILED',
      message: '无法确认录音状态，请点击“重新连接”后重试。',
    );
  }

  void _emit({RecordingEmitKind kind = RecordingEmitKind.state}) {
    _lastEmitKind = kind;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    ++_connection;
    unawaited(_sessions?.cancel());
    unawaited(_amplitudes?.cancel());
    // 页面离开只断开监听，绝不隐式暂停或停止原生录音。
    super.dispose();
  }
}
