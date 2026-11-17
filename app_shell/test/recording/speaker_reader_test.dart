import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:echofold_app/native/asr_event_bridge.dart';
import 'package:echofold_app/ui/reading/transcript_reader.dart';
import 'package:echofold_app/ui/recording/transcript_controller.dart';
import 'package:echofold_app/ui/theme/echo_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'speaker_persistence_test.dart' show finalEvent, speaker;

void main() {
  testWidgets('真实reader支持改名与人工重叠纠正，标签更新不复制文字', (tester) async {
    final source = StreamController<Object?>();
    final controller = TranscriptController(bridge: AsrEventBridge(eventStream: source.stream))..setSession('s');
    final boundary = GlobalKey();
    await tester.pumpWidget(MaterialApp(theme: EchoTheme.dark, home: Scaffold(body:
      RepaintBoundary(key: boundary, child: TranscriptReader(controller: controller)))));
    source.add(speaker(seq: 4, start: 0, end: 500).toJson());
    source.add(speaker(seq: 3, revision: 2, start: 500, id: 'speaker-2').toJson());
    source.add(finalEvent().toJson());
    await tester.pumpAndSettle();
    expect(find.text('混合音频 · 无逐词归属'), findsOneWidget);
    await tester.tap(find.widgetWithText(ActionChip, 'speaker-1'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '讲者甲');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ActionChip, '讲者甲'), findsOneWidget);
    await tester.tap(find.byTooltip('纠正说话人'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重叠'));
    await tester.pumpAndSettle();
    expect(find.text('人工纠正'), findsOneWidget);
    expect(find.text('重叠'), findsOneWidget);
    expect(find.text('原始文字'), findsOneWidget);
    // 可选视觉证据：仅渲染真实组件和协议注入，不代表模型实测。
    if (Platform.environment['ECHOFOLD_SPEAKER_SCREENSHOT'] == '1') {
      final render = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await render.toImage(pixelRatio: 2);
        try {
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('/tmp/echofold-speaker-ui.png').writeAsBytes(bytes!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      controller.dispose();
      await source.close();
    });
  });
}
