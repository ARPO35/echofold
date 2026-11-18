/// 连续排版分流规则测试。
library;

import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/reading/transcript_flow.dart';
import 'package:flutter_test/flutter_test.dart';

import 'reading_fakes.dart';

void main() {
  test('同说话人相邻段直接拼接，文字偏移可定位段', () {
    final List<TranscriptFlow> flows = groupTranscriptFlows(<SegmentView>[
      textSegment(id: 'a', text: 'SQLite数据'),
      textSegment(id: 'b', text: '库', startMs: 1000, endMs: 2000),
    ]);
    expect(flows.length, 1);
    final TranscriptFlow flow = flows.single;
    expect(flow.text, 'SQLite数据库');
    expect(flow.starts['a'], 0);
    expect(flow.starts['b'], 'SQLite数据'.length);
    expect(flow.segmentIdAt(0), 'a');
    expect(flow.segmentIdAt('SQLite数据'.length - 1), 'a');
    expect(flow.segmentIdAt('SQLite数据'.length), 'b');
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
    }
    expect(
      flows.map((TranscriptFlow flow) => flow.text).join(),
      segments.map((SegmentView segment) => segment.visibleText).join(),
    );
  });

  test('层级、折叠、说话人、显式断行与空段都会断流', () {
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
        textSegment(id: 'a', text: '甲'),
        textSegment(
          id: 'b',
          text: '乙',
          speakerIds: const <String>['speaker-2'],
          speakerLabels: const <String>['讲者乙'],
        ),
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
      '甲乙',
    );
  });
}