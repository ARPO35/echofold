/// 录音目录摘要：把原生录音事实与 Drift 已维护事实合成为列表卡片。
///
/// 字段归属唯一，调用方不再解释两处存储：
/// - 会话状态、实际采音时长、音频字节、创建时间（UTC）只取原生目录；
/// - 缺口数与失败标签取 Drift 会话行（未维护时是列默认值，不冒充测量值）；
/// - 已生成标题取 Drift 标题行；
/// - 日期占位永远由原生 `createdAtUtcMs` 计算，不采用 Drift 保存的占位，
///   因此生成标题失效后不会退回到 “录音” 之类的旧占位。
/// Drift 的 `duration_ms` 是未维护默认值，本模块不参与展示。
library;

import '../../app/app_contract.dart';
import '../../data/echo_database.dart';
import '../../domain/models.dart';
import '../../playback/recording_catalog.dart';

/// Drift 会话行提供的附加事实；空记录表示原生目录有、Drift 尚无该会话。
final class RecordingSessionFacts {
  const RecordingSessionFacts({
    required this.gapCount,
    required this.failureLabel,
  });

  final int gapCount;
  final String? failureLabel;
}

final class RecordingCatalogSummary {
  RecordingCatalogSummary(this._database);

  final EchoDatabase _database;

  final Map<String, RecordingSessionFacts> _facts =
      <String, RecordingSessionFacts>{};
  final Map<String, TitlePresentation> _titles = <String, TitlePresentation>{};
  List<RecordingCatalogEntry> _catalog = const <RecordingCatalogEntry>[];
  List<SessionCardView> _cards = const <SessionCardView>[];

  List<SessionCardView> get cards => _cards;

  RecordingSessionFacts? factsFor(String sessionId) => _facts[sessionId];

  /// 标题行的原始展示状态；日期占位在投影时才替换。
  String? storedTitle(String sessionId) => _titles[sessionId]?.displayTitle;

  /// 读取 Drift 侧事实并重算卡片。
  ///
  /// 目录读取由调用方负责；这里只读取附加事实。失败时保留上一次成功事实、
  /// 用新原生目录重新投影，并返回可区分的失败，绝不清空原生卡片。
  Future<AppFailure?> refresh({
    required List<RecordingCatalogEntry> catalog,
  }) async {
    try {
      final List<SessionRow> sessionRows =
          await _database.select(_database.sessions).get();
      final List<TitleRow> titleRows =
          await _database.select(_database.titles).get();
      _facts
        ..clear()
        ..addAll(<String, RecordingSessionFacts>{
          for (final SessionRow row in sessionRows)
            row.id: RecordingSessionFacts(
              gapCount: row.gapCount,
              failureLabel: row.failureLabel,
            ),
        });
      _titles
        ..clear()
        ..addAll(<String, TitlePresentation>{
          for (final TitleRow row in titleRows) row.sessionId: _fromRow(row),
        });
      _catalog = List<RecordingCatalogEntry>.unmodifiable(catalog);
      _project();
      return null;
    } catch (error) {
      _catalog = List<RecordingCatalogEntry>.unmodifiable(catalog);
      _project();
      return AppFailure(
        code: 'SESSIONS_DETAILS_READ',
        message: '录音列表附加信息读取失败：$error',
      );
    }
  }

  /// 实时标题流：整表替换，避免已删除标题残留。
  void applyTitles(List<TitleRow> rows) {
    _titles
      ..clear()
      ..addAll(<String, TitlePresentation>{
        for (final TitleRow row in rows) row.sessionId: _fromRow(row),
      });
    _project();
  }

  void _project() {
    final List<SessionCardView> cards = <SessionCardView>[
      for (final RecordingCatalogEntry entry in _catalog) _card(entry),
    ];
    cards.sort((SessionCardView a, SessionCardView b) =>
        b.session.createdAtUtcMs.compareTo(a.session.createdAtUtcMs));
    _cards = List<SessionCardView>.unmodifiable(cards);
  }

  SessionCardView _card(RecordingCatalogEntry entry) {
    final RecordingSessionFacts? facts = _facts[entry.sessionId];
    final TitlePresentation? stored = _titles[entry.sessionId];
    final String placeholder = formatSessionDate(entry.createdAtUtcMs);
    final TitlePresentation title = TitlePresentation(
      sessionId: entry.sessionId,
      placeholder: placeholder,
      latestTitle: stored?.latestTitle,
      latestVersionId: stored?.latestVersionId,
      generatedAtUtcMs: stored?.generatedAtUtcMs,
    );
    return SessionCardView(
      session: SessionRecord(
        id: entry.sessionId,
        placeholderTitle: placeholder,
        createdAtUtcMs: entry.createdAtUtcMs,
        state: entry.state,
        title: title.latestTitle,
        durationMs: entry.capturedMs,
        gapCount: facts?.gapCount ?? 0,
        failureLabel: facts?.failureLabel,
        audioBytes: entry.audioBytes,
      ),
      title: title,
    );
  }

  static TitlePresentation _fromRow(TitleRow row) => TitlePresentation(
        sessionId: row.sessionId,
        placeholder: row.placeholder,
        latestTitle: row.latestTitle,
        latestVersionId: row.latestVersionId,
        generatedAtUtcMs: row.generatedAtUtc,
      );
}
