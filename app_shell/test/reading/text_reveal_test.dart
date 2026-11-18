/// 字素渐显状态测试。
library;

import 'package:echofold_app/ui/reading/text_reveal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('按字素簇揭示，组合表情不拆开', () {
    final TranscriptReveal reveal = TranscriptReveal();
    reveal.sync(<RevealInput>[const RevealInput('x', '👨‍👩‍👦a')]);
    expect(reveal.shownText('x'), '');
    expect(reveal.advance(1), isTrue);
    expect(reveal.shownText('x'), '👨‍👩‍👦');
    expect(reveal.hasPending, isTrue);
    reveal.advance(1);
    expect(reveal.shownText('x'), '👨‍👩‍👦a');
    expect(reveal.hasPending, isFalse);
  });

  test('动画关闭时立即完整且不补播', () {
    final TranscriptReveal reveal = TranscriptReveal();
    reveal.sync(<RevealInput>[
      const RevealInput('x', 'SQLite数据', animate: false),
    ]);
    expect(reveal.shownText('x'), 'SQLite数据');
    expect(reveal.hasPending, isFalse);
  });

  test('文本更新从共同前缀接续', () {
    final TranscriptReveal reveal = TranscriptReveal();
    reveal.sync(<RevealInput>[const RevealInput('x', 'SQLite数据')]);
    reveal.revealAll();
    expect(reveal.shownText('x'), 'SQLite数据');

    reveal.sync(<RevealInput>[const RevealInput('x', 'SQLite数据库')]);
    expect(reveal.shownText('x'), 'SQLite数据');
    reveal.advance(1);
    expect(reveal.shownText('x'), 'SQLite数据库');
    expect(reveal.hasPending, isFalse);

    // 同位置更新且不再动画：直接完整，不重播。
    reveal.sync(<RevealInput>[
      const RevealInput('x', 'SQLite数据库与索引', animate: false),
    ]);
    expect(reveal.shownText('x'), 'SQLite数据库与索引');
    expect(reveal.hasPending, isFalse);
  });

  test('一次推进按文档顺序跨段分配', () {
    final TranscriptReveal reveal = TranscriptReveal();
    reveal.sync(<RevealInput>[
      const RevealInput('a', 'ab'),
      const RevealInput('b', 'cd'),
    ]);
    reveal.advance(3);
    expect(reveal.shownText('a'), 'ab');
    expect(reveal.shownText('b'), 'c');
    reveal.advance(10);
    expect(reveal.shownText('b'), 'cd');
    expect(reveal.hasPending, isFalse);
  });
}