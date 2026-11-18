/// 进程内阅读上下文：当前会话、阅读模式、锚点与逐段手动目标层。
///
/// 只存在于当前进程：换会话立即清空，重启后从持久投影重新开始。锁只影响页面
/// 呈现，不写数据库；因此 L1 未完成、L2 成功、L3 进行中与失败回退仍由持久投影
/// 决定可见层，手动层只覆盖锁定的段。
library;

import '../../app/app_contract.dart';
import '../../domain/models.dart';

/// 一段的手动展开锁。
final class ReaderLock {
  const ReaderLock(this.segmentId, this.targetLayer);

  final String segmentId;
  final SemanticLayer targetLayer;
}

final class ReaderContext {
  String? _sessionId;
  ReadingMode _mode = ReadingMode.followBottom;
  String? _anchorSegmentId;
  double? _anchorOffset;
  final Map<String, SemanticLayer> _locks = <String, SemanticLayer>{};

  String? get sessionId => _sessionId;

  ReadingMode get mode => _mode;

  String? get anchorSegmentId => _anchorSegmentId;

  double? get anchorOffset => _anchorOffset;

  Map<String, SemanticLayer> get locks => Map.unmodifiable(_locks);

  bool get hasLocks => _locks.isNotEmpty;

  /// 切换会话时清空所有进程内状态；同一会话重复设置不清空。
  void setSession(String? sessionId) {
    if (sessionId == _sessionId) return;
    _sessionId = sessionId;
    _mode = ReadingMode.followBottom;
    _anchorSegmentId = null;
    _anchorOffset = null;
    _locks.clear();
  }

  void setFreeReading(bool free) {
    _mode = free ? ReadingMode.freeReading : ReadingMode.followBottom;
  }

  /// 由阅读组件报告当前稳定锚点；仅作为切页/重建时的手势上下文。
  void setAnchor(String segmentId, double offset) {
    _anchorSegmentId = segmentId;
    _anchorOffset = offset;
  }

  SemanticLayer? targetFor(String segmentId) => _locks[segmentId];

  void lock(String segmentId, SemanticLayer targetLayer) {
    _locks[segmentId] = targetLayer;
  }

  void unlock(String segmentId) {
    _locks.remove(segmentId);
  }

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

  /// 双击解除锁并回到当前最深有效层。
  void collapse(String segmentId) => _locks.remove(segmentId);

  /// 对持久投影应用手动锁：目标层有有效文字时覆盖可见层，否则沿用投影。
  SegmentView apply(SegmentView view) {
    final SemanticLayer? target = _locks[view.segment.id];
    if (target == null || view.isGap) return view;
    final String? text = switch (target) {
      SemanticLayer.l3 => view.l3Text,
      SemanticLayer.l2 => view.l2Text,
      SemanticLayer.l1 => view.l1Text,
      SemanticLayer.l0 => view.l0Text,
    };
    if (text == null || text.isEmpty) {
      // 锁定的目标层暂时没有有效产物：失败回退交给投影，但保留锁，
      // 以便新产物到达后仍停在用户选择的最短档。
      return _withLock(view, manual: false);
    }
    return SegmentView(
      segment: view.segment,
      l0Text: view.l0Text,
      l1Text: view.l1Text,
      l2Text: view.l2Text,
      l3Text: view.l3Text,
      visibleText: text,
      visibleLayer: target,
      isFolded: target.level >= SemanticLayer.l2.level,
      manualExpanded: true,
      pendingProcessing: view.pendingProcessing,
      processingFailed: view.processingFailed,
      rerecognizing: view.rerecognizing,
      rerecognitionFailure: view.rerecognitionFailure,
      speakerLabels: view.speakerLabels,
      speakerIds: view.speakerIds,
      speakerManual: view.speakerManual,
    );
  }

  static SegmentView _withLock(SegmentView view, {required bool manual}) =>
      SegmentView(
        segment: view.segment,
        l0Text: view.l0Text,
        l1Text: view.l1Text,
        l2Text: view.l2Text,
        l3Text: view.l3Text,
        visibleText: view.visibleText,
        visibleLayer: view.visibleLayer,
        isFolded: view.isFolded,
        manualExpanded: manual,
        pendingProcessing: view.pendingProcessing,
        processingFailed: view.processingFailed,
        rerecognizing: view.rerecognizing,
        rerecognitionFailure: view.rerecognitionFailure,
        speakerLabels: view.speakerLabels,
        speakerIds: view.speakerIds,
        speakerManual: view.speakerManual,
      );
}