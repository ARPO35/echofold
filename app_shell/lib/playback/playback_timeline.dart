/// 播放时间轴：原录音绝对采音毫秒与播放器连续毫秒的双向映射。
/// 块间缺口不生成静音；映射到缺口时收紧到下一个可播放片段起点。
library;

import 'playback_planner.dart';

/// 某绝对毫秒在播放计划中的落点。
final class PlaybackLocation {
  const PlaybackLocation({
    required this.clipIndex,
    required this.clipMs,
    required this.sessionMs,
    required this.inGap,
  });

  final int clipIndex;
  /// 片段内偏移毫秒，直接交给播放器 seek。
  final int clipMs;
  final int sessionMs;
  final bool inGap;
}

/// 只读时间轴；片段按原录音顺序排列。
final class PlaybackTimeline {
  PlaybackTimeline._(this.plan, this._clips);

  factory PlaybackTimeline(PlaybackPlan plan) {
    final List<_Span> spans = <_Span>[];
    int playerOffset = 0;
    for (int index = 0; index < plan.clips.length; index++) {
      final PlaybackClip clip = plan.clips[index];
      if (clip.durationMs <= 0) continue;
      final bool hasSession = clip.sessionEndMs > clip.sessionStartMs;
      final int sessionStart = hasSession
          ? clip.sessionStartMs
          : plan.startMs + playerOffset;
      final int sessionEnd = hasSession
          ? clip.sessionEndMs
          : sessionStart + clip.durationMs;
      spans.add(_Span(index, clip, sessionStart, sessionEnd));
      playerOffset += clip.durationMs;
    }
    return PlaybackTimeline._(plan, spans);
  }

  final PlaybackPlan plan;
  final List<_Span> _clips;

  bool get isEmpty => _clips.isEmpty;
  int get startMs => plan.startMs;
  int get endMs => plan.endMs > plan.startMs
      ? plan.endMs
      : _clips.isEmpty
      ? plan.startMs
      : _clips.last.sessionEnd;
  int get firstPlayableMs =>
      _clips.isEmpty ? startMs : _clips.first.sessionStart;
  int get lastPlayableMs => _clips.isEmpty ? startMs : _clips.last.sessionEnd;

  /// 绝对毫秒定位到片段。落在缺口时返回下一个可播放片段起点（没有则收在末尾）。
  PlaybackLocation locate(int sessionMs) {
    if (_clips.isEmpty) {
      return PlaybackLocation(
        clipIndex: 0,
        clipMs: 0,
        sessionMs: startMs,
        inGap: true,
      );
    }
    final _Span first = _clips.first;
    if (sessionMs <= first.sessionStart) {
      return _at(
        first,
        first.clip.startMs,
        first.sessionStart,
        sessionMs < first.sessionStart,
      );
    }
    for (final _Span span in _clips) {
      if (sessionMs < span.sessionStart) {
        return _at(span, span.clip.startMs, span.sessionStart, true);
      }
      if (sessionMs <= span.sessionEnd) {
        return _at(
          span,
          span.clip.startMs + (sessionMs - span.sessionStart),
          sessionMs,
          false,
        );
      }
    }
    final _Span last = _clips.last;
    return _at(
      last,
      last.clip.endMs,
      last.sessionEnd,
      sessionMs > last.sessionEnd,
    );
  }

  PlaybackLocation _at(_Span span, int clipMs, int sessionMs, bool inGap) =>
      PlaybackLocation(
        clipIndex: span.planIndex,
        clipMs: clipMs,
        sessionMs: sessionMs,
        inGap: inGap,
      );

  /// 绝对毫秒吸附到可播放位置；缺口向前跳到下一片段，末尾钳到最后一个片段尾。
  int clampSeekMs(int sessionMs) {
    if (_clips.isEmpty) return startMs;
    return locate(sessionMs.clamp(startMs, endMs)).sessionMs;
  }
}

final class _Span {
  const _Span(this.planIndex, this.clip, this.sessionStart, this.sessionEnd);

  final int planIndex;
  final PlaybackClip clip;
  final int sessionStart;
  final int sessionEnd;
}
