/// EchoFold 的 SQLite 持久化模式。
///
/// 有序 JSON 数组禁止在读写路径排序；默认版本由 `segments.defaultVersionId` 派生；
/// 会话删除级联清掉本地记录，`settings` 不受级联影响。
library;

import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:drift_flutter/drift_flutter.dart';

import '../ui/diagnostics/debug_log.dart';

part 'echo_database.g.dart';

@DataClassName('SessionRow')
class Sessions extends Table {
  TextColumn get id => text()();
  TextColumn get title => text().nullable()();
  TextColumn get placeholderTitle => text()();
  IntColumn get createdAtUtc => integer()();
  TextColumn get state => text()();
  TextColumn get modelId => text().nullable()();
  TextColumn get modelVersion => text().nullable()();
  TextColumn get installationId => text().nullable()();
  TextColumn get asrConfigHash => text().nullable()();
  IntColumn get durationMs => integer().withDefault(const Constant(0))();
  IntColumn get gapCount => integer().withDefault(const Constant(0))();
  IntColumn get audioBytes => integer().withDefault(const Constant(0))();
  TextColumn get failureLabel => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

@DataClassName('AudioChunkRow')
class AudioChunks extends Table {
  @override
  String get tableName => 'audio_chunks';

  TextColumn get id => text()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  IntColumn get chunkSeq => integer()();
  TextColumn get state => text()();
  IntColumn get createdAtUtc => integer()();
  TextColumn get tempPath => text()();
  TextColumn get finalPath => text().nullable()();
  IntColumn get sealedAtUtc => integer().nullable()();
  IntColumn get capturedStartMs => integer().nullable()();
  IntColumn get capturedEndMs => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get codec => text().nullable()();
  IntColumn get sampleRate => integer().nullable()();
  IntColumn get bitRate => integer().nullable()();
  TextColumn get checksum => text().nullable()();
  TextColumn get failureStage => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<Set<Column<Object>>> get uniqueKeys => <Set<Column<Object>>>[
        <Column<Object>>{sessionId, chunkSeq},
      ];
}

@DataClassName('FinalSourceRow')
class FinalSources extends Table {
  @override
  String get tableName => 'final_sources';

  TextColumn get id => text()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  /// 避开 Table.text 构建器；保留 SQLite 列名与 JSON 键。
  @JsonKey('text')
  TextColumn get text$ => text().named('text')();
  IntColumn get finalizedAtUtc => integer()();
  IntColumn get captureStartedMonoNs => integer()();
  IntColumn get captureEndedMonoNs => integer()();
  IntColumn get capturedStartMs => integer()();
  IntColumn get capturedEndMs => integer()();
  TextColumn get chunkIds => text()();
  TextColumn get modelId => text()();
  TextColumn get modelVersion => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

@DataClassName('SegmentRow')
class Segments extends Table {
  @override
  String get tableName => 'segments';

  TextColumn get id => text()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  IntColumn get ordinal => integer()();
  TextColumn get kind => text()();
  TextColumn get sourceFinalIds => text()();
  IntColumn get capturedStartMs => integer()();
  IntColumn get capturedEndMs => integer()();
  TextColumn get chunkIds => text()();
  TextColumn get gapReason => text().nullable()();
  TextColumn get defaultVersionId => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<Set<Column<Object>>> get uniqueKeys => <Set<Column<Object>>>[
        <Column<Object>>{sessionId, ordinal},
      ];
}

@DataClassName('VersionRow')
class Versions extends Table {
  @override
  String get tableName => 'versions';

  TextColumn get id => text()();
  TextColumn get segmentId =>
      text().references(Segments, #id, onDelete: KeyAction.cascade)();
  TextColumn get kind => text()();
  IntColumn get layer => integer()();
  /// 避开 Table.text 构建器；保留 SQLite 列名与 JSON 键。
  @JsonKey('text')
  TextColumn get text$ => text().named('text')();
  TextColumn get parentVersionId => text().nullable()();
  TextColumn get modelId => text().nullable()();
  TextColumn get modelVersion => text().nullable()();
  IntColumn get createdAtUtc => integer()();
  IntColumn get finalizedAtUtc => integer()();
  IntColumn get captureStartMs => integer()();
  IntColumn get captureEndMs => integer()();
  TextColumn get sourceVersions => text().withDefault(const Constant('[]'))();
  TextColumn get sourceSetHash => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

@DataClassName('ArtifactRow')
class Artifacts extends Table {
  @override
  String get tableName => 'artifacts';

  TextColumn get id => text()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  TextColumn get segmentId =>
      text().references(Segments, #id, onDelete: KeyAction.cascade).nullable()();
  IntColumn get layer => integer()();
  TextColumn get state => text()();
  /// 避开 Table.text 构建器；保留 SQLite 列名与 JSON 键。
  @JsonKey('text')
  TextColumn get text$ => text().named('text')();
  TextColumn get sourceVersions => text()();
  TextColumn get sourceSetHash => text()();
  TextColumn get promptVersion => text()();
  TextColumn get model => text()();
  IntColumn get createdAtUtc => integer()();
  TextColumn get parentVersionId => text().nullable()();
  TextColumn get citations => text().withDefault(const Constant('[]'))();
  TextColumn get errorCategory => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

@DataClassName('JobRow')
class Jobs extends Table {
  @override
  String get tableName => 'jobs';

  TextColumn get id => text()();
  TextColumn get idempotencyKey => text().unique()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  TextColumn get targetId => text()();
  IntColumn get layer => integer()();
  TextColumn get state => text()();
  TextColumn get sourceVersions => text()();
  TextColumn get sourceSetHash => text()();
  TextColumn get promptVersion => text()();
  TextColumn get model => text()();
  IntColumn get createdAtUtc => integer()();
  IntColumn get updatedAtUtc => integer()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get errorCategory => text().nullable()();
  TextColumn get inputs => text().withDefault(const Constant('[]'))();
  IntColumn get capturedThroughMs => integer().withDefault(const Constant(0))();
  TextColumn get endpointIdentity => text().withDefault(const Constant(''))();
  BoolColumn get userInitiated =>
      boolean().withDefault(const Constant(false))();
  TextColumn get identityDependencies =>
      text().withDefault(const Constant('[]'))();
  IntColumn get readyAtUtc => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

@DataClassName('TitleRow')
class Titles extends Table {
  @override
  String get tableName => 'titles';

  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  TextColumn get placeholder => text()();
  TextColumn get latestTitle => text().nullable()();
  TextColumn get latestVersionId => text().nullable()();
  TextColumn get sourceVersions => text().nullable()();
  TextColumn get sourceSetHash => text().nullable()();
  IntColumn get generatedAtUtc => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId};
}

@DataClassName('SettingRow')
class Settings extends Table {
  @override
  String get tableName => 'settings';

  TextColumn get settingKey => text().named('key')();
  TextColumn get settingValue => text().named('value')();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{settingKey};
}

/// 已接受原生事件的恢复日志；与 L0 表在同一事务提交。
class TranscriptEvents extends Table {
  TextColumn get id => text()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  TextColumn get payload => text()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// 人工说话人修订只追加，自动事件无权更新。
class SpeakerEdits extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get sessionId =>
      text().references(Sessions, #id, onDelete: KeyAction.cascade)();
  TextColumn get targetId => text()();
  TextColumn get kind => text()();
  TextColumn get value => text()();
  TextColumn get source => text().withDefault(const Constant('USER'))();
  IntColumn get capturedStartMs => integer().nullable()();
  IntColumn get capturedEndMs => integer().nullable()();
  IntColumn get parentId => integer().nullable()();
  IntColumn get createdAtUtc => integer()();
}

/// 生产数据库当前模式版本；任何列语义变化都必须递增并补迁移。
const int echoDatabaseSchemaVersion = 4;

@DriftDatabase(tables: <Type>[
  Sessions,
  AudioChunks,
  FinalSources,
  Segments,
  Versions,
  Artifacts,
  Jobs,
  Titles,
  Settings,
  TranscriptEvents,
  SpeakerEdits,
])
class EchoDatabase extends _$EchoDatabase {
  EchoDatabase(super.executor);

  static EchoDatabase open({String name = 'echofold'}) =>
      EchoDatabase(driftDatabase(name: name));

  static EchoDatabase inMemory() => EchoDatabase(NativeDatabase.memory());

  final StreamController<void> _semanticChanges =
      StreamController<void>.broadcast();
  final StreamController<void> _titleChanges =
      StreamController<void>.broadcast();

  Stream<void> get semanticChanges => _semanticChanges.stream;
  Stream<void> get titleChanges => _titleChanges.stream;

  void notifySemanticChange() {
    if (!_semanticChanges.isClosed) _semanticChanges.add(null);
  }

  void notifyTitleChange() {
    if (!_titleChanges.isClosed) _titleChanges.add(null);
  }

  @override
  Future<void> close() async {
    await _semanticChanges.close();
    await _titleChanges.close();
    await super.close();
  }

  @override
  int get schemaVersion => echoDatabaseSchemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (Migrator m) async {
          await m.createAll();
        },
        onUpgrade: (Migrator m, int from, int to) async {
          DebugLog.instance.write(
            DebugLogCategory.data,
            DebugLogLevel.info,
            'db.upgrade from=$from to=$to',
          );
          if (from < 1 || from > echoDatabaseSchemaVersion) {
            throw StateError('不支持数据库迁移 $from → $to');
          }
          if (from == 1) {
            await m.createTable(transcriptEvents);
            await m.createTable(speakerEdits);
          }
          if (from <= 2) {
            await m.alterTable(TableMigration(segments));
            await m.alterTable(
              TableMigration(jobs, newColumns: <GeneratedColumn>[
                jobs.inputs,
                jobs.capturedThroughMs,
                jobs.endpointIdentity,
                jobs.userInitiated,
                jobs.identityDependencies,
                jobs.readyAtUtc,
              ]),
            );
            await _supersedeUnplannedJobs();
          }
          if (from <= 3) {
            await m.alterTable(TableMigration(titles));
          }
        },
        beforeOpen: (OpeningDetails details) async {
          await customStatement('PRAGMA foreign_keys = ON');
          DebugLog.instance.write(
            DebugLogCategory.data,
            DebugLogLevel.info,
            'db.open schema=$echoDatabaseSchemaVersion',
          );
        },
      );

  Future<void> _supersedeUnplannedJobs() => customStatement(
        "UPDATE jobs SET state = 'SUPERSEDED', error_category = 'MIGRATION_NO_PLAN' "
        "WHERE state IN ('QUEUED', 'RUNNING')",
      );
}
