/// 连续排版分流规则测试。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/reading/transcript_flow.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

void main() {
  test('同说话人相邻段以单个空格分隔，文字偏移可定位段', () {
    final List<TranscriptFlow> flows = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: 'SQLite数据'),
      textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
    ]);
    expect(flows.length, 1);
    final TranscriptFlow flow = flows.single;
    expect(flow.text, 'SQLite数据 库');
    expect(flow.starts['a'], 0);
    expect(flow.starts['b'], 'SQLite数据'.length + 1);
    expect(flow.segmentIdAt(0), 'a');
    expect(flow.segmentIdAt('SQLite数据'.length - 1), 'a');
    // 分隔空格归前一段，空格之后才命中后一段。
    expect(flow.segmentIdAt('SQLite数据'.length), 'a');
    expect(flow.segmentIdAt(flow.starts['b']!), 'b');
    expect(flow.segmentIdAt(999), 'b');
  });

  test('GAP 独占一行且前后断流，恢复后按普通文字排版', () {
    final List<TranscriptFlow> flows = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: '前一句'),
      gapSegment(id: 'gap'),
      textSegment(id: 'b', text: '后一句', startMs: 4000, endMs: 5000),
    ]);
    expect(flows.map((TranscriptFlow flow) => flow.id).toList(), <String>['a', 'gap', 'b']);
    expect(flows[1].isGapMarker, isTrue);
    expect(flows[1].text, TranscriptSegment.gapDisplayText);

    final List<TranscriptFlow> recovered = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: '前一句'),
      gapSegment(id: 'gap', text: '恢复的一句'),
    ]);
    expect(recovered.last.isGapMarker, isFalse);
    expect(recovered.last.text, '恢复的一句');
  });

  test('超长连续正文按上限分块，拼接结果不变', () {
    final List<SegmentView> segments = <SegmentView>[
      for (int i = 0; i < 40; i++)
        textSegment(
          id: 's$i',
          text: '第$i段${'连续正文' * 20}',
          startMs: i * 1000,
          endMs: (i + 1) * 1000,
        ),
    ];
    final List<TranscriptFlow> flows = groupTranscriptFlows(segments);
    expect(flows.length, greaterThan(1));
    for (final TranscriptFlow flow in flows) {
      expect(flow.text.length, lessThanOrEqualTo(transcriptFlowMaxUnits));
      // 流内以单个空格分隔，分词后与原文一致。
      expect(
        flow.text,
        flow.segments
            .map((SegmentView segment) => segment.visibleText)
            .join(' '),
      );
    }
    expect(
      flows
          .expand((TranscriptFlow flow) => flow.segments)
          .map((SegmentView segment) => segment.visibleText)
          .join(),
      segments.map((SegmentView segment) => segment.visibleText).join(),
    );
  });

  test('层级、折叠、显式断行与空段都会断流', () {
    expect(
      groupTranscriptFlows(<SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'b', text: '乙', layer: SemanticLayer.l2, folded: true),
      ]).length,
      2,
    );
    expect(
      groupTranscriptFlows(<SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'b', text: '乙', manualExpanded: true),
      ]).length,
      2,
    );
    expect(
      groupTranscriptFlows(<SegmentView>[
        textSegment(id: 'a', text: '甲\n'),
        textSegment(id: 'b', text: '乙'),
      ]).length,
      2,
    );
    expect(
      groupTranscriptFlows(<SegmentView>[
        textSegment(id: 'a', text: '甲'),
        textSegment(id: 'empty', text: ''),
        textSegment(id: 'b', text: '乙'),
      ]).single.text,
      '甲 乙',
    );
  });

  test('失败标记按段聚合，同段取最大优先级', () {
    final List<TranscriptFlow> flows = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: '甲', processingFailed: true),
      textSegment(
        id: 'b',
        text: '乙',
        startMs: 1000,
        endMs: 2000,
        rerecognitionFailure: const AppFailure(code: 'asr', message: '失败'),
      ),
      textSegment(id: 'c', text: '丙', startMs: 2000, endMs: 3000, rerecognizing: true),
    ]);
    final TranscriptFlow flow = flows.single;
    expect(flow.hasAnyFailure, isTrue);
    expect(flow.failures, <String, int>{'a': 0, 'b': 1, 'c': 2});

    // 同一段落多个失败只保留最大码：重新识别中优先于处理失败。
    final TranscriptFlow merged = groupTranscriptFlows(<SegmentView>[
      textSegment(
        id: 'a',
        text: '甲',
        processingFailed: true,
        rerecognizing: true,
      ),
    ]).single;
    expect(merged.failures, <String, int>{'a': 2});
  });
}