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

const String _retainedSplitText = '甲';
const String _tailSplitText =
    '乙乙乙乙乙乙乙乙乙乙乙乙乙乙乙 丙丙丙丙丙丙丙丙丙丙丙丙丙丙丙';
const ValueKey<String> _newFlowKey = ValueKey<String>('motion-b');

/// 模拟同一段落在中途分流：旧流（motion-a）包含两段正文，分流后前段保留在
/// 原 flow，后段以新 flow（motion-b）出现，父级为其分配旧布局高度预算。
Widget _splitMotionApp({
  required bool split,
  double? newFlowPreviousHeight,
  double? retainedPreviousHeight,
  EchoMotion motion = EchoMotion.standard,
  bool animate = true,
  bool tickerEnabled = true,
  double width = 220,
}) {
  const TextStyle style = TextStyle(fontSize: 14, height: 1.5);
  const String fullText = '$_retainedSplitText $_tailSplitText';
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
                  text: split ? _retainedSplitText : fullText,
                  style: style,
                  animate: animate,
                  previousHeight: split ? retainedPreviousHeight : null,
                  child: Text(
                    split ? _retainedSplitText : fullText,
                    key: const ValueKey<String>('current-text'),
                    style: style,
                  ),
                ),
              ),
              if (split)
                SizedBox(
                  width: width,
                  child: ReadingFlowMotion(
                    key: _newFlowKey,
                    motion: motion,
                    flowId: 'b',
                    text: _tailSplitText,
                    style: style,
                    animate: animate,
                    previousHeight: newFlowPreviousHeight,
                    child: Text(
                      _tailSplitText,
                      key: const ValueKey<String>('tail-text'),
                      style: style,
                    ),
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

double _flowHeight(WidgetTester tester, Key key) =>
    tester.getSize(find.byKey(key)).height;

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

Widget _narrowReaderApp(FakeReaderController controller, {double width = 240}) {
  return MaterialApp(
    theme: EchoTheme.dark,
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: width,
          child: TranscriptReader(controller: controller, active: true),
        ),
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

  testWidgets('分流产生的新流从旧高预算连续展开，不重复旧正文', (tester) async {
    await tester.pumpWidget(_splitMotionApp(split: false));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _splitMotionApp(split: true, newFlowPreviousHeight: 20),
    );
    // 首帧落在旧布局分配给它的高度预算上，而不是直接跳到自然高度。
    expect(_flowHeight(tester, _newFlowKey), closeTo(20, 0.6));
    expect(
      find.byKey(const ValueKey<String>('reading-flow-outgoing-b')),
      findsNothing,
    );
    expect(find.text('$_retainedSplitText $_tailSplitText'), findsNothing);
    expect(find.text(_tailSplitText), findsOneWidget);

    // 放开预算后开始弹簧，高度连续增长到自然值。
    await tester.pump();
    await tester.pump();
    expect(_flowHeight(tester, _newFlowKey), closeTo(20, 0.6));

    await tester.pump(const Duration(milliseconds: 16));
    final double early = _flowHeight(tester, _newFlowKey);
    expect(early, greaterThan(20.5));

    await tester.pump(const Duration(milliseconds: 80));
    final double middle = _flowHeight(tester, _newFlowKey);
    expect(middle, greaterThan(early + 0.5));

    await tester.pumpAndSettle();
    final double settled = _flowHeight(tester, _newFlowKey);
    expect(settled, greaterThan(middle + 0.5));
    // 过渡全程只画新流自己的正文，旧整段文字不会被重复绘制。
    expect(find.text('$_retainedSplitText $_tailSplitText'), findsNothing);
    expect(find.text(_tailSplitText), findsOneWidget);
  });

  testWidgets('同行拆出的新流允许 0 高度预算并展开', (tester) async {
    await tester.pumpWidget(_splitMotionApp(split: false));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _splitMotionApp(split: true, newFlowPreviousHeight: 0),
    );
    expect(_flowHeight(tester, _newFlowKey), 0);
    expect(find.text(_tailSplitText), findsOneWidget);

    await tester.pump();
    await tester.pump();
    expect(_flowHeight(tester, _newFlowKey), 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(_flowHeight(tester, _newFlowKey), greaterThan(0.5));
    await tester.pumpAndSettle();
    expect(_flowHeight(tester, _newFlowKey), greaterThan(20));
  });

  testWidgets('保留流按旧高减去新流预算重启折叠，初帧邻段不跳位', (tester) async {
    await tester.pumpWidget(_splitMotionApp(split: false));
    await tester.pumpAndSettle();
    final double oldHeight = _flowHeight(
      tester,
      const ValueKey<String>('motion-a'),
    );
    final double oldNeighborTop = _neighborTop(tester);
    const double newBudget = 20;

    await tester.pumpWidget(
      _splitMotionApp(
        split: true,
        newFlowPreviousHeight: newBudget,
        retainedPreviousHeight: oldHeight - newBudget,
      ),
    );

    expect(oldHeight, greaterThan(newBudget));
    expect(
      _flowHeight(tester, const ValueKey<String>('motion-a')),
      closeTo(oldHeight - newBudget, 0.6),
    );
    expect(_flowHeight(tester, _newFlowKey), closeTo(newBudget, 0.6));
    // 旧高 = 保留流预算 + 新流预算，初帧总高不变，邻段不瞬移。
    expect(_neighborTop(tester), closeTo(oldNeighborTop, 0.6));

    await tester.pumpAndSettle();
    expect(
      _flowHeight(tester, const ValueKey<String>('motion-a')),
      lessThan(oldHeight - newBudget),
    );
  });

  testWidgets('减少动态效果或隐藏页时新流直接落位', (tester) async {
    await tester.pumpWidget(
      _splitMotionApp(
        split: true,
        newFlowPreviousHeight: 20,
        motion: EchoMotion.reduced,
        animate: false,
      ),
    );
    final double reduced = _flowHeight(tester, _newFlowKey);
    expect(reduced, greaterThan(20.5));
    await tester.pump(const Duration(milliseconds: 16));
    expect(_flowHeight(tester, _newFlowKey), closeTo(reduced, 0.01));

    await tester.pumpWidget(_splitMotionApp(split: false, tickerEnabled: false));
    await tester.pump();
    await tester.pumpWidget(
      _splitMotionApp(
        split: true,
        newFlowPreviousHeight: 20,
        tickerEnabled: false,
      ),
    );
    final double hidden = _flowHeight(tester, _newFlowKey);
    expect(hidden, greaterThan(20.5));
    await tester.pump(const Duration(milliseconds: 16));
    expect(_flowHeight(tester, _newFlowKey), closeTo(hidden, 0.01));
  });

  testWidgets('reader 中途拆流：新流从旧布局预算连续变到自然高度且不重复旧文字',
      (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final String headText = '甲' * 30;
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: headText),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pumpWidget(_narrowReaderApp(controller));
    await tester.pumpAndSettle();
    expect(_plainFlow(tester, 'a'), '$headText 乙');
    final double oldOuter = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-a')))
        .height;

    // 在第 2 段处折出独立新流：b 原来与 a 同行，旧布局给它的高度很小。
    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: headText),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000, folded: true),
      ],
    );
    await tester.pump();

    final double seededA = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-a')))
        .height;
    final double seededB = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-b')))
        .height;
    expect(seededB, lessThan(20)); // 按旧同行预算起步，而非直接自然高度
    expect(seededA + seededB, closeTo(oldOuter, 1.5)); // 初帧总高不跳位
    expect(_plainFlow(tester, 'a'), headText); // 不重复画移出的旧文字
    expect(_plainFlow(tester, 'b'), '乙');

    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final double early = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-b')))
        .height;
    expect(early, greaterThan(seededB + 0.5));

    await tester.pump(const Duration(milliseconds: 80));
    final double middle = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-b')))
        .height;
    expect(middle, greaterThan(early + 0.5));

    await tester.pumpAndSettle();
    final double settled = tester
        .getSize(find.byKey(const ValueKey<String>('reading-flow-b')))
        .height;
    expect(settled, greaterThan(middle + 0.5));
    expect(_plainFlow(tester, 'b'), '乙');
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
