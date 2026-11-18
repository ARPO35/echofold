/// 平台通道调用的最小可注入边界。
///
/// 回听/导出/诊断共用本接口：生产实现是唯一直接接触 `MethodChannel` 的入口，
/// 测试用假 invoker 复现原生返回、错误码与延迟，不触碰设备。
library;

import 'package:flutter/services.dart';

import '../native/platform_contracts.dart';

/// 调用一个平台方法；参数与原生 DTO 由调用方按契约构造。
abstract interface class PlatformInvoker {
  Future<Object?> invoke(String method, [Map<String, Object?>? arguments]);
}

/// 生产实现：固定使用 [platformMethodsChannel]。
final class MethodChannelPlatformInvoker implements PlatformInvoker {
  MethodChannelPlatformInvoker({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(platformMethodsChannel);

  final MethodChannel _channel;

  @override
  Future<Object?> invoke(String method, [Map<String, Object?>? arguments]) =>
      _channel.invokeMethod<Object?>(method, arguments);
}