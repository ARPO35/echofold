/// 连续排版、段背景、胶囊、多选与播放光标的阅读区测试。
library;

import 'dart:ui' as ui;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/reading/transcript_flow.dart';
import 'package:echofold_app/ui/reading/transcript_reader.dart';
import 'package:echofold_app/ui/theme/echo_theme.dart';
import 'package:flutter/gestures.dart';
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
  int? playbackPositionMs,
  ValueChanged<SegmentView>? onPlaySegment,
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
      child: Scaffold(
        body: TranscriptReader(
          controller: controller,
          active: active,
          playbackPositionMs: playbackPositionMs,
          onPlaySegment: onPlaySegment,
        ),
      ),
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

RenderParagraph _paragraph(WidgetTester tester, String flowId) {
  return tester.renderObject<RenderParagraph>(
    find.descendant(
      of: find.byKey(ValueKey<String>('reading-flow-text-$flowId')),
      matching: find.byType(RichText),
    ),
  );
}

SegmentBackgroundPainter _painter(WidgetTester tester, String flowId) {
  final CustomPaint paint = tester.widget<CustomPaint>(
    find.byKey(ValueKey<String>('reading-flow-bg-$flowId')),
  );
  return paint.painter! as SegmentBackgroundPainter;
}

Set<String> _selected(WidgetTester tester, String flowId) =>
    _painter(tester, flowId).selected;

/// 某段文字起点在该段中心处的全局坐标。
Offset _segmentCenter(WidgetTester tester, String flowId, int textOffset) {
  final RenderParagraph paragraph = _paragraph(tester, flowId);
  final List<TextBox> boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: textOffset, extentOffset: textOffset + 1),
  );
  return paragraph.localToGlobal(boxes.first.toRect().center);
}

Future<void> _tapSegment(
  WidgetTester tester,
  String flowId,
  int textOffset,
) async {
  await tester.tapAt(_segmentCenter(tester, flowId, textOffset));
  await tester.pump();
  await tester.pumpAndSettle();
}

/// 长按后拖动；[step] 为拖动过程中的中间采样。
Future<void> _longPressDrag(
  WidgetTester tester, {
  required Offset from,
  required Offset to,
  Offset? backTo,
}) async {
  final TestGesture gesture = await tester.startGesture(from);
  await tester.pump(const Duration(milliseconds: 600));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 32));
  if (backTo != null) {
    await gesture.moveTo(backTo);
    await tester.pump(const Duration(milliseconds: 32));
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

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

/// 把路径光栅化到透明画布，供逐像素检查连续性与收边。
Future<ui.Image> _rasterize(Path path, Size size, Color color) async {
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final Canvas canvas = Canvas(recorder);
  canvas.drawPath(path, Paint()..color = color);
  final ui.Picture picture = recorder.endRecording();
  return picture.toImage(size.width.ceil(), size.height.ceil());
}

Future<int> _alphaAt(ui.Image image, int x, int y) async {
  final data = await image.toByteData(
    format: ui.ImageByteFormat.rawRgba,
  );
  if (data == null) {
    return 0;
  }
  return data.getUint8((y * image.width + x) * 4 + 3);
}

/// 段文字在段落本地坐标里的首个盒体中心。
Offset _boxCenter(RenderParagraph paragraph, int start, int length) {
  final List<TextBox> boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: start, extentOffset: start + length),
  );
  return boxes.first.toRect().center;
}

List<SegmentView> _letters() => <SegmentView>[
  for (int index = 0; index < 12; index++)
    textSegment(
      id: 's$index',
      text: String.fromCharCode(97 + index),
      ordinal: index,
      startMs: index * 1000,
      endMs: (index + 1) * 1000,
    ),
];

void main() {
  testWidgets('相邻 FINAL 直接拼接并立即完整显示', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller));
    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: 'SQLite数据'),
        textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pump();

    const String full = 'SQLite数据 库';
    expect(_plain(_flowText(tester, 'a')), full);
    expect(
      find.byKey(const ValueKey<String>('reading-flow-a')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey<String>('reading-flow-b')), findsNothing);
    expect(_shown(_flowText(tester, 'a')), full);
    await tester.pumpAndSettle();
    expect(_shown(_flowText(tester, 'a')), full);
  });

  testWidgets('失败改用主题背景与语义提示，不再插入感叹号符号', (tester) async {
    final SemanticsHandle handle = tester.ensureSemantics();
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲', processingFailed: true),
        textSegment(
          id: 'b',
          text: '乙',
          startMs: 1000,
          endMs: 2000,
          rerecognitionFailure: const AppFailure(code: 'asr', message: '失败'),
        ),
        textSegment(
          id: 'c',
          text: '丙',
          startMs: 2000,
          endMs: 3000,
          rerecognizing: true,
        ),
      ],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    final RichText rich = _flowText(tester, 'a');
    expect(_plain(rich), '甲 乙 丙');
    expect(_plain(rich).contains('⚠'), isFalse);
    expect(_plain(rich).contains('⟳'), isFalse);

    final SegmentBackgroundPainter painter = _painter(tester, 'a');
    expect(painter.flow.failures['a'], 0);
    expect(painter.flow.failures['b'], 1);
    expect(painter.flow.failures['c'], 2);
    final ColorScheme scheme = EchoTheme.dark.colorScheme;
    expect(painter.errorColor, scheme.error);
    expect(painter.warningColor, scheme.tertiary);
    expect(painter.progressColor, scheme.secondaryContainer);

    expect(find.bySemanticsLabel(RegExp('处理失败')), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('reading-rerecognition-failure-b')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('segment-retry-processing-a')),
      findsNothing,
    );
    expect(find.byType(LinearProgressIndicator), findsNothing);
    handle.dispose();
  });

  testWidgets('单击按命中段高亮并弹出胶囊，不再逐层展开', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: 'SQLite数据'),
      'b': FakeLayer(l1: '库'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a'), layers['b']!.view('b')],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'SQLite数据 库');

    await _tapSegment(tester, 'a', 0);
    expect(_selected(tester, 'a'), <String>{'a'});
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsOneWidget,
    );
    expect(controller.expanded, isEmpty);

    // 命中后一段的首字符。
    await _tapSegment(tester, 'a', 'SQLite数据'.length + 1);
    expect(_selected(tester, 'a'), <String>{'b'});
    expect(controller.expanded, isEmpty);
  });

  testWidgets('胶囊播放回传段源时间，更多抽屉只列其他功能', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: '第一段'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(
          id: 'a',
          text: '第一段',
          startMs: 4000,
          endMs: 5000,
          l1Text: '第一段',
        ),
      ],
    );
    final List<int> playedStarts = <int>[];
    await tester.pumpWidget(
      _app(
        controller,
        reduceMotion: true,
        onPlaySegment: (SegmentView segment) =>
            playedStarts.add(segment.segment.capturedStartMs),
      ),
    );
    await _tapSegment(tester, 'a', 0);
    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-play')),
    );
    await tester.pump();
    expect(playedStarts, <int>[4000]);
    expect(controller.played, isEmpty);

    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-more')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('segment-menu-edit')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('segment-menu-play')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('segment-menu-copy')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('segment-menu-rerecognize')),
      findsOneWidget,
    );
    // L0 的可见文字就是证据，原始证据入口没有意义。
    expect(
      find.byKey(const ValueKey<String>('segment-menu-evidence')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('segment-menu-header')),
      findsOneWidget,
    );
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
  });

  testWidgets('处理失败段在更多里提供重试处理，常用胶囊不重复', (tester) async {
    final controller = FakeAppController(<String, FakeLayer>{});
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '失败段', processingFailed: true),
      ],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await _tapSegment(tester, 'a', 0);
    expect(
      find.byKey(const ValueKey<String>('segment-menu-retry-processing')),
      findsNothing,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-more')),
    );
    await tester.pumpAndSettle();
    final Finder retry = find.byKey(
      const ValueKey<String>('segment-menu-retry-processing'),
    );
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(controller.retried, <String>['a']);
  });

  testWidgets('更多抽屉仍可展开与收起折叠段', (tester) async {
    final controller = FakeAppController(<String, FakeLayer>{});
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(
          id: 'a',
          text: '折叠文字',
          layer: SemanticLayer.l2,
          folded: true,
        ),
      ],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await _tapSegment(tester, 'a', 0);
    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-more')),
    );
    await tester.pumpAndSettle();
    final Finder expand = find.byKey(
      const ValueKey<String>('segment-menu-expand'),
    );
    expect(expand, findsOneWidget);
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(controller.expanded, <String>['a']);
  });

  testWidgets('长按进入多选，区间按目标状态 set 而非逐项翻转（111100001111）', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: _letters());
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    // 初始选中 a-d 与 i-l：1 1 1 1 0 0 0 0 1 1 1 1。
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 0),
      to: _segmentCenter(tester, 's0', 6),
    );
    expect(_selected(tester, 's0'), <String>{'s0', 's1', 's2', 's3'});
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 16),
      to: _segmentCenter(tester, 's0', 22),
    );
    expect(_selected(tester, 's0'), <String>{
      's0',
      's1',
      's2',
      's3',
      's8',
      's9',
      's10',
      's11',
    });

    // 命中 anchor 为已选中的 a，目标为“取消”；整段区间必须是相同状态。
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 0),
      to: _segmentCenter(tester, 's0', 22),
    );
    expect(_selected(tester, 's0'), isEmpty);

    // 重新构造 111100001111，再长按未选中的 e，目标为“选中”；
    // 区间内已选中的 i-l 不翻转，最终必须全部为选中。
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 0),
      to: _segmentCenter(tester, 's0', 6),
    );
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 16),
      to: _segmentCenter(tester, 's0', 22),
    );
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 8),
      to: _segmentCenter(tester, 's0', 22),
    );
    expect(_selected(tester, 's0').length, 12);
  });

  testWidgets('长按拖回时按手势快照还原离开区间的项', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: _letters());
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 0),
      to: _segmentCenter(tester, 's0', 6),
    );
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 16),
      to: _segmentCenter(tester, 's0', 22),
    );

    // 长按 e 拖到 h 再缩回 f：g、h 应回到手势开始时的未选中。
    await _longPressDrag(
      tester,
      from: _segmentCenter(tester, 's0', 8),
      to: _segmentCenter(tester, 's0', 14),
      backTo: _segmentCenter(tester, 's0', 10),
    );
    final Set<String> selected = _selected(tester, 's0');
    expect(selected.contains('s4'), isTrue);
    expect(selected.contains('s5'), isTrue);
    expect(selected.contains('s6'), isFalse);
    expect(selected.contains('s7'), isFalse);
    expect(selected.contains('s0'), isTrue);
    expect(selected.contains('s11'), isTrue);
  });

  testWidgets('长按抬手留在多选，单击 toggle，清空后胶囊消失', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: _letters());
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    final TestGesture gesture = await tester.startGesture(
      _segmentCenter(tester, 's0', 0),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_selected(tester, 's0'), <String>{'s0'});
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsOneWidget,
    );

    await _tapSegment(tester, 's0', 2);
    expect(_selected(tester, 's0'), <String>{'s0', 's1'});
    await _tapSegment(tester, 's0', 0);
    expect(_selected(tester, 's0'), <String>{'s1'});
    await _tapSegment(tester, 's0', 2);
    expect(_selected(tester, 's0'), isEmpty);
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsNothing,
    );
  });

  testWidgets('手指按下与鼠标悬停即时显示背景且不影响竖滑', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final List<SegmentView> segments = <SegmentView>[
      for (int index = 0; index < 8; index++)
        textSegment(
          id: 's$index',
          text: '第$index句足够长的文字用来产生滚动。',
          startMs: index * 1000,
          endMs: (index + 1) * 1000,
        ),
    ];
    controller.publish(sessionId: 's', segments: segments);
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    final TestGesture touch = await tester.startGesture(
      _segmentCenter(tester, 's0', 0),
    );
    await tester.pump();
    expect(_painter(tester, 's0').pressedId, 's0');
    await touch.up();
    await tester.pumpAndSettle();
    expect(_painter(tester, 's0').pressedId, isNull);
    // 按下/抬起是点击：选中一段并显示胶囊。
    expect(_selected(tester, 's0'), <String>{'s0'});

    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();

    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(_segmentCenter(tester, 's0', 0));
    await tester.pump();
    expect(_painter(tester, 's0').hoveredId, 's0');
    await mouse.moveTo(const Offset(4, 4));
    await tester.pump();
    expect(_painter(tester, 's0').hoveredId, isNull);

    // 正常竖滑不被段手势截断。
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-s0')),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.freeReading);
  });

  testWidgets('空白行尾不产生即时背景，移出与取消不残留', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '短句'),
        textSegment(id: 'b', text: '另一句', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    final RenderParagraph paragraph = _paragraph(tester, 'a');
    final Rect line = paragraph
        .getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: 1),
        )
        .first
        .toRect();
    final Offset blank = paragraph.localToGlobal(
      Offset(paragraph.size.width - 8, line.center.dy),
    );

    // 行尾空白没有字形盒：按下/抬手不应完成选中或留下反馈。
    await tester.tapAt(blank);
    await tester.pumpAndSettle();
    expect(_selected(tester, 'a'), isEmpty);
    expect(_painter(tester, 'a').pressedId, isNull);

    final TestGesture mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(blank);
    await tester.pump();
    expect(_painter(tester, 'a').hoveredId, isNull);

    await mouse.moveTo(_segmentCenter(tester, 'a', 0));
    await tester.pump();
    expect(_painter(tester, 'a').hoveredId, 'a');
    await mouse.moveTo(blank);
    await tester.pump();
    expect(_painter(tester, 'a').hoveredId, isNull);

    // 内容变化时旧悬停盒体失效，不能在新文字上留下残影。
    await mouse.moveTo(_segmentCenter(tester, 'a', 0));
    await tester.pump();
    expect(_painter(tester, 'a').hoveredId, 'a');
    controller.publish(
      segments: <SegmentView>[textSegment(id: 'c', text: '新句')],
    );
    await tester.pump();
    expect(_painter(tester, 'c').hoveredId, isNull);

    // 手指取消与长按抬手都必须清掉按下态。
    final TestGesture touch = await tester.startGesture(
      _segmentCenter(tester, 'c', 0),
    );
    await tester.pump();
    expect(_painter(tester, 'c').pressedId, 'c');
    await touch.cancel();
    await tester.pumpAndSettle();
    expect(_painter(tester, 'c').pressedId, isNull);

    final TestGesture hold = await tester.startGesture(
      _segmentCenter(tester, 'c', 0),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(_painter(tester, 'c').pressedId, 'c');
    await hold.up();
    await tester.pumpAndSettle();
    expect(_painter(tester, 'c').pressedId, isNull);
  });

  testWidgets('窄屏选段胶囊固定在底部，回底上移且 X 完整退出', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await _tapSegment(tester, 'a', 0);

    final Finder capsule = find.byKey(
      const ValueKey<String>('reading-selection-capsule'),
    );
    final Finder back = find.byKey(
      const ValueKey<String>('reading-back-to-latest'),
    );
    expect(capsule, findsOneWidget);
    expect(back, findsOneWidget);
    final Rect capsuleRect = tester.getRect(capsule);
    final Rect backRect = tester.getRect(back);
    expect(capsuleRect.bottom, closeTo(640 - 12, 0.5));
    expect(
      (backRect.bottom - (capsuleRect.top - 8)).abs(),
      lessThan(0.6),
    );

    final Finder close = find.byKey(
      const ValueKey<String>('reading-capsule-close'),
    );
    expect(close, findsOneWidget);
    expect(
      tester.getCenter(close).dx,
      greaterThan(
        tester.getCenter(
          find.byKey(const ValueKey<String>('reading-capsule-more')),
        ).dx,
      ),
    );

    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(capsule, findsNothing);
    expect(_selected(tester, 'a'), isEmpty);
    expect(back, findsOneWidget);
    expect(tester.getRect(back).bottom, closeTo(640 - 12, 0.5));
  });

  testWidgets('滚动不误发单击', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final List<SegmentView> segments = <SegmentView>[
      for (int index = 0; index < 8; index++)
        textSegment(
          id: 's$index',
          text: '第$index句足够长的文字用来产生滚动。',
          startMs: index * 1000,
          endMs: (index + 1) * 1000,
        ),
    ];
    controller.publish(sessionId: 's', segments: segments);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-s0')),
      const Offset(0, -160),
    );
    await tester.pumpAndSettle();
    expect(_selected(tester, 's0'), isEmpty);
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsNothing,
    );
  });

  testWidgets('空内容始终跟随且不出现回到最新', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    await tester.dragFrom(const Offset(400, 300), const Offset(0, -160));
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.followBottom);
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsNothing,
    );

    controller.publish(mode: ReadingMode.freeReading);
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.followBottom);
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsNothing,
    );

    // 有内容时可自由阅读并出现回到最新；由有变空后立即回到底部跟随。
    controller.publish(
      segments: <SegmentView>[textSegment(id: 'a', text: '有一句内容')],
    );
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const ValueKey<String>('reading-flow-a')),
      const Offset(0, -60),
    );
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.freeReading);
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsOneWidget,
    );

    controller.publish(segments: const <SegmentView>[]);
    await tester.pumpAndSettle();
    expect(controller.transcript.mode, ReadingMode.followBottom);
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsNothing,
    );
  });

  testWidgets('播放位置按可见段区间整段命中，不再显示可拖动竖线', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: 'AAAAA', startMs: 0, endMs: 1000),
        textSegment(id: 'b', text: 'BBBBB', startMs: 1000, endMs: 2000),
      ],
    );
    int? position = 250;
    Widget buildReader() => _app(
      controller,
      reduceMotion: true,
      playbackPositionMs: position,
    );

    await tester.pumpWidget(buildReader());
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('reading-playback-cursor')),
      findsNothing,
    );
    expect(_painter(tester, 'a').playbackId, 'a');

    // 同段内位置前进不改变命中段（ID 不变即不重算/重绘）。
    position = 999;
    await tester.pumpWidget(buildReader());
    expect(_painter(tester, 'a').playbackId, 'a');

    // 区间左闭右开：1000 命中下一段，2000 已越界。
    position = 1000;
    await tester.pumpWidget(buildReader());
    expect(_painter(tester, 'a').playbackId, 'b');
    position = 1999;
    await tester.pumpWidget(buildReader());
    expect(_painter(tester, 'a').playbackId, 'b');
    position = 2000;
    await tester.pumpWidget(buildReader());
    expect(_painter(tester, 'a').playbackId, isNull);
    position = null;
    await tester.pumpWidget(buildReader());
    expect(_painter(tester, 'a').playbackId, isNull);
  });

  testWidgets('区间索引按采音时间命中播放段（含乱序输入）', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    // 故意乱序：索引必须按 capturedStartMs 排序后二分，仍按区间命中。
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'late', text: 'CCCC', startMs: 2000, endMs: 3000),
        textSegment(id: 'early', text: 'AAAA', startMs: 0, endMs: 1000),
        textSegment(id: 'middle', text: 'BBBB', startMs: 1000, endMs: 2000),
      ],
    );
    int? position = 500;
    Widget buildReader() => _app(
      controller,
      reduceMotion: true,
      playbackPositionMs: position,
    );

    Future<String?> hitAt(int? ms) async {
      position = ms;
      await tester.pumpWidget(buildReader());
      // 只读第一个流（始终在视口内）的 painter：它持有全局播放命中段 ID。
      final CustomPaint paint = tester.widget<CustomPaint>(
        find.byKey(const ValueKey<String>('reading-flow-bg-late')),
      );
      return (paint.painter! as SegmentBackgroundPainter).playbackId;
    }

    await tester.pumpWidget(buildReader());
    await tester.pumpAndSettle();
    expect(await hitAt(0), 'early');
    expect(await hitAt(999), 'early');
    expect(await hitAt(1000), 'middle');
    expect(await hitAt(1999), 'middle');
    expect(await hitAt(2000), 'late');
    expect(await hitAt(2999), 'late');
    expect(await hitAt(3000), isNull);
    expect(await hitAt(null), isNull);
  });

  test('命中段 ID 不变时绘制器不重绘，且播放色与选中色可区别', () {
    final GlobalKey key = GlobalKey();
    final TranscriptFlow flow = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: 'A'),
    ]).single;
    SegmentBackgroundPainter build(String? playbackId) =>
        SegmentBackgroundPainter(
          paragraphKey: key,
          flow: flow,
          selected: const <String>{'a'},
          pressedId: null,
          hoveredId: null,
          playbackId: playbackId,
          playbackColor: const Color(0xFF112233),
          selectionColor: const Color(0xFF445566),
          pressColor: const Color(0xFF000000),
          hoverColor: const Color(0xFF000000),
          errorColor: const Color(0xFF000000),
          warningColor: const Color(0xFF000000),
          progressColor: const Color(0xFF000000),
        );
    expect(build('a').playbackColor, isNot(build('a').selectionColor));
    expect(build('a').shouldRepaint(build('a')), isFalse);
    expect(build('a').shouldRepaint(build('b')), isTrue);
    expect(build(null).shouldRepaint(build('a')), isTrue);
  });

  testWidgets('多行轮廓连续无接缝且首末按文字收边', (tester) async {
    final List<int> samples = (await tester.runAsync(() async {
      final Path path = SegmentBackgroundPainter.debugShape(const <Rect>[
        Rect.fromLTRB(10, 0, 200, 20),
        Rect.fromLTRB(10, 20, 200, 40),
        Rect.fromLTRB(10, 40, 120, 60),
      ]);
      final ui.Image image = await _rasterize(
        path,
        const Size(220, 60),
        const Color(0xFFFFFFFF),
      );
      final List<int> result = <int>[
        await _alphaAt(image, 100, 20), // 行缝：垂直连续
        await _alphaAt(image, 100, 21),
        await _alphaAt(image, 8, 30), // 中间行向左扩 3.5
        await _alphaAt(image, 202, 30), // 中间行向右扩 3.5
        await _alphaAt(image, 8, 10), // 首行不向左扩
        await _alphaAt(image, 124, 50), // 末行不向右扩
        await _alphaAt(image, 100, 0), // 首行顶部 1.5px 内边距
        await _alphaAt(image, 100, 4),
      ];
      image.dispose();
      return result;
    }))!;
    expect(samples[0], greaterThan(0));
    expect(samples[1], greaterThan(0));
    expect(samples[2], greaterThan(0));
    expect(samples[3], greaterThan(0));
    expect(samples[4], 0);
    expect(samples[5], 0);
    expect(samples[6], 0);
    expect(samples[7], greaterThan(0));
  });

  testWidgets('单行段两侧都按文字收边', (tester) async {
    final List<int> samples = (await tester.runAsync(() async {
      final Path path = SegmentBackgroundPainter.debugShape(
        const <Rect>[Rect.fromLTRB(10, 0, 120, 20)],
      );
      final ui.Image image = await _rasterize(
        path,
        const Size(140, 24),
        const Color(0xFFFFFFFF),
      );
      final List<int> result = <int>[
        await _alphaAt(image, 8, 10),
        await _alphaAt(image, 122, 10),
        await _alphaAt(image, 30, 10),
      ];
      image.dispose();
      return result;
    }))!;
    expect(samples[0], 0);
    expect(samples[1], 0);
    expect(samples[2], greaterThan(0));
  });

  testWidgets('真实换行段首行取整行宽、末行按文字收边', (tester) async {
    tester.view.physicalSize = const Size(240, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    const String text = '这是一段足够长的文字用来在窄屏上换行成多行显示以验证背景轮廓';
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[textSegment(id: 'a', text: text)],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    await tester.pumpAndSettle();
    final RenderParagraph paragraph = _paragraph(tester, 'a');
    final List<Rect> lines = SegmentBackgroundPainter.debugLineRects(
      paragraph,
      0,
      text.length,
    );
    expect(lines.length, greaterThanOrEqualTo(2));
    expect(lines.first.right, closeTo(paragraph.size.width, 0.5));
    expect(lines.last.left, 0);
    for (int index = 1; index < lines.length - 1; index++) {
      expect(lines[index].left, 0);
      expect(lines[index].right, closeTo(paragraph.size.width, 0.5));
    }
  });

  testWidgets('播放只高亮命中的段而不是整条流', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: 'AAAAA', startMs: 0, endMs: 1000),
        textSegment(id: 'b', text: 'BBBBB', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pumpWidget(
      _app(controller, reduceMotion: true, playbackPositionMs: 1200),
    );
    await tester.pumpAndSettle();
    final SegmentBackgroundPainter painter = _painter(tester, 'a');
    expect(painter.playbackId, 'b');
    final RenderParagraph paragraph = _paragraph(tester, 'a');
    final List<int> samples = (await tester.runAsync(() async {
      final ui.PictureRecorder recorder = ui.PictureRecorder();
      final Canvas canvas = Canvas(recorder);
      painter.paint(canvas, paragraph.size);
      final ui.Image image = await recorder.endRecording().toImage(
        paragraph.size.width.ceil(),
        paragraph.size.height.ceil(),
      );
      final Offset b = _boxCenter(paragraph, painter.flow.starts['b']!, 5);
      final Offset a = _boxCenter(paragraph, 0, 5);
      final List<int> result = <int>[
        await _alphaAt(image, b.dx.floor(), b.dy.floor()),
        await _alphaAt(image, a.dx.floor(), a.dy.floor()),
      ];
      image.dispose();
      return result;
    }))!;
    expect(samples[0], greaterThan(0));
    expect(samples[1], 0);
  });

  testWidgets('播放态收起选段胶囊，重选时位于倍速胶囊下方且不出回到最新', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: 'AAAAA', startMs: 0, endMs: 1000),
        textSegment(id: 'b', text: 'BBBBB', startMs: 1000, endMs: 2000),
      ],
    );
    int? position;
    final List<String> played = <String>[];
    Widget buildReader() => _app(
      controller,
      reduceMotion: true,
      playbackPositionMs: position,
      onPlaySegment: (SegmentView segment) => played.add(segment.segment.id),
    );

    await tester.pumpWidget(buildReader());
    await _tapSegment(tester, 'a', 0);
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-play')),
    );
    await tester.pump();
    expect(played, <String>['a']);

    // 父级开始播放后，常用胶囊收起，回到最新隐藏。
    position = 500;
    await tester.pumpWidget(buildReader());
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsNothing,
    );

    // 播放中重新选段：胶囊重新出现，位于底部 12 一侧（低于页面 bottom:72 倍速胶囊）。
    await _tapSegment(tester, 'a', 6);
    final Finder capsule = find.byKey(
      const ValueKey<String>('reading-selection-capsule'),
    );
    expect(capsule, findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('reading-back-to-latest')),
      findsNothing,
    );
    final double screenHeight =
        tester.view.physicalSize.height / tester.view.devicePixelRatio;
    expect(
      tester.getRect(capsule).top,
      greaterThanOrEqualTo(screenHeight - 72),
    );
  });

  testWidgets('未恢复 GAP 独占居中行，已恢复 GAP 用新文字', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '前一句'),
        gapSegment(id: 'gap'),
        textSegment(id: 'b', text: '后一句', startMs: 4000, endMs: 5000),
      ],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));

    expect(
      find.byKey(const ValueKey<String>('reading-gap-block-gap')),
      findsOneWidget,
    );
    final Text gapText = tester.widget<Text>(
      find.byKey(const ValueKey<String>('reading-gap-gap')),
    );
    expect(gapText.data, '...');
    expect(gapText.textAlign, TextAlign.center);
    expect(_plain(_flowText(tester, 'a')), '前一句');
    expect(_plain(_flowText(tester, 'b')), '后一句');

    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: '前一句'),
        gapSegment(id: 'gap', text: '恢复的一句'),
        textSegment(id: 'b', text: '后一句', startMs: 4000, endMs: 5000),
      ],
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('reading-gap-gap')), findsNothing);
    expect(_plain(_flowText(tester, 'gap')), '恢复的一句');
  });

  testWidgets('应用路径通过更多抽屉保留证据入口', (tester) async {
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: '原始文字'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(find.text('原始文字'), findsOneWidget);

    await _tapSegment(tester, 'a', 0);
    await tester.tap(
      find.byKey(const ValueKey<String>('reading-capsule-more')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('segment-menu-evidence')),
    );
    await tester.pumpAndSettle();
    expect(find.text('原始 L0（不可变）'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('手动展开随状态重建保留，换会话重置内容', (tester) async {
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
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'L2要点');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(_plain(_flowText(tester, 'a')), 'L2要点');

    controller.publish(
      sessionId: 't',
      segments: <SegmentView>[textSegment(id: 'x', text: '新会话的完整一句话')],
    );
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
    controller.publish(
      segments: <SegmentView>[textSegment(id: 'a', text: 'SQLite数据')],
    );
    await tester.pump();

    await tester.pumpWidget(_app(controller, active: false));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据');

    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: 'SQLite数据'),
        textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
      ],
    );
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据 库');

    await tester.pumpWidget(_app(controller));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据 库');
    await tester.pump(const Duration(milliseconds: 24));
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据 库');
  });

  testWidgets('减少动态效果直接完整', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    controller.publish(
      segments: <SegmentView>[textSegment(id: 'a', text: '直接完整的一句话')],
    );
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), '直接完整的一句话');
  });

  testWidgets('Partial 到 FINAL 直接替换，完整显示不重复', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller));
    controller.publish(partialText: 'SQLite数据');
    await tester.pump();
    final Finder partial = find.byKey(
      const ValueKey<String>('reading-partial-text'),
    );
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
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库索引');
    await tester.pumpAndSettle();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据库索引');
  });

  testWidgets('隐藏页（TickerMode 关闭）内容立即完整', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    controller.publish(sessionId: 's', segments: const <SegmentView>[]);
    await tester.pumpWidget(_app(controller, tickerEnabled: false));
    controller.publish(
      segments: <SegmentView>[textSegment(id: 'a', text: 'SQLite数据')],
    );
    await tester.pump();
    expect(_shown(_flowText(tester, 'a')), 'SQLite数据');
  });

  testWidgets('自由阅读时上方文字变长由锚点补偿', (tester) async {
    final controller = FakeReaderController();
    addTearDown(controller.dispose);
    final String tail = '后面的长正文' * 400;
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
        textSegment(id: 'c', text: tail, startMs: 2000, endMs: 3000),
      ],
    );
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

    final double before = caretAt(4).dy;

    controller.publish(
      segments: <SegmentView>[
        textSegment(id: 'a', text: '甲' * 200),
        textSegment(id: 'b', text: '乙', startMs: 1000, endMs: 2000),
        textSegment(id: 'c', text: tail, startMs: 2000, endMs: 3000),
      ],
    );
    await tester.pumpAndSettle();
    expect((caretAt(203).dy - before).abs(), lessThan(1.0));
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
    controller.publish(
      segments: <SegmentView>[
        ...segments,
        textSegment(id: 't', text: '背景追加的一句', startMs: 9000, endMs: 10000),
      ],
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(block), before);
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
      controller.publish(
        sessionId: 's',
        segments: <SegmentView>[
          textSegment(id: 'a', text: '很长的一段连续文字，用来验证窄屏与大字号下不会溢出。'),
          gapSegment(id: 'g'),
        ],
      );
      await tester.pumpWidget(
        _app(controller, reduceMotion: true, textScale: scale),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('很长的一段连续文字'), findsOneWidget);
    });
  }

  testWidgets('语义主段只有一个可点击动作并选中段', (tester) async {
    final SemanticsHandle handle = tester.ensureSemantics();
    final Map<String, FakeLayer> layers = <String, FakeLayer>{
      'a': FakeLayer(l1: 'SQLite数据'),
    };
    final controller = FakeAppController(layers);
    addTearDown(controller.dispose);
    controller.publish(
      sessionId: 's',
      segments: <SegmentView>[layers['a']!.view('a')],
    );
    await tester.pumpWidget(_app(controller, reduceMotion: true));
    expect(find.bySemanticsLabel('SQLite数据'), findsOneWidget);
    // 精确文字盒命中后，指针不会再从整段宽度的空白处误选；语义动作仍要选中。
    tester.semantics.tap(find.semantics.byLabel('SQLite数据'));
    await tester.pumpAndSettle();
    expect(_selected(tester, 'a'), <String>{'a'});
    expect(
      find.byKey(const ValueKey<String>('reading-selection-capsule')),
      findsOneWidget,
    );
    expect(controller.expanded, isEmpty);
    handle.dispose();
  });
}
