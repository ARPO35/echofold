/// 段菜单抽屉的小字头部与动作可见性测试。
library;

import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/motion/echo_motion.dart';
import 'package:echofold_app/ui/reading/segment_actions.dart';
import 'package:echofold_app/ui/reading/segment_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

Future<void> _pumpMenu(
  WidgetTester tester, {
  required Future<SegmentMenuAction?> Function(BuildContext context) open,
  bool reduceMotion = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: reduceMotion),
        child: child ?? const SizedBox.shrink(),
      ),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => Center(
            child: TextButton(
              onPressed: () => open(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
}

Finder _action(String name) =>
    find.byKey(ValueKey<String>('segment-menu-$name'));

void main() {
  testWidgets('顶部小字展示等级状态字数时间，L0 不列展开与原始证据', (tester) async {
    await _pumpMenu(
      tester,
      open: (BuildContext context) => showSegmentMenu(
        context,
        isGap: false,
        copyLabel: 'L0 原始识别',
        recordingActive: false,
        headerLabel: 'L0  L1错误  23字  3:54 - 4:01',
        canExpand: false,
        canCollapse: false,
        showEvidence: false,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('L0  L1错误  23字  3:54 - 4:01'), findsOneWidget);
    expect(_action('edit'), findsOneWidget);
    expect(_action('play'), findsOneWidget);
    expect(_action('copy'), findsOneWidget);
    expect(_action('rerecognize'), findsOneWidget);
    expect(_action('expand'), findsNothing);
    expect(_action('collapse'), findsNothing);
    expect(_action('evidence'), findsNothing);
  });

  testWidgets('更多只列其他功能，并按真实可操作项出现', (tester) async {
    await _pumpMenu(
      tester,
      open: (BuildContext context) => showSegmentMenu(
        context,
        isGap: false,
        copyLabel: 'L2 要点',
        recordingActive: false,
        headerLabel: 'L2  4字  0:00 - 0:01',
        showCommonActions: false,
        canExpand: true,
        canCollapse: true,
        canRetryProcessing: true,
        showEvidence: true,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(_action('edit'), findsNothing);
    expect(_action('play'), findsNothing);
    expect(_action('copy'), findsNothing);
    expect(_action('expand'), findsOneWidget);
    expect(_action('collapse'), findsOneWidget);
    expect(_action('retry-processing'), findsOneWidget);
    expect(_action('evidence'), findsOneWidget);
    expect(_action('rerecognize'), findsOneWidget);
  });

  testWidgets('GAP 不提供编辑与原始证据，保留播放复制重识别', (tester) async {
    await _pumpMenu(
      tester,
      open: (BuildContext context) => showSegmentMenu(
        context,
        isGap: true,
        copyLabel: 'GAP 缺口（…）',
        recordingActive: false,
        headerLabel: 'GAP  3字  0:02 - 0:03',
        showEvidence: false,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(_action('edit'), findsNothing);
    expect(_action('play'), findsOneWidget);
    expect(_action('copy'), findsOneWidget);
    expect(_action('rerecognize'), findsOneWidget);
    expect(_action('evidence'), findsNothing);
  });

  test('减少动态效果时底部抽屉直接显示', () {
    expect(
      segmentMenuSheetAnimationStyle(EchoMotion.reduced),
      AnimationStyle.noAnimation,
    );
    expect(segmentMenuSheetAnimationStyle(EchoMotion.standard), isNull);
  });

  testWidgets('减少动态时无需等待过渡即可点击动作', (tester) async {
    SegmentMenuAction? result;
    await _pumpMenu(
      tester,
      reduceMotion: true,
      open: (BuildContext context) async {
        result = await showSegmentMenu(
          context,
          isGap: false,
          copyLabel: 'x',
          recordingActive: false,
          headerLabel: 'L1  2字  0:00 - 0:01',
          showCommonActions: false,
        );
        return result;
      },
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    expect(_action('rerecognize'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(_action('rerecognize'));
    await tester.pumpAndSettle();
    expect(result, SegmentMenuAction.rerecognize);
  });

  test('L0 不提供展开/收起/原始证据，失败仍可重试', () {
    SegmentMenuVisibility visibility = segmentMenuVisibility(
      textSegment(id: 'a', text: '正文'),
    );
    expect(visibility.canExpand, isFalse);
    expect(visibility.canCollapse, isFalse);
    expect(visibility.showEvidence, isFalse);
    expect(visibility.canRetryProcessing, isFalse);

    // 即使状态字段异常地声称已折叠/已锁定，L0 仍然不展示这些入口。
    visibility = segmentMenuVisibility(
      textSegment(
        id: 'a',
        text: '正文',
        layer: SemanticLayer.l0,
        folded: true,
        manualExpanded: true,
      ),
    );
    expect(visibility.canExpand, isFalse);
    expect(visibility.canCollapse, isFalse);

    visibility = segmentMenuVisibility(
      textSegment(id: 'a', text: '正文', processingFailed: true),
    );
    expect(visibility.canRetryProcessing, isTrue);
  });

  test('后续等级按真实可操作项展示', () {
    SegmentMenuVisibility visibility = segmentMenuVisibility(
      textSegment(id: 'a', text: '折叠', layer: SemanticLayer.l2, folded: true),
    );
    expect(visibility.canExpand, isTrue);
    expect(visibility.showEvidence, isTrue);

    visibility = segmentMenuVisibility(
      textSegment(
        id: 'a',
        text: '全文',
        layer: SemanticLayer.l1,
        manualExpanded: true,
      ),
    );
    expect(visibility.canCollapse, isTrue);
    expect(visibility.canExpand, isFalse);
    expect(visibility.showEvidence, isTrue);
  });

  test('GAP 不提供展开与原始证据', () {
    final SegmentMenuVisibility visibility = segmentMenuVisibility(
      gapSegment(id: 'gap'),
    );
    expect(visibility.canExpand, isFalse);
    expect(visibility.canCollapse, isFalse);
    expect(visibility.showEvidence, isFalse);
  });
}