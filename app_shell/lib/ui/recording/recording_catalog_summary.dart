/// 录音目录摘要：把原生录音事实与 Drift 已维护事实合成为列表卡片。
library;

import '../../app/app_contract.dart';
import '../../data/echo_database.dart';
import '../../domain/models.dart';
import '../../playback/recording_catalog.dart';

final class RecordingCatalogSummary {
  RecordingCatalogSummary(this._database);

  final EchoDatabase _database;
  final Map<String, ({int gapCount, String? failureLabel})> _facts =
      <String, ({int gapCount, String? failureLabel})>{};
  final Map<String, TitlePresentation> _titles = <String, TitlePresentation>{};
  List<RecordingCatalogEntry> _catalog = const <RecordingCatalogEntry>[];
  List<SessionCardView> _cards = const <SessionCardView>[];

  List<SessionCardView> get cards => _cards;

  /// 读取 Drift 侧事实并重算卡片；失败时保留上一次成功事实与新原生目录。
  Future<AppFailure?> refresh({required List<RecordingCatalogEntry> catalog}) async {
    try {
      final List<SessionRow> sessionRows = await _database.select(_database.sessions).get();
      final List<TitleRow> titleRows = await _database.select(_database.titles).get();
      _facts
        ..clear()
        ..addEntries(sessionRows.map((SessionRow row) => MapEntry(
              row.id,
              (gapCount: row.gapCount, failureLabel: row.failureLabel),
            )));
      _replaceTitles(titleRows);
      _catalog = List<RecordingCatalogEntry>.unmodifiable(catalog);
      _project();
      return null;
    } catch (error) {
      _catalog = List<RecordingCatalogEntry>.unmodifiable(catalog);
      _project();
      return AppFailure(code: 'SESSIONS_DETAILS_READ', message: '录音列表附加信息读取失败：$error');
    }
  }

  /// 实时标题流：整表替换，避免已删除标题残留。
  void applyTitles(List<TitleRow> rows) {
    _replaceTitles(rows);
    _project();
  }

  void _replaceTitles(List<TitleRow> rows) {
    _titles
      ..clear()
      ..addEntries(rows.map((TitleRow row) => MapEntry(row.sessionId, _fromRow(row))));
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
    final ({int gapCount, String? failureLabel})? facts = _facts[entry.sessionId];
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
