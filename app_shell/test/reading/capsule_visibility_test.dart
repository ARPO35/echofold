/// 底部浮层与常用胶囊可见性契约测试（独立文件，避免与正文/光标测试共享）。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/reading/transcript_reader.dart';
import 'package:echofold_app/ui/theme/echo_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

Widget _readerApp(
  FakeAppController controller, {
  int? playbackPositionMs,
  ValueChanged<bool>? onCapsuleVisibilityChanged,
  bool reduceMotion = true,
}) {
  return MaterialApp(
    theme: EchoTheme.dark,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(1),
        disableAnimations: reduceMotion,
      ),
      child: child ?? const SizedBox.shrink(),
    ),
    home: Scaffold(
      body: TranscriptReader(
        controller: controller,
        playbackPositionMs: playbackPositionMs,
        onCapsuleVisibilityChanged: onCapsuleVisibilityChanged,
        onPlaySegment: (SegmentView segment) {},
      ),
    ),
  );
}

Offset _segmentCenter(WidgetTester tester, String flowId, int textOffset) {
  final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
    find.descendant(
      of: find.byKey(ValueKey<String>('reading-flow-text-$flowId')),
      matching: find.byType(RichText),
    ),
  );
  final List<TextBox> boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: textOffset, extentOffset: textOffset + 1),
  );
  return paragraph.localToGlobal(boxes.first.toRect().center);
}

Future<void> _tapSegment(WidgetTester tester, String flowId, int textOffset) async {
  await tester.tapAt(_segmentCenter(tester, flowId, textOffset));
  await tester.pump();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('选段胶囊可见性经帧末回调通知父级', (WidgetTester tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: '第一段文字'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
      mode: ReadingMode.freeReading,
    );
    final List<bool> events = <bool>[];
    await tester.pumpWidget(
      _readerApp(controller, onCapsuleVisibilityChanged: events.add),
    );
    await tester.pump();
    expect(events, isEmpty, reason: '初始无选中不应报告可见');

    await _tapSegment(tester, 'a', 0);
    expect(events, <bool>[true]);

    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-close')),
    );
    await tester.pumpAndSettle();
    expect(events, <bool>[true, false], reason: '清空选择后只报告一次不可见');
  });

  testWidgets('播放态收起选段胶囊时报告不可见', (WidgetTester tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: '第一段文字'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
      mode: ReadingMode.freeReading,
    );
    final List<bool> events = <bool>[];
    int? position;
    Widget build() => _readerApp(
          controller,
          playbackPositionMs: position,
          onCapsuleVisibilityChanged: events.add,
        );
    await tester.pumpWidget(build());
    await _tapSegment(tester, 'a', 0);
    expect(events, <bool>[true]);

    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-play')),
    );
    await tester.pump();
    position = 500;
    await tester.pumpWidget(build());
    await tester.pump();
    expect(events, <bool>[true, false], reason: '播放态收起常用胶囊需报告不可见');
  });

  testWidgets('回到最新消失先淡出再移除且退出期关闭命中', (WidgetTester tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: '一段内容'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
      mode: ReadingMode.freeReading,
    );
    await tester.pumpWidget(_readerApp(controller, reduceMotion: false));
    await tester.pumpAndSettle();

    final Finder back = find.byKey(
      const ValueKey<String>('reading-back-to-latest'),
    );
    expect(back, findsOneWidget);

    controller.publish(segments: const <SegmentView>[]);
    await tester.pump();
    expect(back, findsOneWidget, reason: '退出动画期间仍挂载');
    final IgnorePointer guard = tester.widget<IgnorePointer>(
      find.ancestor(of: back, matching: find.byType(IgnorePointer)).first,
    );
    expect(guard.ignoring, isTrue, reason: '退出动画期间关闭命中');

    await tester.pumpAndSettle();
    expect(back, findsNothing, reason: '动画结束后移除');
  });
}
