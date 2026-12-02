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
    this.onOpenSession,
  });

  final EchoAppController app;
  final RecordingAdmin admin;

  /// 列表页是否当前可见；隐藏时即使布局相交也不消耗标题首展资格。
  final bool active;

  /// 仅在控制器接受选中会话后通知壳层切到对应页面；
  /// 录音中拒绝切换历史会话时不会调用。
  final ValueChanged<String>? onOpenSession;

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

  /// 打开会话：控制器负责先完成在途保存、再按同一录音 ID 绑定可续录暂停态。
  ///
  /// 页面只做直接回调，不压入新路由、不新建录音；失败时控制器保留原会话，
  /// 选中项未改变，因此不会误导航或清空当前数据。
  Future<void> _open(SessionCardView card) async {
    final String id = card.session.id;
    await widget.admin.playback?.exit();
    await widget.app.openRecording(id);
    if (!mounted || widget.app.selectedSessionId != id) return;
    widget.onOpenSession?.call(id);
  }

  /// 手动生成标题：由控制器走既有 BYOK/隐私门禁并把失败原因作为可见提示。
  Future<void> _generateTitle(SessionCardView card) async {
    await widget.admin.generateTitle(card.session.id);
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
    const EdgeInsets padding = EdgeInsets.fromLTRB(24, 0, 24, 24);

    final List<Widget> leading = <Widget>[];
    if (failure != null) {
      leading.add(Text(
        failure.message,
        key: const Key('session-list-error'),
        style: text.bodyLarge?.copyWith(color: colors.error),
      ));
      leading.add(const SizedBox(height: 8));
      leading.add(Align(
        alignment: Alignment.centerLeft,
        child: EchoPress(
          child: TextButton.icon(
            key: const Key('session-list-retry'),
            onPressed: widget.admin.refreshSessions,
            icon: const Icon(Icons.refresh),
            label: const Text('重新读取录音列表'),
          ),
        ),
      ));
    }

    if (sessions.isNotEmpty) {
      if (failure != null) {
        leading.add(const SizedBox(height: 16));
        leading.add(Text('已缓存的会话', style: text.titleSmall));
        leading.add(const SizedBox(height: 8));
      }
      // 单一惰性列表：只为可见卡片建元素，不把全部卡片塞进 Column。
      return ListView.builder(
        key: const PageStorageKey<String>('session-list-scroll'),
        padding: padding,
        itemCount: leading.length + sessions.length,
        itemBuilder: (BuildContext context, int index) {
          if (index < leading.length) return leading[index];
          return _card(sessions[index - leading.length]);
        },
      );
    }

    if (failure != null) {
      return ListView(padding: padding, children: leading);
    }
    if (widget.admin.sessionsLoading) {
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

  Widget _card(SessionCardView card) {
    final SessionRecord session = card.session;
    final String id = session.id;
    final bool selected = widget.app.selectedSessionId == id;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey<String>('session-card-$id'),
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected ? colors.secondaryContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
        onTap: () => unawaited(_open(card)),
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
            switch (value) {
              case 'open':
                unawaited(_open(card));
                break;
              case 'title':
                unawaited(_generateTitle(card));
                break;
              case 'delete':
                unawaited(_delete(card));
                break;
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