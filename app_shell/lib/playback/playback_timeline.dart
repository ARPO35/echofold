/// 播放时间轴：原录音绝对采音毫秒与播放器连续毫秒的双向映射。
///
/// 播放计划只包含可验证片段；块间缺口不生成静音，因此映射到缺口时收紧到下一个
/// 可播放片段起点，绝不伪造时长。波形、文字光标与播放位置都使用绝对采音毫秒。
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
  PlaybackTimeline._(this.plan, this._clips, this._playerTotalMs);

  factory PlaybackTimeline(PlaybackPlan plan) {
    final List<_Span> spans = <_Span>[];
    int playerOffset = 0;
    for (int index = 0; index < plan.clips.length; index++) {
      final PlaybackClip clip = plan.clips[index];
      if (clip.durationMs <= 0) continue;
      final int sessionStart = clip.sessionEndMs > clip.sessionStartMs
          ? clip.sessionStartMs
          : plan.startMs + playerOffset;
      final int sessionEnd = clip.sessionEndMs > clip.sessionStartMs
          ? clip.sessionEndMs
          : sessionStart + clip.durationMs;
      spans.add(_Span(index, clip, sessionStart, sessionEnd, playerOffset));
      playerOffset += clip.durationMs;
    }
    return PlaybackTimeline._(plan, spans, playerOffset);
  }

  final PlaybackPlan plan;
  final List<_Span> _clips;
  final int _playerTotalMs;

  bool get isEmpty => _clips.isEmpty;

  /// 播放器连续总时长（不含缺口）。
  int get playerDurationMs => _playerTotalMs;

  /// UI 使用的原始会话时间范围。
  int get startMs => plan.startMs;

  int get endMs => plan.endMs > plan.startMs
      ? plan.endMs
      : _clips.isEmpty
      ? plan.startMs
      : _clips.last.sessionEnd;

  int get sessionDurationMs => endMs > startMs ? endMs - startMs : 0;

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
    if (sessionMs <= _clips.first.sessionStart) {
      return PlaybackLocation(
        clipIndex: _clips.first.planIndex,
        clipMs: _clips.first.clip.startMs,
        sessionMs: _clips.first.sessionStart,
        inGap: sessionMs < _clips.first.sessionStart,
      );
    }
    for (int index = 0; index < _clips.length; index++) {
      final _Span span = _clips[index];
      if (sessionMs < span.sessionStart) {
        return PlaybackLocation(
          clipIndex: span.planIndex,
          clipMs: span.clip.startMs,
          sessionMs: span.sessionStart,
          inGap: true,
        );
      }
      if (sessionMs <= span.sessionEnd) {
        return PlaybackLocation(
          clipIndex: span.planIndex,
          clipMs: span.clip.startMs + (sessionMs - span.sessionStart),
          sessionMs: sessionMs,
          inGap: false,
        );
      }
    }
    final _Span last = _clips.last;
    return PlaybackLocation(
      clipIndex: last.planIndex,
      clipMs: last.clip.endMs,
      sessionMs: last.sessionEnd,
      inGap: sessionMs > last.sessionEnd,
    );
  }

  /// 绝对毫秒吸附到可播放位置；缺口向前跳到下一片段，末尾钳到最后一个片段尾。
  int clampSeekMs(int sessionMs) {
    if (_clips.isEmpty) return startMs;
    final int target = sessionMs.clamp(startMs, endMs);
    return locate(target).sessionMs;
  }

  /// 播放器连续毫秒 → 绝对毫秒；用于位置流。
  int sessionMsForPlayerMs(int playerMs) {
    if (_clips.isEmpty) return startMs;
    final int clamped = playerMs.clamp(0, _playerTotalMs);
    for (final _Span span in _clips) {
      if (clamped <= span.playerStart + span.playerDurationMs) {
        final int within = clamped - span.playerStart;
        return (span.sessionStart + within).clamp(
          span.sessionStart,
          span.sessionEnd,
        );
      }
    }
    return _clips.last.sessionEnd;
  }

  /// 片段起点在播放器连续时间轴上的位置。
  int playerStartForClip(int clipIndex) {
    int cursor = 0;
    for (final _Span span in _clips) {
      if (span.planIndex == clipIndex) return cursor;
      cursor += span.playerDurationMs;
    }
    return cursor;
  }

  /// 当前片段之前的播放器连续时长。
  int playerOffsetFor(PlaybackLocation location) {
    for (final _Span span in _clips) {
      if (span.planIndex == location.clipIndex) {
        return span.playerStart +
            (location.clipMs - span.clip.startMs).clamp(
              0,
              span.playerDurationMs,
            );
      }
    }
    return 0;
  }
}

final class _Span {
  const _Span(
    this.planIndex,
    this.clip,
    this.sessionStart,
    this.sessionEnd,
    this.playerStart,
  );

  final int planIndex;
  final PlaybackClip clip;
  final int sessionStart;
  final int sessionEnd;
  final int playerStart;

  int get playerDurationMs => clip.durationMs;
}
