/// 录音列表：原生目录 + Drift 标题/转写的联合视图。
///
/// 标题在生成后立即完整展示，无首展动画与 revealed CAS 标记。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../../domain/models.dart';
import '../motion/echo_motion.dart';
import '../motion/echo_press.dart';
import 'recording_admin.dart';

class SessionListPanel extends StatefulWidget {
  const SessionListPanel({
    super.key,
    required this.app,
    required this.admin,
    required this.active,
  });

  final EchoAppController app;
  final RecordingAdmin admin;

  /// 列表页是否当前可见；隐藏时即使布局相交也不消耗标题首展资格。
  final bool active;

  @override
  State<SessionListPanel> createState() => _SessionListPanelState();
}

class _SessionListPanelState extends State<SessionListPanel> {
  @override
  void initState() {
    super.initState();
    widget.app.addListener(_onAppChanged);
  }

  @override
  void didUpdateWidget(covariant SessionListPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.app != widget.app) {
      oldWidget.app.removeListener(_onAppChanged);
      widget.app.addListener(_onAppChanged);
    }
  }

  @override
  void dispose() {
    widget.app.removeListener(_onAppChanged);
    super.dispose();
  }

  void _onAppChanged() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _delete(SessionCardView card) async {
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
    if (confirmed == true) {
      await widget.app.deleteSession(card.session.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    final ColorScheme colors = Theme.of(context).colorScheme;
    final List<SessionCardView> sessions = widget.app.sessions;
    final AppFailure? failure = widget.admin.sessionsFailure;
    final Widget body;
    if (failure != null) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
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
                onPressed: widget.admin.refreshSessions,
                icon: const Icon(Icons.refresh),
                label: const Text('重新读取录音列表'),
              ),
            ),
          ),
          if (sessions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 16),
            Text('已缓存的会话', style: text.titleSmall),
            const SizedBox(height: 8),
            for (final SessionCardView card in sessions) _card(card),
          ],
        ],
      );
    } else if (widget.admin.sessionsLoading && sessions.isEmpty) {
      body = const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: LinearProgressIndicator(key: Key('session-list-loading')),
      );
    } else if (sessions.isEmpty) {
      body = Text(
        '还没有录音。开始录音后，音频与转写会保存在此设备。',
        key: const Key('session-list-empty'),
        style: text.bodyLarge?.copyWith(color: colors.onSurfaceVariant),
      );
    } else {
      body = Column(children: <Widget>[
        for (final SessionCardView card in sessions) _card(card),
      ]);
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('录音列表', style: text.headlineLarge),
          const SizedBox(height: 8),
          Text('原生目录是音频权威；标题与转写按已提交版本展示。',
              style: text.bodySmall?.copyWith(color: colors.onSurfaceVariant)),
          const SizedBox(height: 20),
          body,
        ],
      ),
    );
  }

  Widget _card(SessionCardView card) {
    final SessionRecord session = card.session;
    final String id = session.id;
    final bool selected = widget.app.selectedSessionId == id;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected ? colors.secondaryContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
        onTap: () => widget.app.selectSession(id),
        title: Text(card.title.displayTitle,
            maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          '${_stateLabel(session.state)} · ${formatDuration(session.durationMs)} · '
          '${_bytes(session.audioBytes)}${session.gapCount > 0 ? ' · 缺口 ${session.gapCount}' : ''}'
          '${session.failureLabel == null ? '' : ' · ${session.failureLabel}'}',
        ),
        trailing: PopupMenuButton<String>(
          tooltip: '会话操作',
          onSelected: (String value) {
            if (value == 'delete') unawaited(_delete(card));
          },
          itemBuilder: (BuildContext context) => const <PopupMenuEntry<String>>[
            PopupMenuItem<String>(value: 'delete', child: Text('删除')),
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