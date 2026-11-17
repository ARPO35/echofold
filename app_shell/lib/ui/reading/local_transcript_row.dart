import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_contract.dart';
import '../motion/echo_motion.dart';

/// 只开放已经接通的本地动作，不复用尚未装配的应用级菜单。
class LocalTranscriptRow extends StatelessWidget {
  const LocalTranscriptRow({super.key, required this.segment, required this.controller});
  final SegmentView segment;
  final LocalTranscriptActions controller;

  Future<void> _rename(BuildContext context, String id) async {
    final editor = TextEditingController(text: controller.speakers[id]);
    final name = await showEchoDialog<String>(context: context, builder: (context) => AlertDialog(
      title: const Text('说话人改名'),
      content: TextField(controller: editor, autofocus: true, decoration: const InputDecoration(labelText: '显示名称')),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: () { if (editor.text.trim().isNotEmpty) Navigator.pop(context, editor.text.trim()); }, child: const Text('保存'))]));
    // 对话框退出动画仍可能访问 controller，延至下一帧释放。
    WidgetsBinding.instance.addPostFrameCallback((_) => editor.dispose());
    if (name != null) await controller.renameSpeaker(id, name);
  }

  Future<void> _assign(BuildContext context) async {
    final selected = await showEchoDialog<String>(context: context, builder: (context) => SimpleDialog(
      title: const Text('纠正本段归属'),
      children: [
        const Padding(padding: EdgeInsets.all(16), child: Text('作用于整段音频范围，不拆分逐词归属；人工纠正优先。')),
        SimpleDialogOption(onPressed: () => Navigator.pop(context, ''), child: const Text('待确认')),
        SimpleDialogOption(onPressed: () => Navigator.pop(context, '__OVERLAP__'), child: const Text('重叠')),
        for (final entry in controller.speakers.entries)
          SimpleDialogOption(onPressed: () => Navigator.pop(context, entry.key), child: Text(entry.value)),
      ]));
    if (selected != null) await controller.assignSpeaker(segment.segment.id, selected.isEmpty ? null : selected);
  }

  Future<void> _menu(BuildContext context) async {
    final action = await showModalBottomSheet<String>(context: context, builder: (context) => SafeArea(child: Column(
      mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: const Text('重新识别'), enabled: !segment.rerecognizing,
          onTap: () => Navigator.pop(context, 'recognize')),
        ListTile(title: const Text('查看原始证据'), onTap: () => Navigator.pop(context, 'source')),
      ])));
    if (action == 'recognize') await controller.rerecognizeSegment(segment.segment.id);
    if (action == 'source' && context.mounted) {
      await showEchoDialog<void>(context: context, builder: (context) => AlertDialog(title: const Text('原始 L0（不可变）'),
        content: SelectableText(segment.l0Text), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭'))]));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return GestureDetector(onLongPress: () => unawaited(_menu(context)), child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 12), child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!segment.isGap) Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          for (final id in segment.speakerIds)
            ActionChip(label: Text(controller.speakers[id] ?? id), tooltip: '说话人改名', onPressed: () => unawaited(_rename(context, id))),
          for (final label in segment.speakerLabels.where((label) => !segment.speakerIds.any((id) => (controller.speakers[id] ?? id) == label)))
            Chip(label: Text(label)),
          if (segment.speakerLabels.length > 1) const Text('混合音频 · 无逐词归属'),
          if (segment.speakerManual) const Text('人工纠正'),
          IconButton(tooltip: '纠正说话人', icon: const Icon(Icons.edit_outlined), onPressed: () => unawaited(_assign(context))),
        ]),
        Text(segment.visibleText, textAlign: segment.isGap && segment.visibleText == '...' ? TextAlign.center : TextAlign.start),
        if (segment.rerecognizing) const LinearProgressIndicator(),
        if (segment.rerecognitionFailure != null) Text(segment.rerecognitionFailure!.message, style: TextStyle(color: colors.error)),
      ])));
  }
}
