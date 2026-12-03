/// 阅读流变化动效：旧/新正文过渡、块高弹簧、邻段连续移动与降级路径。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/ui/motion/echo_motion.dart';
import 'package:echofold_app/ui/reading/reading_flow_motion.dart';
import 'package:echofold_app/ui/reading/transcript_flow.dart';
import 'package:echofold_app/ui/reading/transcript_reader.dart';
import 'package:echofold_app/ui/theme/echo_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

const ValueKey<String> _outgoingKey = ValueKey<String>(
  'reading-flow-outgoing-a',
);
const ValueKey<String> _neighborKey = ValueKey<String>('motion-neighbor');

Widget _motionApp({
  required String text,
  String? previousText,
  EchoMotion motion = EchoMotion.standard,
  bool animate = true,
  bool tickerEnabled = true,
  double width = 220,
}) {
  return MaterialApp(
    theme: EchoTheme.dark,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(1),
        disableAnimations: motion.reduceMotion,
      ),
      child: child ?? const SizedBox.shrink(),
    ),
    home: TickerMode(
      enabled: tickerEnabled,
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: width,
                child: ReadingFlowMotion(
                  key: const ValueKey<String>('motion-a'),
                  motion: motion,
                  flowId: 'a',
                  text: text,
                  style: const TextStyle(fontSize: 14, height: 1.5),
                  animate: animate,
                  previousText: previousText,
                  child: Text(text, key: const ValueKey<String>('current-text')),
                ),
              ),
              const Text('邻段', key: _neighborKey),
            ],
          ),
        ),
      ),
    ),
  );
}

FadeTransition _outgoingFade(WidgetTester tester) {
  return tester.widget<FadeTransition>(
    find.byKey(const ValueKey<String>('reading-flow-fade-a')),
  );
}

double _neighborTop(WidgetTester tester) =>
    tester.getTopLeft(find.byKey(_neighborKey)).dy;

Widget _readerApp(
  FakeReaderController controller, {
  bool active = true,
  bool reduceMotion = false,
  bool tickerEnabled = true,
}) {
  return MaterialApp(
    theme: EchoTheme.dark,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
      child: child ?? const SizedBox.shrink(),
    ),
    home: TickerMode(
      enabled: tickerEnabled,
      child: Scaffold(
        body: TranscriptReader(controller: controller, active: active),
      ),
    ),
  );
}

String _plainFlow(WidgetTester tester, String flowId) {
  final RichText rich = tester.widget<RichText>(
    find.descendant(
      of: find.byKey(ValueKey<String>('reading-flow-text-$flowId')),
      matching: find.byType(RichText),
    ),
  );
  return rich.text.toPlainText();
}

void main() {
  testWidgets('矫正更新时旧文字淡出、新文字就位并在结束后移除快照', (tester) async {
    await tester.pumpWidget(_motionApp(text: '旧的正确正文'));
    await tester.pumpAndSettle();
    expect(find.byKey(_outgoingKey), findsNothing);

    await tester.pumpWidget(
      _motionApp(text: '新的正文更准确', previousText: '旧的正确正文'),
    );
    await tester.pump();

    expect(find.byKey(_outgoingKey), findsOneWidget);
    expect(find.text('旧的正确正文'), findsOneWidget);
    expect(_outgoingFade(tester).opacity.value, closeTo(1, 0.01));

    await tester.pump(const Duration(milliseconds: 70));
    final double midOpacity = _outgoingFade(tester).opacity.value;
    expect(midOpacity, lessThan(1));
    expect(midOpacity, greaterThan(0));

    await tester.pumpAndSettle();
    expect(find.byKey(_outgoingKey), findsNothing);
    expect(find.text('旧的正确正文'), findsNothing);
    expect(find.byKey(const ValueKey<String>('current-text')), findsOneWidget);
  });

  testWidgets('块高用弹簧逼近，邻段随过渡连续移动而非瞬间跳位', (tester) async {
    await tester.pumpWidget(_motionApp(text: '短句'));
    await tester.pumpAndSettle();
    final double before = _neighborTop(tester);

    const String longText = '这一句在矫正后明显变长，需要多行才能容纳。';
    await tester.pumpWidget(_motionApp(text: longText * 4));
    await tester.pump();

    final double immediate = _neighborTop(tester);
    expect((immediate - before).abs(), lessThan(0.5));

    await tester.pump(const Duration(milliseconds: 16));
    final double early = _neighborTop(tester);
    expect(early, greaterThan(before + 0.5));

    await tester.pump(const Duration(milliseconds: 80));
    final double middle = _neighborTop(tester);
    expect(middle, greaterThan(early + 0.5));

    await tester.pumpAndSettle();
    final double settled = _neighborTop(tester);
    expect(settled, greaterThan(middle + 0.5));
  });

  testWidgets('收缩时邻段也随弹簧连续上移，不等待淡出结束再跳变', (tester) async {
    const String longText = '这一句很长，矫正前占用了多行的高度。';
    await tester.pumpWidget(_motionApp(text: longText * 4));
    await tester.pumpAndSettle();
    final double before = _neighborTop(tester);

    await tester.pumpWidget(
      _motionApp(text: '短句', previousText: longText * 4),
    );
    await tester.pump();
    expect((_neighborTop(tester) - before).abs(), lessThan(0.5));

    await tester.pump(const Duration(milliseconds: 16));
    final double early = _neighborTop(tester);
    expect(early, lessThan(before - 0.5));

    await tester.pump(const Duration(milliseconds: 80));
    final double middle = _neighborTop(tester);
    expect(middle, lessThan(early - 0.5));

    await tester.pumpAndSettle();
    expect(_neighborTop(tester), lessThan(middle - 0.5));
  });

  testWidgets('减少动态效果直接更新，不保留旧文字快照', (tester) async {
    await tester.pumpWidget(_motionApp(text: '旧正文'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _motionApp(text: '新正文', motion: EchoMotion.reduced, animate: false),
    );
    await tester.pump();

    expect(find.byKey(_outgoingKey), findsNothing);
    expect(find.text('旧正文'), findsNothing);
    expect(find.text('新正文'), findsOneWidget);
  });

  testWidgets('隐藏页（TickerMode 关闭）直接更新，不保留中途透明度', (tester) async {
    await tester.pumpWidget(_motionApp(text: '旧正文'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _motionApp(text: '新正文', tickerEnabled: false),
    );
    await tester.pump();

    expect(find.byKey(_outgoingKey), findsNothing);
    expect(find.text('旧正文'), findsNothing);
    expect(find.text('新正文'), findsOneWidget);
  });

  testWidgets('分流边界变化只过渡保留下来的旧文字，不重复绘制移出段', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
        textSegment(id: 'c', text: '丙', startMs: 2000, endMs: 3000),
      ],
    );
    await tester.pumpWidget(_readerApp(controller));
    await tester.pumpAndSettle();
    expect(_plainFlow(tester, 'a'), '甲 乙 丙');

    // b 折叠后独立成流：a 保留下来的文字仍是“甲”，不应把乙/丙再画一遍。
    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(
          id: 'b',
          text: '乙',
          startMs: 1000,
          endMs: 2000,
          folded: true,
        ),
        textSegment(id: 'c', text: '丙', startMs: 2000, endMs: 3000),
      ],
    );
    await tester.pump();

    expect(find.byKey(_outgoingKey), findsNothing);
    expect(_plainFlow(tester, 'a'), '甲');
    expect(_plainFlow(tester, 'b'), '乙');
    expect(_plainFlow(tester, 'c'), '丙');
    await tester.pumpAndSettle();
  });

  testWidgets('可见流矫正后出现旧文字快照，移出段不被重复绘制', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pumpWidget(_readerApp(controller));
    await tester.pumpAndSettle();
    expect(_plainFlow(tester, 'a'), '甲 乙');

    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲，经过矫正'),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pump();

    expect(find.byKey(_outgoingKey), findsOneWidget);
    final RichText outgoing = tester.widget<RichText>(
      find.descendant(
        of: find.byKey(_outgoingKey),
        matching: find.byType(RichText),
      ),
    );
    expect(outgoing.text.toPlainText(), '甲 乙');

    await tester.pumpAndSettle();
    expect(find.byKey(_outgoingKey), findsNothing);
    expect(_plainFlow(tester, 'a'), '甲，经过矫正 乙');
  });

  testWidgets('实时 Partial 连续更新不重复播放过渡', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_readerApp(controller));
    controller.publish(partialText: '实时');
    await tester.pump();

    controller.publish(partialText: '实时识别');
    await tester.pump();
    expect(find.byKey(_outgoingKey), findsNothing);

    controller.publish(partialText: '实时识别结果');
    await tester.pump();
    expect(find.byKey(_outgoingKey), findsNothing);

    final RichText partial = tester.widget<RichText>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('reading-partial-text')),
        matching: find.byType(RichText),
      ),
    );
    expect(partial.text.toPlainText(), '实时识别结果');
  });

  test('旧流只保留仍在新流中的连续前缀', () {
    final List<TranscriptFlow> flows = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: '甲'),
      textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      textSegment(id: 'c', text: '丙', startMs: 2000, endMs: 3000),
    ]);
    final TranscriptFlow flow = flows.single;
    expect(
      flow.textForRetainedPrefix(<String>{'a', 'b', 'c'}),
      '甲 乙 丙',
    );
    expect(flow.textForRetainedPrefix(<String>{'a'}), '甲');
    // 前缀必须连续：跳过 b 不能把 c 拼进来。
    expect(flow.textForRetainedPrefix(<String>{'a', 'c'}), '甲');
    expect(flow.textForRetainedPrefix(<String>{'x'}), isNull);
  });
}
