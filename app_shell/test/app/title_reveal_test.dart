import 'package:echofold_app/app/app_contract.dart';
import 'package:echofold_app/domain/models.dart';
import 'package:echofold_app/ui/recording/recording_admin.dart';
import 'package:echofold_app/ui/recording/session_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 只实现列表实际消费的成员；其余动作走 [Fake.noSuchMethod]。
final class _FakeListApp extends Fake with ChangeNotifier implements EchoAppController, RecordingAdmin {
  _FakeListApp(this._sessions);

  List<SessionCardView> _sessions;
  final List<({String sessionId, String versionId})> revealed =
      <({String sessionId, String versionId})>[];
  int _clock = 100;

  @override
  List<SessionCardView> get sessions => _sessions;

  @override
  String? get selectedSessionId => null;

  @override
  bool get sessionsLoading => false;

  @override
  AppFailure? get sessionsFailure => null;

  @override
  Future<void> refreshSessions() async {}

  @override
  Future<void> selectSession(String sessionId) async {}

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  Future<void> markTitleRevealed({
    required String sessionId,
    required String versionId,
  }) async {
    revealed.add((sessionId: sessionId, versionId: versionId));
    _sessions = <SessionCardView>[
      for (final SessionCardView card in _sessions)
        if (card.session.id == sessionId && card.title.latestVersionId == versionId)
          SessionCardView(
            session: card.session,
            title: card.title.reveal(versionId: versionId, revealedAtUtcMs: ++_clock),
            titleNeedsAnimation: false,
          )
        else
          card,
    ];
    notifyListeners();
  }

  /// 模拟持久化目录里的普通标题更新（已 revealed 后不重新获得首展资格）。
  void updateTitle(String sessionId, String title, String versionId) {
    final int now = ++_clock;
    _sessions = <SessionCardView>[
      for (final SessionCardView card in _sessions)
        if (card.session.id == sessionId)
          SessionCardView(
            session: card.session,
            title: card.title.withLatestTitle(
              title: title,
              versionId: versionId,
              sources: SourceSet(<SourceVersionRef>[
                SourceVersionRef(
                    sourceId: sessionId,
                    versionId: '$sessionId:l1',
                    sourceKind: SourceKind.ai),
              ]),
              generatedAtUtcMs: now,
            ),
            titleNeedsAnimation: card.title.needsFirstReveal,
          )
        else
          card,
    ];
    notifyListeners();
  }
}

SessionCardView _card(int index, String title, String versionId, {bool revealed = false}) {
  final String id = 's$index';
  return SessionCardView(
    session: SessionRecord(
      id: id,
      placeholderTitle: '占位$id',
      createdAtUtcMs: 6000 - index * 1000,
      state: SessionState.idle,
      durationMs: 1000,
      audioBytes: 2048,
    ),
    title: TitlePresentation(
      sessionId: id,
      placeholder: '占位$id',
      pendingFirstReveal: !revealed,
      latestTitle: title,
      latestVersionId: versionId,
      revealedAtUtcMs: revealed ? 1 : null,
    ),
    titleNeedsAnimation: !revealed,
  );
}

void main() {
  late _FakeListApp app;

  setUp(() {
    app = _FakeListApp(<SessionCardView>[
      for (int i = 0; i < 6; i++) _card(i, '标题$i', 's$i:v1'),
    ]);
  });

  Future<void> mount(WidgetTester tester, {bool reduceMotion = false}) async {
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduceMotion),
        child: Scaffold(
          body: SizedBox(
            height: 260,
            child: SessionListPanel(app: app, admin: app, active: true),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  testWidgets('标题只有实际进入视口才标记，首次可见标记一次，滚动与重建不重播', (WidgetTester tester) async {
    await mount(tester);
    expect(app.revealed.map((each) => each.sessionId), contains('s0'));
    expect(app.revealed.map((each) => each.sessionId), isNot(contains('s5')));
    expect(app.revealed.where((each) => each.sessionId == 's0'), hasLength(1));

    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -1200));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(app.revealed.map((each) => each.sessionId), contains('s5'));
    // 已展示过的条目不会因滚动再次标记。
    expect(app.revealed.where((each) => each.sessionId == 's0'), hasLength(1));

    // 列表重建（例如重启后重新进入）不再播放首展。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await mount(tester);
    expect(app.revealed.where((each) => each.sessionId == 's0'), hasLength(1));

    // 已 revealed 的普通标题更新不重新获得首展资格。
    app.updateTitle('s0', '新标题', 's0:v2');
    await tester.pump();
    final SessionCardView card =
        app.sessions.firstWhere((SessionCardView card) => card.session.id == 's0');
    expect(card.title.latestTitle, '新标题');
    expect(card.titleNeedsAnimation, isFalse);
    await tester.pump(const Duration(milliseconds: 600));
    expect(app.revealed.where((each) => each.sessionId == 's0'), hasLength(1));
  });

  testWidgets('减少动态效果时实际可见首帧即完成首次展示', (WidgetTester tester) async {
    await mount(tester, reduceMotion: true);
    expect(app.revealed.where((each) => each.sessionId == 's0'), hasLength(1));
  });
}