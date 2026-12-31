import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:just_audio/just_audio.dart' show PlayerState, ProcessingState;

import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/main.dart' show player;

/// 暂停 → 恢复回退的基线追踪器（纯状态，无播放器实例，可直接单测）。
///
/// 全播放器共享同一个实例 [ResumeRewindTracker.shared]：无论 WebDAV 还是百度 /
/// 普通队列，「什么时候暂停、停在哪一集」只在这里存一份。旧实现里 WebDAV 自记
/// `_pausedAt`/`_pausedItemId`、main.dart 另记 `resumeWatchPausedAt`，两套状态机
/// 各自演化导致回退开关与停顿门槛一度不一致。
class ResumeRewindTracker {
  ResumeRewindTracker();

  /// 全局唯一共享的暂停基线。
  static final ResumeRewindTracker shared = ResumeRewindTracker();

  DateTime? _pausedAt;
  String? _pausedItemId;

  DateTime? get pausedAt => _pausedAt;
  String? get pausedItemId => _pausedItemId;

  /// 记录一次真实暂停：同一集内的重复 ready 事件保留首次暂停时刻，换集后重新计时。
  void notePaused({required DateTime now, String? itemId}) {
    if (_pausedAt == null || _pausedItemId != itemId) {
      _pausedAt = now;
    }
    _pausedItemId = itemId;
  }

  /// 冷启恢复队列时用「上次进度落盘时刻」预置暂停基线（还没暂停也可能已有基线）。
  void restoreBaseline({DateTime? pausedAt, String? itemId}) {
    _pausedAt = pausedAt;
    _pausedItemId = itemId;
  }

  /// 作废暂停基线：用户拖动进度、手动切集、跳转书签或明确回卷重播后调用。
  void reset() {
    _pausedAt = null;
    _pausedItemId = null;
  }

  /// 一次性消费暂停基线：仅在暂停条目与当前条目 [itemId] 一致时返回停顿时长，
  /// 无论是否命中都会清空基线（基线只能用一次，不能叠加到下一次恢复上）。
  Duration? consumePause({required DateTime now, String? itemId}) {
    final at = _pausedAt;
    if (at == null || _pausedItemId != itemId) {
      reset();
      return null;
    }
    reset();
    return now.difference(at);
  }
}

/// 非 WebDAV 队列（百度、普通 just_audio）的暂停 → 恢复状态分发器。
///
/// WebDAV 因依赖内嵌章节起点（其私有 `_currentChapterStart`）、内部连播 pause 豁免窗等
/// 状态，在自身 `trackState` 内用同一个 [ResumeRewindTracker.shared] 完成回退；
/// 其余队列统一从这里走，两边共用 [PlaybackPolicy.resumeRewindTarget] 纯策略。
class ResumeRewindCoordinator {
  ResumeRewindCoordinator._();

  static final ResumeRewindTracker _shared = ResumeRewindTracker.shared;
  static bool _wasPlaying = false;

  /// 清掉「非 WebDAV 上次是否在播」与共享暂停基线（测试隔离用）。
  @visibleForTesting
  static void resetForTesting() {
    _shared.reset();
    _wasPlaying = false;
  }

  /// 外部显式清除暂停回退基线（拖动进度 / 切集 / 跳转位置时）。
  static void resetBaseline() => _shared.reset();

  /// 非 WebDAV 队列的播放器状态节拍：稳定暂停记基线，恢复播放按统一曲线回退一次。
  ///
  /// 可选参数供纯逻辑单测注入；生产调用全部走默认值（读全局播放器与 prefs）。
  static void trackState(
    PlayerState state, {
    DateTime Function()? clock,
    Duration? position,
    String? itemId,
    void Function(Duration target)? onSeek,
  }) {
    final nowFn = clock ?? DateTime.now;
    final playing = state.playing;
    if (playing == _wasPlaying) return;
    _wasPlaying = playing;
    final effectiveItemId = itemId ?? PlayerUtils.getCurrentMediaItem()?.id;

    if (!playing) {
      // 只在 ready 稳定暂停态记基线：loading/buffering/idle 过渡不是用户停顿。
      if (state.processingState == ProcessingState.ready) {
        _shared.notePaused(now: nowFn(), itemId: effectiveItemId);
      }
      return;
    }

    // 基线与打断时长都无条件消费一次，杜绝残留到下一次播放才触发。
    final pausedFor = _shared.consumePause(now: nowFn(), itemId: effectiveItemId);
    final interruptionFor = AudioRouteGuard.consumeInterruptionDuration();
    if (!WebDavPrefs.autoRewind) return;
    if (state.processingState == ProcessingState.idle ||
        state.processingState == ProcessingState.completed) {
      return;
    }

    final pos = position ?? player.position;
    final target = PlaybackPolicy.resumeRewindTarget(
      pausedFor: pausedFor,
      interruptedFor: interruptionFor,
      position: pos,
      minPause: WebDavPrefs.rewindThreshold,
      maxInterval: Duration(seconds: WebDavPrefs.rewindSeconds),
    );
    if (target == null) return;
    final seekFn = onSeek;
    if (seekFn != null) {
      seekFn(target);
    } else {
      unawaited(PlayerUtils.seek(target));
    }
    LogUtils.log('PLAYER', 'resume rewind to ${target.inSeconds}s after ${(pausedFor ?? interruptionFor ?? Duration.zero).inSeconds}s pause');
  }
}
