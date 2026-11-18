import 'dart:async';

import 'package:flutter/material.dart';

import 'app/app_contract.dart';
import 'ui/recording/app_composition.dart';
import 'ui/recording/recording_app_controller.dart';
import 'ui/recording/recording_page.dart';
import 'ui/theme/echo_theme.dart';

void main() {
  runApp(const EchoFoldApp());
}

/// 应用根：数据库、转写投影、分层处理器、播放/导出、设置与录音控制器只创建一次。
class EchoFoldApp extends StatefulWidget {
  const EchoFoldApp({super.key, this.controller});

  /// 测试注入的已装配控制器；为空时构造生产组合，并由本 widget 负责关闭。
  final EchoAppController? controller;

  @override
  State<EchoFoldApp> createState() => _EchoFoldAppState();
}

class _EchoFoldAppState extends State<EchoFoldApp> {
  late final EchoAppController _controller =
      widget.controller ?? buildProductionAppController();
  late final bool _ownsController = widget.controller == null;

  @override
  void initState() {
    super.initState();
    if (_controller is RecordingAppController) {
      unawaited(_controller.initialize());
    }
  }

  @override
  void dispose() {
    // 关闭只能异步进行；控制器先标记自身已释放，不会再向上冒泡通知。
    if (_ownsController) unawaited(_controller.disposeController());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'EchoFold',
      theme: EchoTheme.dark,
      home: RecordingPage(app: _controller),
    );
  }
}