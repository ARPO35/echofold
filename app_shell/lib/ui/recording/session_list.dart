/// 录音列表：原生目录 + Drift 标题/转写的联合视图。
///
/// 标题首展资格只在条目真正与视口相交时启动；动画完成、且版本仍是当前版本时
/// 才通过 CAS 标记 revealed。换页、离开、版本更新或减少动态效果都有明确路径：
/// 前者不记，后者首帧可见即记。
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
  final GlobalKey _viewportKey = GlobalKey();
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};
  final Map<String, String> _marking = <String, String>{};
  final Set<String> _marked = <String>{};
  bool _checkScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.app.addListener(_onAppChanged);
    _scheduleCheck();
  }

  @override
  void didUpdateWidget(covariant SessionListPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.app != widget.app) {
      oldWidget.app.removeListener(_onAppChanged);
      widget.app.addListener(_onAppChanged);
    }
    if (!widget.active) {
      // 离开页面：未完成的动画不产生 revealed，回到页面后重新开始。
      _marking.clear();
    }
    _scheduleCheck();
  }

  @override
  void dispose() {
    widget.app.removeListener(_onAppChanged);
    super.dispose();
  }

  void _onAppChanged() {
    if (!mounted) return;
    setState(() {});
    _scheduleCheck();
  }

  void _scheduleCheck() {
    if (_checkScheduled) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted) return;
      _checkVisibility();
    });
  }

  void _checkVisibility() {
    if (!widget.active) return;
    final RenderBox? viewport =
        _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewport == null || !viewport.hasSize) return;
    final Rect viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
    if (viewportRect.height <= 0) return;
    for (final SessionCardView card in widget.app.sessions) {
      if (!card.titleNeedsAnimation) continue;
      final String? version = card.title.latestVersionId;
      if (version == null) continue;
      final GlobalKey? key = _itemKeys[card.session.id];
      final RenderBox? box = key?.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final Rect itemRect = box.localToGlobal(Offset.zero) & box.size;
      final Rect visible = itemRect.intersect(viewportRect);
      if (visible.height <= 2) continue;
      _startReveal(card, version);
    }
  }

  void _startReveal(SessionCardView card, String version) {
    final String id = card.session.id;
    final String token = '$id:$version';
    if (_marked.contains(token) || _marking[id] == version) return;
    final EchoMotion motion = EchoMotion.of(context);
    if (motion.reduceMotion) {
      // 减少动态效果：首帧实际可见即完成，不排动画。
      _marking[id] = version;
      unawaited(_complete(id, version));
      return;
    }
    setState(() => _marking[id] = version);
    unawaited(Future<void>.delayed(motion.base).then((_) => _complete(id, version)));
  }

  Future<void> _complete(String sessionId, String version) async {
    if (!mounted) return;
    if (_marking[sessionId] != version) return;
    SessionCardView? current;
    for (final SessionCardView card in widget.app.sessions) {
      if (card.session.id == sessionId) {
        current = card;
        break;
      }
    }
    if (!widget.active ||
        current == null ||
        !current.titleNeedsAnimation ||
        current.title.latestVersionId != version) {
      // 换页、离开或版本变化：不消费旧的首次展示资格；新版本下一帧自行开始。
      if (mounted) setState(() => _marking.remove(sessionId));
      _scheduleCheck();
      return;
    }
    await widget.app.markTitleRevealed(sessionId: sessionId, versionId: version);
    if (!mounted) return;
    setState(() {
      _marking.remove(sessionId);
      _marked.add('$sessionId:$version');
    });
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
    return NotificationListener<ScrollNotification>(
      onNotification: (ScrollNotification _) {
        _scheduleCheck();
        return false;
      },
      child: SingleChildScrollView(
        key: _viewportKey,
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
      ),
    );
  }

  Widget _card(SessionCardView card) {
    final SessionRecord session = card.session;
    final String id = session.id;
    final GlobalKey key = _itemKeys.putIfAbsent(id, () => GlobalKey());
    final bool selected = widget.app.selectedSessionId == id;
    final bool marking = _marking[id] == card.title.latestVersionId;
    final EchoMotion motion = EchoMotion.of(context);
    final ColorScheme colors = Theme.of(context).colorScheme;
    final Widget title = card.titleNeedsAnimation
        ? TweenAnimationBuilder<double>(
            key: ValueKey<String>(
                'title-reveal-$id:${card.title.latestVersionId}:${marking ? 'run' : 'idle'}'),
            tween: Tween<double>(begin: marking ? 0 : 1, end: 1),
            duration: marking ? motion.base : Duration.zero,
            curve: motion.fadeCurve,
            builder: (BuildContext context, double value, Widget? child) =>
                Opacity(
              opacity: value,
              child: Transform.translate(
                offset: Offset(0, (1 - value) * motion.titleShift),
                child: child,
              ),
            ),
            child: Text(card.title.displayTitle,
                maxLines: 2, overflow: TextOverflow.ellipsis),
          )
        : Text(card.title.displayTitle,
            maxLines: 2, overflow: TextOverflow.ellipsis);
    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected ? colors.secondaryContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
        onTap: () => widget.app.selectSession(id),
        title: title,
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