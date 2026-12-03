/// 段菜单头部小字与状态标签测试。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/reading/segment_labels.dart';
import 'package:flutter_test/flutter_test.dart';

SegmentView _view({
  String text = '正文',
  SemanticLayer layer = SemanticLayer.l1,
  String? l1Text = 'L1',
  String? l2Text,
  String? l3Text,
  bool folded = false,
  bool manualExpanded = false,
  bool pendingProcessing = false,
  bool processingFailed = false,
  bool rerecognizing = false,
  AppFailure? rerecognitionFailure,
  bool gap = false,
  int startMs = 0,
  int endMs = 1000,
}) {
  final TranscriptSegment segment = gap
      ? TranscriptSegment(
          id: 'gap',
          sessionId: 's',
          kind: SegmentKind.gap,
          ordinal: 0,
          capturedStartMs: startMs,
          capturedEndMs: endMs,
          chunkIds: const <String>['chunk'],
          gapReason: GapReason.asrOverload,
        )
      : TranscriptSegment(
          id: 'a',
          sessionId: 's',
          kind: SegmentKind.text,
          ordinal: 0,
          capturedStartMs: startMs,
          capturedEndMs: endMs,
          chunkIds: const <String>['chunk'],
          sourceFinalIds: const <String>['a'],
        );
  return SegmentView(
    segment: segment,
    l0Text: text,
    l1Text: l1Text,
    l2Text: l2Text,
    l3Text: l3Text,
    visibleText: text,
    visibleLayer: layer,
    isFolded: folded,
    manualExpanded: manualExpanded,
    pendingProcessing: pendingProcessing,
    processingFailed: processingFailed,
    rerecognizing: rerecognizing,
    rerecognitionFailure: rerecognitionFailure,
  );
}

void main() {
  test('等级与缺口原因使用短标签', () {
    expect(shortLayerLabel(SemanticLayer.l0), 'L0');
    expect(shortLayerLabel(SemanticLayer.l3), 'L3');
    expect(semanticLayerLabel(SemanticLayer.l1), 'L1 校订');
    expect(gapReasonLabel(GapReason.asrOverload), '识别排队过载');
  });

  test('头部区间按绝对采音毫秒显示', () {
    final TranscriptSegment segment = TranscriptSegment(
      id: 'a',
      sessionId: 's',
      kind: SegmentKind.text,
      ordinal: 0,
      capturedStartMs: 234000,
      capturedEndMs: 241000,
      chunkIds: const <String>['chunk'],
      sourceFinalIds: const <String>['a'],
    );
    expect(segmentHeaderRangeLabel(segment), '3:54 - 4:01');
  });

  test('字数按用户可见字素簇计数并去掉首尾空白', () {
    expect(segmentVisibleCharCount('你好👍🏽a'), 4);
    expect(segmentVisibleCharCount('  第一 行  '), 4);
    expect(segmentVisibleCharCount('   '), 0);
    expect(segmentVisibleCharCount(''), 0);
  });

  test('状态映射下一层的真实处理进度', () {
    expect(
      segmentStatusLabel(_view(layer: SemanticLayer.l0, l1Text: null)),
      isNull,
      reason: '全新 L0 尚未进入队列',
    );
    expect(
      segmentStatusLabel(
        _view(layer: SemanticLayer.l0, l1Text: null, pendingProcessing: true),
      ),
      '正在 L1',
    );
    expect(
      segmentStatusLabel(
        _view(layer: SemanticLayer.l0, l1Text: null, processingFailed: true),
      ),
      'L1错误',
    );
    expect(
      segmentStatusLabel(_view(layer: SemanticLayer.l1, l1Text: 'L1')),
      '等待折叠队列',
      reason: '已有 L1，等待 L2 攒批',
    );
    expect(
      segmentStatusLabel(
        _view(layer: SemanticLayer.l1, l1Text: 'L1', pendingProcessing: true),
      ),
      '处理中',
      reason: '折叠任务正在执行',
    );
    expect(
      segmentStatusLabel(
        _view(
          layer: SemanticLayer.l2,
          l1Text: 'L1',
          l2Text: 'L2',
          pendingProcessing: true,
        ),
      ),
      '处理中',
    );
    expect(
      segmentStatusLabel(
        _view(
          layer: SemanticLayer.l2,
          l1Text: 'L1',
          l2Text: 'L2',
          processingFailed: true,
        ),
      ),
      'L3错误',
    );
    expect(
      segmentStatusLabel(
        _view(
          layer: SemanticLayer.l3,
          l1Text: 'L1',
          l2Text: 'L2',
          l3Text: 'L3',
        ),
      ),
      isNull,
      reason: '所有生成层就绪',
    );
  });

  test('手动重识别状态优先于自动分层状态', () {
    expect(
      segmentStatusLabel(
        _view(
          layer: SemanticLayer.l1,
          l1Text: 'L1',
          pendingProcessing: true,
          rerecognizing: true,
        ),
      ),
      '正在重新识别',
    );
    expect(
      segmentStatusLabel(
        _view(
          layer: SemanticLayer.l1,
          l1Text: 'L1',
          rerecognitionFailure: const AppFailure(
            code: 'RERECOGNITION_FAILED',
            message: '本地重识别失败',
          ),
        ),
      ),
      '重新识别失败',
    );
  });

  test('GAP 没有自动分层状态', () {
    expect(segmentStatusLabel(_view(gap: true, layer: SemanticLayer.l0)), isNull);
  });

  test('头部一行呈现等级、状态、字数与时间', () {
    final SegmentView segment = _view(
      // 23 个用户可见字符。
      text: '一二三四五六七八九十一二三四五六七八九十一二三',
      layer: SemanticLayer.l0,
      l1Text: null,
      processingFailed: true,
      startMs: 234000,
      endMs: 241000,
    );
    expect(
      segmentMenuHeaderLabel(segment),
      'L0  L1错误  23字  3:54 - 4:01',
    );
  });

  test('没有状态时省略状态段', () {
    final SegmentView segment = _view(
      text: '正文',
      layer: SemanticLayer.l0,
      l1Text: null,
      startMs: 4000,
      endMs: 5000,
    );
    expect(segmentMenuHeaderLabel(segment), 'L0  2字  0:04 - 0:05');
  });
}