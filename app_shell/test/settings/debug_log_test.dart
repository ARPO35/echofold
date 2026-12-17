import 'package:echofold_app/ui/diagnostics/debug_log.dart';
import 'package:echofold_app/ui/diagnostics/debug_log_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DebugLog 过滤与有限内存', () {
    test('默认关闭时丢弃全部日志', () {
      final DebugLog log = DebugLog();
      log.write(DebugLogCategory.app, DebugLogLevel.error, 'hidden');
      expect(log.enabled, isFalse);
      expect(log.length, 0);
      expect(log.recentEntries(), isEmpty);
    });

    test('只记录选中分类且等级不低于阈值', () {
      final DebugLog log = DebugLog()
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.recording: DebugLogLevel.warning,
            DebugLogCategory.data: DebugLogLevel.debug,
          },
        );

      log.write(DebugLogCategory.recording, DebugLogLevel.info, 'below');
      log.write(DebugLogCategory.recording, DebugLogLevel.warning, 'warn');
      log.write(DebugLogCategory.recording, DebugLogLevel.error, 'error');
      log.write(DebugLogCategory.asr, DebugLogLevel.error, 'unselected');
      log.write(DebugLogCategory.data, DebugLogLevel.debug, 'debug');

      expect(
        log.recentEntries().map((DebugLogEntry e) => e.message).toList(),
        <String>['warn', 'error', 'debug'],
      );
    });

    test('环形缓冲保留最近条目并按旧到新返回', () {
      final DebugLog log = DebugLog(capacity: 3)
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.app: DebugLogLevel.debug,
          },
        );
      for (int i = 0; i < 5; i++) {
        log.write(DebugLogCategory.app, DebugLogLevel.info, 'm$i');
      }
      expect(log.length, 3);
      expect(
        log.recentEntries().map((DebugLogEntry e) => e.message).toList(),
        <String>['m2', 'm3', 'm4'],
      );
      expect(log.recentEntries(limit: 2).map((DebugLogEntry e) => e.message),
          <String>['m3', 'm4']);
    });

    test('超长消息截断，避免单条撑大内存', () {
      final DebugLog log = DebugLog()
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.app: DebugLogLevel.debug,
          },
        );
      log.write(DebugLogCategory.app, DebugLogLevel.info, 'x' * 5000);
      final String text = log.recentEntries().single.message;
      expect(text.length, DebugLog.maxMessageLength + 1);
      expect(text.endsWith('…'), isTrue);
    });
  });

  group('DebugLogOverlay', () {
    testWidgets('浮层底部堆叠且最底最新，日志文本不生成语义', (WidgetTester tester) async {
      final DebugLog log = DebugLog()
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.app: DebugLogLevel.debug,
          },
        );
      log.write(DebugLogCategory.app, DebugLogLevel.info, 'first-entry');
      log.write(DebugLogCategory.app, DebugLogLevel.info, 'second-entry');

      await tester.pumpWidget(MaterialApp(
        home: DebugLogOverlay(log: log, child: const Scaffold()),
      ));
      await tester.pump();

      expect(find.byKey(const Key('debug-log-overlay')), findsOneWidget);
      final Size overlaySize =
          tester.getSize(find.byKey(const Key('debug-log-overlay')));
      expect(
        overlaySize.height,
        tester.view.physicalSize.height / tester.view.devicePixelRatio,
        reason: '浮层应占满整个窗口高度，而不是局部高度',
      );
      expect(
        tester.widget<ListView>(find.byKey(const Key('debug-log-overlay'))).reverse,
        isTrue,
        reason: 'reverse 列表让新日志固定在底部、旧记录向上排',
      );
      final Rect first = tester.getRect(find.byKey(const Key('debug-log-entry-1')));
      final Rect second = tester.getRect(find.byKey(const Key('debug-log-entry-2')));
      expect(second.top, greaterThan(first.top), reason: '后写入的条目应在更下方');
      expect(second.bottom, greaterThan(first.bottom));
      expect(find.byType(ExcludeSemantics), findsWidgets);

      log.configure(enabled: false);
      await tester.pump();
      expect(find.byKey(const Key('debug-log-overlay')), findsNothing,
          reason: '总开关关闭后浮层不占位');
    });

    testWidgets('日志很多时仍全高展示，新条目贴底、旧记录向上', (WidgetTester tester) async {
      final DebugLog log = DebugLog()
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.app: DebugLogLevel.debug,
          },
        );
      for (int i = 0; i < 40; i++) {
        log.write(DebugLogCategory.app, DebugLogLevel.info, 'entry-$i');
      }

      await tester.pumpWidget(MaterialApp(
        home: DebugLogOverlay(log: log, child: const Scaffold()),
      ));
      await tester.pump();

      final Rect overlay =
          tester.getRect(find.byKey(const Key('debug-log-overlay')));
      final double viewportBottom =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(overlay.height, viewportBottom);

      final Rect newest = tester.getRect(find.byKey(const Key('debug-log-entry-40')));
      final Rect previous =
          tester.getRect(find.byKey(const Key('debug-log-entry-39')));
      expect(newest.bottom, lessThanOrEqualTo(viewportBottom + 0.5),
          reason: '最新一条固定在窗口底部');
      expect(newest.top, greaterThan(previous.top),
          reason: '旧记录向上排列，不覆盖最新条目');
    });

    testWidgets('浮层覆盖区域点击穿透到下层按钮', (WidgetTester tester) async {
      final DebugLog log = DebugLog()
        ..configure(
          enabled: true,
          thresholds: <DebugLogCategory, DebugLogLevel>{
            DebugLogCategory.app: DebugLogLevel.debug,
          },
        );
      log.write(DebugLogCategory.app, DebugLogLevel.info, 'overlay-content');

      int taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: DebugLogOverlay(
          log: log,
          child: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                Positioned.fill(
                  child: ElevatedButton(
                    key: const Key('under-log-button'),
                    onPressed: () => taps++,
                    child: const Text('底层按钮'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pump();

      final Rect panel = tester.getRect(find.byKey(const Key('debug-log-overlay')));
      final Rect button = tester.getRect(find.byKey(const Key('under-log-button')));
      expect(button.contains(panel.center), isTrue,
          reason: '测试需保证浮层与按钮真实重叠');

      await tester.tapAt(panel.center);
      await tester.pump();
      expect(taps, 1, reason: '整块浮层 IgnorePointer，点击应到达底层按钮');
    });
  });
}
