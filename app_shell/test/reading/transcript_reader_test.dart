/// 连续排版、字素渐显与折叠手势的阅读区测试。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/reading/transcript_reader.dart';
import 'package:echofold_app/ui/theme/echo_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

Widget _app(
  FakeReaderController controller, {
  bool active = true,
  double textScale = 1,
  bool reduceMotion = false,
  bool tickerEnabled = true,
}) {
  return MaterialApp(
    theme: EchoTheme.dark,
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
        disableAnimations: reduceMotion,
      ),
      child: child ?? const SizedBox.shrink(),
    ),
    home: TickerMode(
      enabled: tickerEnabled,
      child: Scaffold(body: TranscriptReader(controller: controller, active: active)),
    ),
  );
}

RichText _flowText(WidgetTester tester, String flowId) {
  final Finder text = find.byKey(ValueKey<String>('reading-flow-text-$flowId'));
  expect(text, findsOneWidget);
  return tester.widget<RichText>(
    find.descendant(of: text, matching: find.byType(RichText)),
  );
}

/// 已显示（非透明）的文字。
String _shown(RichText rich) {
  final StringBuffer buffer = StringBuffer();
  rich.text.visitChildren((InlineSpan span) {
    if (span is TextSpan && span.text != null) {
      final Color? color = span.style?.color;
      if (color == null || color.a > 0) {
        buffer.write(span.text);
      }
    }
    return true;
  });
  return buffer.toString();
}

String _plain(RichText rich) => rich.text.toPlainText();

/// 单击要等双击窗口结束后才提交；测试必须推进超过 kDoubleTapTimeout。
Future<void> _singleTap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
}

Future<void> _doubleTap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 80));
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('相邻 FINAL 直接拼接并逐字素渐显', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller));
    controller.publish(segments: <SegmentView>[
      textSegment(id: 'a', text: 'SQLite数据'),
      textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
    ]);
    await tester.pump();

    const String full = 'SQLite数据库';
    // 同一流直接拼接，不补空格，也不按 FINAL 断行。
    expect(_plain(_flowText(tester, 'a')), full);
    expect(find.byKey(const ValueKey<String>('reading-flow-a')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('reading-flow-b')), findsNothing);
    final String first = _shown(_flowText(tester, 'a'));
    expect(full.startsWith(first), isTrue);
    expect(first.length, lessThan(full.length));

    // 逐帧只显示严格前缀，未显示字素仍占最终几何位置。
    for (int frame = 0; frame < 6; frame++) {
      await tester.pump(const Duration(milliseconds: 24));
      final String shown = _shown(_flowText(tester, 'a'));
      expect(full.startsWith(shown), isTrue);
      expect(shown.length, lessThan(full.length));
      expect(_plain(_flowText(tester, 'a')), full);
    }
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(_shown(_flowText(tester, 'a')), full);
  });

  testWidgets('点击按命中文字偏移选择段', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: 'SQLite数据'),
      'b': FakeLayer(l1: '库'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[
      layers['a']!.view('a'),
      layers['b']!.view('b'),
    ]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'SQLite数据库');
    final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('reading-flow-text-a')),
        matching: find.byType(RichText),
      ),
    );
    final Offset target = paragraph.localToGlobal(
      paragraph.getOffsetForCaret(
        const TextPosition(offset: 8),
        Rect.zero,
      ),
    );
    await tester.tapAt(target + const Offset(2, 4));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(controller.expanded, <String>['b']);
  });

  testWidgets('未恢复 GAP 独占居中行，已恢复 GAP 用新文字', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[
      textSegment(id: 'a', text: '前一句'),
      gapSegment(id: 'gap'),
      textSegment(id: 'b', text: '后一句', startMs: 4000, endMs: 5000),
    ]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    expect(find.byKey(const ValueKey<String>('reading-gap-block-gap')), findsOneWidget);
    final Text gapText =
        tester.widget<Text>(find.byKey(const ValueKey<String>('reading-gap-gap')));
    expect(gapText.data, '...');
    expect(gapText.textAlign, TextAlign.center);
    expect(_plain(_flowText(tester, 'a')), '前一句');
    expect(_plain(_flowText(tester, 'b')), '后一句');

    controller.publish(segments: <SegmentView>[
      textSegment(id: 'a', text: '前一句'),
      gapSegment(id: 'gap', text: '恢复的一句'),
      textSegment(id: 'b', text: '后一句', startMs: 4000, endMs: 5000),
    ]);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('reading-gap-gap')), findsNothing);
    expect(_plain(_flowText(tester, 'gap')), '恢复的一句');
  });

  testWidgets('说话人身份变化处断流', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[
      textSegment(id: 'a', text: '甲说'),
      textSegment(
        id: 'b',
        text: '乙说',
        startMs: 1000,
        endMs: 2000,
        speakerIds: const <String>['speaker-2'],
        speakerLabels: const <String>['讲者乙'],
      ),
    ]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), '甲说');
    expect(_plain(_flowText(tester, 'b')), '乙说');
  });

  testWidgets('本地动作路径保留改名、归属、证据与重识别', (tester) async {
    final controller = FakeLocalController();
    addTearDown(controller.dispose);
    controller.segments = <SegmentView>[textSegment(id: 'a', text: '原始文字')];
    controller.publish(sessionId: 's', segments: controller.segments);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(find.text('原始文字'), findsOneWidget);
    expect(find.text('混合音频 · 无逐词归属'), findsNothing);

    await tester.tap(find.widgetWithText(ActionChip, 'speaker-1'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '讲者甲');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(controller.renames, <(String, String)>[('speaker-1', '讲者甲')]);

    await tester.tap(find.byTooltip('纠正说话人'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重叠'));
    await tester.pumpAndSettle();
    expect(controller.assignments, <(String, String?)>[('a', '__OVERLAP__')]);

    await tester.longPress(find.text('原始文字'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('segment-menu-local-evidence')));
    await tester.pumpAndSettle();
    expect(find.text('原始 L0（不可变）'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('单击逐层、双击解除锁回最短档、长按与滚动不触发单击', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(
        l1: 'L1全文',
        l2: 'L2要点',
        l3: 'L3摘要',
        layer: SemanticLayer.l3,
        manualExpanded: true,
      ),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[layers['a']!.view('a')]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'L3摘要');

    await _singleTap(tester, find.text('L3摘要'));
    expect(_plain(_flowText(tester, 'a')), 'L2要点');
    await _singleTap(tester, find.text('L2要点'));
    expect(_plain(_flowText(tester, 'a')), 'L1全文');
    expect(controller.expanded, <String>['a', 'a']);

    // 已最详细：仍交给控制器判断，界面保持 L1。
    await _singleTap(tester, find.text('L1全文'));
    expect(_plain(_flowText(tester, 'a')), 'L1全文');
    expect(controller.expanded.length, 3);

    // 双击：先解除锁，再回有效最短档；只提交一个语义操作。
    await _doubleTap(tester, find.text('L1全文'));
    expect(controller.expanded.length, 3);
    expect(controller.locks, <String>['a']);
    expect(controller.collapsed, <String>['a']);
    expect(_plain(_flowText(tester, 'a')), 'L3摘要');

    // 长按打开菜单，不触发单击。
    await tester.longPress(find.text('L3摘要'));
    await tester.pumpAndSettle();
    expect(find.text('编辑文字'), findsOneWidget);
    expect(controller.expanded.length, 3);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    // 应用路径也保留原始证据入口。
    await tester.longPress(find.text('L3摘要'));
    await tester.pumpAndSettle();
    final Finder evidence = find.byKey(const ValueKey<String>('segment-menu-evidence'));
    await tester.ensureVisible(evidence);
    await tester.pumpAndSettle();
    await tester.tap(evidence);
    await tester.pumpAndSettle();
    expect(find.text('原始 L0（不可变）'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(controller.expanded.length, 3);

    // 滚动不误发单击。
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-a')),
      const Offset(0, -60),
    );
    await tester.pumpAndSettle();
    expect(controller.expanded.length, 3);
  });

  testWidgets('手动展开随状态重建保留，换会话重置渐显与内容', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(
        l1: 'L1全文',
        l2: 'L2要点',
        l3: 'L3摘要',
        layer: SemanticLayer.l2,
        manualExpanded: true,
      ),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[layers['a']!.view('a')]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'L2要点');

    // 重建：手动展开来自状态，不在阅读区里缓存。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'L2要点');

    controller.publish(sessionId: 't', segments: <SegmentView>[
      textSegment(id: 'x', text: '新会话的完整一句话'),
    ]);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('reading-flow-a')), findsNothing);
    expect(_plain(_flowText(tester, 'x')), '新会话的完整一句话');
    expect(_shown(_flowText(tester, 'x')), '新会话的完整一句话');
  });

  testWidgets('离开页面后不补播，隐藏期间内容立即完整', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller));
    controller.publish(segments: <SegmentView>[textSegment(id: 'a', text: 'SQLite数据')]);
    await tester.pump();

    await tester.pumpWidget(_app(controller, active: false));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据');

    controller.publish(segments: <SegmentView>[
      textSegment(id: 'a', text: 'SQLite数据'),
      textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
    ]);
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库');

    await tester.pumpWidget(_app(controller));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库');
    await tester.pump(const Duration(milliseconds: 24));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库');
  });

  testWidgets('减少动态效果直接完整', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    controller.publish(segments: <SegmentView>[
      textSegment(id: 'a', text: '直接完整的一句话'),
    ]);
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), '直接完整的一句话');
  });

  testWidgets('Partial 到 FINAL 从共同前缀接续，不重复显示', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller));
    controller.publish(partialText: 'SQLite数据');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final Finder partial =
        find.byKey(const ValueKey<String>('reading-partial-text'));
    expect(partial, findsOneWidget);
    final RichText partialRich = tester.widget<RichText>(
      find.descendant(of: partial, matching: find.byType(RichText)),
    );
    expect(_shown(partialRich), 'SQLite数据');

    controller.publish(
      partialText: null,
      segments: <SegmentView>[textSegment(id: 'a', text: 'SQLite数据库索引')],
    );
    await tester.pump();
    expect(_plain(_flowText(tester, 'a')), 'SQLite数据库索引');
    // 已显示的 Partial 前缀直接成为 FINAL 的前缀，只有新增字素需要渐显。
    final String afterFinal = _shown(_flowText(tester, 'a'));
    expect(afterFinal.startsWith('SQLite数据'), isTrue);
    expect(afterFinal.length, lessThan('SQLite数据库索引'.length));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库索引');

    // 迟到身份重排只改归属，不重播文字。
    controller.publish(segments: <SegmentView>[
      textSegment(
        id: 'a',
        text: 'SQLite数据库索引',
        speakerIds: const <String>['speaker-9'],
        speakerLabels: const <String>['迟到讲者'],
      ),
    ]);
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库索引');
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库索引');
  });

  testWidgets('隐藏页（TickerMode 关闭）内容立即完整', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller, tickerEnabled: false));
    controller.publish(segments: <SegmentView>[textSegment(id: 'a', text: 'SQLite数据')]);
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据');
  });

  testWidgets('自由阅读时上方文字变长由锚点补偿', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final String tail = '后面的长正文' * 400;
    controller.publish(sessionId: 's', segments: <SegmentView>[
      textSegment(id: 'a', text: '甲'),
      textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      textSegment(id: 'c', text: tail, startMs: 2000, endMs: 3000),
    ]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-a')),
      const Offset(0, -60),
    );
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.freeReading);

    Offset caretAt(int offset) {
      final RenderParagraph paragraph = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('reading-flow-text-a'),
            skipOffstage: false,
          ),
          matching: find.byType(RichText, skipOffstage: false),
          skipOffstage: false,
        ),
      );
      return paragraph.localToGlobal(
        paragraph.getOffsetForCaret(TextPosition(offset: offset), Rect.zero),
      );
    }

    // '甲' + '乙' 之后就是 c 的起点。
    final double before = caretAt(2).dy;

    controller.publish(segments: <SegmentView>[
      textSegment(id: 'a', text: '甲' * 200),
      textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
      textSegment(id: 'c', text: tail, startMs: 2000, endMs: 3000),
    ]);
    await tester.pumpAndSettle();
    // 上方文字变长后，可见的 c 行仍停在原位置。
    expect((caretAt(201).dy - before).abs(), lessThan(1.0));
  });

  testWidgets('自由阅读时背景追加不抢阅读位置', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final List<SegmentView> segments = <SegmentView>[
      for (int i = 0; i < 6; i++)
        textSegment(
          id: 's$i',
          text: '第$i句足够长的文字用来产生滚动。',
          startMs: i * 1000,
          endMs: (i + 1) * 1000,
        ),
    ];
    controller.publish(sessionId: 's', segments: segments);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-s0')),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.freeReading);

    final Finder block = find.byKey(const ValueKey<String>('reading-flow-s0'));
    final Offset before = tester.getTopLeft(block);
    controller.publish(segments: <SegmentView>[
      ...segments,
      textSegment(id: 't', text: '背景追加的一句', startMs: 9000, endMs: 10000),
    ]);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(block), before);
    // 屏外追加不排队渐显。
    final RichText rich = _flowText(tester, 's0');
    expect(_shown(rich), _plain(rich));
    expect(_plain(rich).endsWith('背景追加的一句'), isTrue);
  });

  for (final double scale in <double>[1.3, 2.0]) {
    testWidgets('窄宽度与 $scale 倍文字不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = FakeReaderController();
      addTearDown(controller.dispose);
      controller.publish(sessionId: 's', segments: <SegmentView>[
        textSegment(id: 'a', text: '很长的一段连续文字，用来验证窄屏与大字号下不会溢出。'),
        gapSegment(id: 'g'),
      ]);
      await tester.pumpWidget(_app(controller, reduceMotion: true, textScale: scale));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('很长的一段连续文字'), findsOneWidget);
    });
  }

  testWidgets('语义主段只有一个可点击动作', (tester) async {
    final SemanticsHandle handle = tester.ensureSemantics();
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: 'SQLite数据'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: <SegmentView>[layers['a']!.view('a')]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(find.bySemanticsLabel('SQLite数据'), findsOneWidget);
    expect(controller.expanded, isEmpty);
    await _singleTap(tester, find.bySemanticsLabel('SQLite数据'));
    expect(controller.expanded, <String>['a']);
    handle.dispose();
  });
}