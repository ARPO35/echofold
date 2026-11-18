/// 真实诊断汇总。
///
/// 只填入 Drift 实际持久化的指标、原生 `diagnostics.summary` 实际返回的字段，以及调用方注入的
/// 真实队列/LLM 状态；缺失一律省略，不用界面推断、常量或占位冒充实测。不读取正文、路径或密钥。
library;

import 'dart:io';

import 'package:drift/drift.dart' show QueryRow;
import 'package:flutter/services.dart';

import '../data/echo_database.dart';
import '../domain/models.dart';
import '../native/platform_contracts.dart';
import 'diagnostics_summary.dart';
import 'platform_invoker.dart';

/// 诊断汇总入口。
final class DiagnosticsService {
  DiagnosticsService({
    required this.database,
    required this.invoker,
    String Function()? appVersion,
    String Function()? deviceLabel,
    int Function()? nowUtcMs,
    Future<List<DiagnosticQueue>> Function()? queues,
    Future<String?> Function()? llmStatus,
  })  : _appVersion = appVersion ?? (() => '未知'),
        _deviceLabel = deviceLabel ?? _defaultDeviceLabel,
        _nowUtcMs = nowUtcMs ?? (() => DateTime.now().millisecondsSinceEpoch),
        // 公开命名参数不能以下划线开头，私有字段只能显式赋值。
        // ignore: prefer_initializing_formals
        _queues = queues,
        // ignore: prefer_initializing_formals
        _llmStatus = llmStatus;

  final EchoDatabase database;
  final PlatformInvoker invoker;
  final String Function() _appVersion;
  final String Function() _deviceLabel;
  final int Function() _nowUtcMs;
  final Future<List<DiagnosticQueue>> Function()? _queues;
  final Future<String?> Function()? _llmStatus;

  /// 汇总一次诊断；所有来源读取失败都降级为“省略 + 错误类别”，不中断整份摘要。
  Future<DiagnosticSnapshot> collect() async {
    final Object? nativeRaw = await _nativeSummary();
    final Map<Object?, Object?>? native = nativeRaw is Map ? nativeRaw : null;
    final List<String> errors = <String>[];
    if (nativeRaw is String) {
      // [PlatformInvoker] 只返回对象；字符串用于传递不可用原因，避免伪造空摘要。
      errors.add(nativeRaw);
    }

    final _DatabaseMetrics metrics = await database.transaction(() => _readDatabase());
    final String? encoding = _nativeString(native, 'encoding') ?? metrics.encoding;
    final List<DiagnosticQueue> queues = await _readQueues(native);
    final String? llmStatus = _llmStatus == null ? null : await _safeString(_llmStatus);

    return DiagnosticSnapshot(
      appVersion: _appVersion(),
      deviceLabel: _deviceLabel(),
      generatedAtUtcMs: _nowUtcMs(),
      sessions: metrics.sessions,
      chunks: metrics.chunks,
      queues: queues,
      gapRanges: metrics.gapRanges,
      lossRanges: <String>[
        ...metrics.lossRanges,
        ..._nativeStringList(native, 'lossRanges'),
      ],
      errors: <String>[
        ...errors,
        ..._nativeStringList(native, 'errors'),
        ...metrics.errors,
      ],
      modelStatus: _nativeString(native, 'modelStatus'),
      encoding: encoding,
      storageFreeBytes: _nativeInt(native, 'storageFreeBytes'),
      llmStatus: llmStatus,
    );
  }

  Future<String> markdown() async => diagnosticMarkdown(await collect());

  Future<String> json() async => diagnosticJson(await collect());

  /// 原生摘要缺失/报错时返回可解释字符串；不返回空 Map 冒充“无异常”。
  Future<Object?> _nativeSummary() async {
    try {
      final Object? raw = await invoker.invoke(PlatformMethods.diagnostics);
      if (raw is Map) return raw;
      return 'NATIVE_DIAGNOSTICS_UNAVAILABLE 返回形状非法';
    } on PlatformException catch (error) {
      return 'NATIVE_DIAGNOSTICS_UNAVAILABLE ${error.code}';
    } on MissingPluginException {
      return 'NATIVE_DIAGNOSTICS_UNAVAILABLE 通道未实现';
    }
  }

  Future<List<DiagnosticQueue>> _readQueues(Map<Object?, Object?>? native) async {
    final Future<List<DiagnosticQueue>> Function()? provider = _queues;
    if (provider != null) {
      try {
        return await provider();
      } catch (_) {
        return const <DiagnosticQueue>[];
      }
    }
    final Object? raw = native?['queues'];
    if (raw is! List) return const <DiagnosticQueue>[];
    final List<DiagnosticQueue> queues = <DiagnosticQueue>[];
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Object? name = item['name'];
      final Object? capacity = item['capacity'];
      final Object? depth = item['depth'];
      final Object? highWatermark = item['highWatermark'];
      final Object? oldestAgeMs = item['oldestAgeMs'];
      final Object? rejected = item['rejected'];
      if (name is! String ||
          capacity is! int ||
          depth is! int ||
          highWatermark is! int ||
          oldestAgeMs is! int ||
          rejected is! int) {
        continue;
      }
      queues.add(
        DiagnosticQueue(
          name: name,
          capacity: capacity,
          depth: depth,
          highWatermark: highWatermark,
          oldestAgeMs: oldestAgeMs,
          rejected: rejected,
        ),
      );
    }
    return queues;
  }

  Future<String?> _safeString(Future<String?> Function() provider) async {
    try {
      return await provider();
    } catch (_) {
      return null;
    }
  }

  Future<_DatabaseMetrics> _readDatabase() async {
    final List<QueryRow> sessionRows = await database.customSelect(
      'SELECT id, placeholder_title, created_at_utc, state, duration_ms, gap_count, '
      'audio_bytes, failure_label FROM sessions ORDER BY created_at_utc DESC',
    ).get();
    final List<SessionRecord> sessions = <SessionRecord>[
      for (final QueryRow row in sessionRows)
        SessionRecord(
          id: row.read<String>('id'),
          placeholderTitle: row.read<String>('placeholder_title'),
          createdAtUtcMs: row.read<int>('created_at_utc'),
          state: SessionState.fromWireName(row.read<String>('state')),
          durationMs: row.read<int>('duration_ms'),
          gapCount: row.read<int>('gap_count'),
          audioBytes: row.read<int>('audio_bytes'),
          failureLabel: row.readNullable<String>('failure_label'),
        ),
    ];

    final List<QueryRow> chunkRows = await database.customSelect(
      'SELECT id, session_id, chunk_seq, state, duration_ms, bit_rate, sample_rate, '
      'failure_stage, captured_start_ms, captured_end_ms FROM audio_chunks '
      'ORDER BY session_id, chunk_seq',
    ).get();
    final List<AudioChunkRecord> chunks = <AudioChunkRecord>[
      for (final QueryRow row in chunkRows)
        AudioChunkRecord(
          id: row.read<String>('id'),
          sessionId: row.read<String>('session_id'),
          chunkSeq: row.read<int>('chunk_seq'),
          state: _chunkState(row.read<String>('state')),
          createdAtUtcMs: 0,
          tempPath: '',
          durationMs: row.readNullable<int>('duration_ms'),
          sampleRate: row.readNullable<int>('sample_rate'),
          bitRate: row.readNullable<int>('bit_rate'),
          failureStage: row.readNullable<String>('failure_stage'),
          capturedStartMs: row.readNullable<int>('captured_start_ms'),
          capturedEndMs: row.readNullable<int>('captured_end_ms'),
        ),
    ];

    final List<QueryRow> gapRows = await database.customSelect(
      "SELECT session_id, captured_start_ms, captured_end_ms FROM segments "
      "WHERE kind = 'GAP' ORDER BY session_id, ordinal",
    ).get();
    final List<String> gapRanges = <String>[
      for (final QueryRow row in gapRows)
        '${row.read<String>('session_id')} ASR_OVERLOAD '
            '${formatDuration(row.read<int>('captured_start_ms'))}–'
            '${formatDuration(row.read<int>('captured_end_ms'))}',
    ];

    final List<String> lossRanges = <String>[
      for (final QueryRow row in chunkRows)
        if (_isLossState(row.read<String>('state')))
          _lossRange(
            row.read<String>('session_id'),
            row.read<int>('chunk_seq'),
            row.read<String>('state'),
            row.readNullable<int>('captured_start_ms'),
            row.readNullable<int>('captured_end_ms'),
          ),
    ];

    final List<QueryRow> failedJobRows = await database.customSelect(
      "SELECT DISTINCT error_category FROM jobs "
      "WHERE state = 'FAILED' AND error_category IS NOT NULL ORDER BY error_category",
    ).get();
    final List<String> errors = <String>[
      for (final QueryRow row in failedJobRows)
        'LLM_FAILED ${row.read<String>('error_category')}',
    ];

    // 编码只汇总真实记录的块参数；没有记录就省略，不写“未知编码”冒充实测。
    final Set<String> encodings = <String>{};
    for (final QueryRow row in chunkRows) {
      final String? codec = row.readNullable<String>('codec');
      final int? sampleRate = row.readNullable<int>('sample_rate');
      final int? bitRate = row.readNullable<int>('bit_rate');
      if (codec == null || sampleRate == null || bitRate == null) continue;
      encodings.add('$codec ${sampleRate}Hz ${bitRate}bps');
    }

    return _DatabaseMetrics(
      sessions: sessions,
      chunks: chunks,
      gapRanges: gapRanges,
      lossRanges: lossRanges,
      errors: errors,
      encoding: encodings.isEmpty ? null : encodings.join('；'),
    );
  }

  bool _isLossState(String state) =>
      state == ChunkState.recoverable.wireName ||
      state == ChunkState.corrupt.wireName ||
      state == ChunkState.sealFailed.wireName;

  String _lossRange(
    String sessionId,
    int chunkSeq,
    String state,
    int? startMs,
    int? endMs,
  ) {
    if (startMs == null || endMs == null) {
      return '$sessionId #$chunkSeq $state';
    }
    return '$sessionId #$chunkSeq ${formatDuration(startMs)}–${formatDuration(endMs)} $state';
  }

  ChunkState _chunkState(String value) => ChunkState.values.firstWhere(
        (ChunkState state) => state.wireName == value,
        orElse: () => throw FormatException('未知的音频块状态：$value'),
      );

  String? _nativeString(Map<Object?, Object?>? native, String key) {
    final Object? value = native?[key];
    return value is String && value.isNotEmpty ? value : null;
  }

  int? _nativeInt(Map<Object?, Object?>? native, String key) {
    final Object? value = native?[key];
    return value is int ? value : null;
  }

  List<String> _nativeStringList(Map<Object?, Object?>? native, String key) {
    final Object? value = native?[key];
    if (value is! List) return const <String>[];
    return <String>[
      for (final Object? item in value)
        if (item is String && item.isNotEmpty) item,
    ];
  }
}

final class _DatabaseMetrics {
  const _DatabaseMetrics({
    required this.sessions,
    required this.chunks,
    required this.gapRanges,
    required this.lossRanges,
    required this.errors,
    required this.encoding,
  });

  final List<SessionRecord> sessions;
  final List<AudioChunkRecord> chunks;
  final List<String> gapRanges;
  final List<String> lossRanges;
  final List<String> errors;
  final String? encoding;
}

String _defaultDeviceLabel() =>
    '${Platform.operatingSystem} ${Platform.operatingSystemVersion}';