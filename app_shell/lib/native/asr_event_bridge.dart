import 'dart:async';

import 'package:flutter/services.dart';

import '../ui/diagnostics/debug_log.dart';
import 'asr_event.dart';

/// 原生 ASR 事件通道名称；Kotlin 侧必须使用同名 EventChannel。
const String asrEventChannelName = 'com.echofold.app/asr_events';

/// ASR 事件桥：解析载荷、按世代与 eventId 门控、按订阅懒启动通道。
final class AsrEventBridge {
  AsrEventBridge({
    EventChannel? channel,
    Stream<Object?>? eventStream,
    int maxTrackedEventIds = AsrEventGate.defaultMaxTrackedEventIds,
  })  : _source = eventStream ??
            (channel ?? const EventChannel(asrEventChannelName))
                .receiveBroadcastStream(),
        _maxTrackedEventIds = maxTrackedEventIds {
    if (maxTrackedEventIds <= 0) {
      throw ArgumentError.value(maxTrackedEventIds, 'maxTrackedEventIds', '必须为正数');
    }
  }

  final Stream<Object?> _source;
  final int _maxTrackedEventIds;

  late final StreamController<AsrEvent> _events =
      StreamController<AsrEvent>.broadcast(
        onListen: _subscribe,
        onCancel: _cancelIfIdle,
      );
  late final StreamController<Object?> _malformedEvents =
      StreamController<Object?>.broadcast(
        onListen: _subscribe,
        onCancel: _cancelIfIdle,
      );

  StreamSubscription<Object?>? _subscription;
  int _generation = 0;
  Set<String> _seenEventIds = <String>{};
  String? _sessionId;
  bool _sessionSelected = false;
  bool _disposed = false;

  /// 首个事件到达前选择会话，切换时重置旧会话的世代门控。
  void setSession(String? sessionId) {
    _sessionSelected = true;
    if (_sessionId == sessionId) return;
    _sessionId = sessionId;
    _generation = 0;
    _seenEventIds = <String>{};
  }

  Stream<AsrEvent> get events => _events.stream;

  Stream<Object?> get malformedEvents => _malformedEvents.stream;

  int get generation => _generation;

  void _subscribe() {
    if (_disposed || _subscription != null) return;
    _subscription = _source.listen(_handlePayload, onError: _events.addError);
  }

  void _cancelIfIdle() {
    if (_events.hasListener || _malformedEvents.hasListener) return;
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) unawaited(subscription.cancel());
  }

  void _handlePayload(Object? payload) {
    final AsrEvent event;
    try {
      event = AsrEvent.fromJson(_asStringKeyedMap(payload));
    } on FormatException {
      _malformedEvents.add(payload);
      return;
    }
    if (event.sessionId != _sessionId) {
      if (_sessionSelected) return;
      _sessionId = event.sessionId;
      _generation = 0;
      _seenEventIds = <String>{};
    }
    final AsrEventGateResult result = AsrEventGate.evaluate(
      event: event,
      generation: _generation,
      seenEventIds: _seenEventIds,
      maxTrackedEventIds: _maxTrackedEventIds,
    );
    if (!result.accepted) return;
    _generation = result.generation;
    _seenEventIds = result.seenEventIds;
    final bool stable =
        event.kind == AsrEventKind.finalEvent || event.kind == AsrEventKind.gap;
    DebugLog.instance.write(
      DebugLogCategory.asr,
      stable ? DebugLogLevel.info : DebugLogLevel.debug,
      'asr.event=${event.kind.wireName} gen=${event.generation} seq=${event.seq}',
    );
    _events.add(event);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) await subscription.cancel();
    await _events.close();
    await _malformedEvents.close();
  }
}

/// EventChannel 的载荷是 `Map<Object?, Object?>`，统一转成字符串键的 Map。
Map<String, Object?> _asStringKeyedMap(Object? payload) {
  if (payload is Map) {
    return payload.map((key, value) => MapEntry(key.toString(), value));
  }
  throw FormatException('ASR 事件载荷必须是 Map，实际为 ${payload.runtimeType}');
}
