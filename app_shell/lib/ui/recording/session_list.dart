/// 录音列表：原生目录 + Drift 标题/转写的联合视图。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import 'recording_admin.dart';

class SessionListPanel extends StatelessWidget {
  const SessionListPanel({
    super.key,
    required this.app,
    required this.admin,
    this.onOpenSession,
  });

  final EchoAppController app;
  final RecordingAdmin admin;

  /// 仅在控制器接受选中会话后通知壳层切到对应页面。
  final ValueChanged<String>? onOpenSession;

  /// 打开会话：控制器负责先完成在途保存、再按同一录音 ID 绑定可续录暂停态。
  Future<void> _open(BuildContext context, SessionCardView card) async {
    final String id = card.session.id;
    await admin.playback?.exit();
    await app.openRecording(id);
    if (!context.mounted || app.selectedSessionId != id) return;
    onOpenSession?.call(id);
  }

  Future<bool> _confirmDelete(BuildContext context) async {
    final bool? confirmed = await showEchoDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('删除录音'),
        content: const Text('将删除该会话的音频、转写与标题；此操作不可撤销。'),
        actions: <Widget>[
          EchoPress(
            child: TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ),
          EchoPress(
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _delete(BuildContext context, SessionCardView card) async {
    if (await _confirmDelete(context)) {
      await app.deleteSession(card.session.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (BuildContext context, Widget? _) => _buildPanel(context),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final List<SessionCardView> sessions = app.sessions;
    final AppFailure? failure = admin.sessionsFailure;
    const EdgeInsets padding = EdgeInsets.fromLTRB(24, 0, 24, 24);

    final List<Widget> leading = <Widget>[
      if (failure != null) ...<Widget>[
        Text(
          failure.message,
          key: const Key('session-list-error'),
          style: text.bodyLarge?.copyWith(color: colors.error),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: EchoPress(
            child: TextButton.icon(
              key: const Key('session-list-retry'),
              onPressed: admin.refreshSessions,
              icon: const Icon(Icons.refresh),
              label: const Text('重新读取录音列表'),
            ),
          ),
        ),
      ],
      if (failure != null && sessions.isNotEmpty) ...<Widget>[
        const SizedBox(height: 16),
        Text('已缓存的会话', style: text.titleSmall),
        const SizedBox(height: 8),
      ],
    ];

    if (sessions.isNotEmpty) {
      // 单一惰性列表：只为可见卡片建元素，不把全部卡片塞进 Column。
      return ListView.builder(
        key: const PageStorageKey<String>('session-list-scroll'),
        padding: padding,
        itemCount: leading.length + sessions.length,
        itemBuilder: (BuildContext context, int index) =>
            index < leading.length ? leading[index] : _card(context, sessions[index - leading.length]),
      );
    }
    if (failure != null) return ListView(padding: padding, children: leading);
    if (admin.sessionsLoading) {
      return ListView(
        padding: padding,
        children: const <Widget>[
          Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: LinearProgressIndicator(key: Key('session-list-loading')),
          ),
        ],
      );
    }
    return ListView(
      padding: padding,
      children: <Widget>[
        Text(
          '还没有录音。开始录音后，音频与转写会保存在此设备。',
          key: const Key('session-list-empty'),
          style: text.bodyLarge?.copyWith(color: colors.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _card(BuildContext context, SessionCardView card) {
    final SessionRecord session = card.session;
    final String id = session.id;
    final bool selected = app.selectedSessionId == id;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey<String>('session-card-$id'),
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected ? colors.secondaryContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          onTap: () => unawaited(_open(context, card)),
          title: Text(card.title.displayTitle, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            '${_stateLabel(session.state)} · ${formatDuration(session.durationMs)} · '
            '${_bytes(session.audioBytes)}${session.gapCount > 0 ? ' · 缺口 ${session.gapCount}' : ''}'
            '${session.failureLabel == null ? '' : ' · ${session.failureLabel}'}',
          ),
          trailing: PopupMenuButton<String>(
            tooltip: '会话操作',
            onSelected: (String value) {
              switch (value) {
                case 'open':
                  unawaited(_open(context, card));
                case 'title':
                  unawaited(admin.generateTitle(id));
                case 'delete':
                  unawaited(_delete(context, card));
              }
            },
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              const PopupMenuItem<String>(value: 'open', child: Text('打开')),
              PopupMenuItem<String>(
                value: 'title',
                child: Text(card.title.latestTitle == null ? '生成标题' : '重新生成标题'),
              ),
              const PopupMenuItem<String>(value: 'delete', child: Text('删除')),
            ],
          ),
        ),
      ),
    );
  }

  static String _stateLabel(SessionState state) => switch (state) {
        SessionState.idle => '已保存',
        SessionState.recording => '正在录音',
        SessionState.paused => '已暂停',
        SessionState.stopping => '正在保存',
        SessionState.lowStoragePaused => '空间不足已暂停',
        SessionState.failed => '保存失败',
      };

  static String _bytes(int bytes) {
    if (bytes <= 0) return '0 字节';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
