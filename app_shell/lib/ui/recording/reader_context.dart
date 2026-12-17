/// 进程内阅读上下文：当前会话与逐段手动目标层。
library;

import '../../app/app_contract.dart';
import '../../domain/models.dart';

final class ReaderContext {
  String? _sessionId;
  final Map<String, SemanticLayer> _locks = <String, SemanticLayer>{};

  String? get sessionId => _sessionId;

  void setSession(String? sessionId) {
    if (sessionId == _sessionId) return;
    _sessionId = sessionId;
    _locks.clear();
  }

  SemanticLayer? targetFor(String segmentId) => _locks[segmentId];
  void lock(String segmentId, SemanticLayer targetLayer) => _locks[segmentId] = targetLayer;
  void unlock(String segmentId) => _locks.remove(segmentId);

  /// 单击在已锁定的目标层上继续向上展开，未锁定时从当前有效最深档开始。
  SemanticLayer? expandFrom(String segmentId, SemanticLayer effectiveLayer) {
    final SemanticLayer current = _locks[segmentId] ?? effectiveLayer;
    final SemanticLayer? next = switch (current) {
      SemanticLayer.l3 => SemanticLayer.l2,
      SemanticLayer.l2 => SemanticLayer.l1,
      SemanticLayer.l1 || SemanticLayer.l0 => null,
    };
    if (next == null) return current;
    _locks[segmentId] = next;
    return next;
  }

  /// 对持久投影应用手动锁：目标层有有效文字时覆盖可见层，否则沿用投影。
  SegmentView apply(SegmentView view) {
    final SemanticLayer? target = _locks[view.segment.id];
    if (target == null || view.isGap) return view;
    final String? text = switch (target) {
      SemanticLayer.l3 => view.l3Text,
      SemanticLayer.l2 => view.l2Text,
      SemanticLayer.l1 => view.l1Text,
      SemanticLayer.l0 => view.effectiveL0Text ?? view.l0Text,
    };
    final bool hasText = text != null && text.isNotEmpty;
    return SegmentView(
      segment: view.segment,
      l0Text: view.l0Text,
      l1Text: view.l1Text,
      l2Text: view.l2Text,
      l3Text: view.l3Text,
      effectiveL0Text: view.effectiveL0Text,
      visibleText: hasText ? text : view.visibleText,
      visibleLayer: hasText ? target : view.visibleLayer,
      isFolded: hasText ? target.level >= SemanticLayer.l2.level : view.isFolded,
      manualExpanded: hasText,
      pendingProcessing: view.pendingProcessing,
      processingFailed: view.processingFailed,
      rerecognizing: view.rerecognizing,
      rerecognitionFailure: view.rerecognitionFailure,
    );
  }
}
