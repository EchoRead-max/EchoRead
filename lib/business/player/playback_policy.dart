import 'package:just_audio/just_audio.dart';

/// 「上一集」动作: 已听够久回本集开头, 否则真切上一集。
enum PrevAction { replay, previous }

/// 播放链行为不变量的纯规则层：
/// 全部决策提取成无 IO、无播放器实例的纯函数——每一个都能直接单测,
/// 审计结论(五轮修复积累)固化在这里, 不再散落在播放链各处。
///
/// 各调用方只负责 IO(seek/pause/落盘), 判断一律走本层。
class PlaybackPolicy {
  PlaybackPolicy._();

  // ------------------------------------------------------------ 边界常量

  /// 「上一集」在本集已听超过该秒数 → 先回本集开头, ≤该值才真切上一集。
  static const double prevReplayThreshold = 5;

  /// 暂停超过该秒数后再播放 → 回退 2 秒找回语境。
  static const double resumeRewindGap = 10;

  /// 回退量(秒)。
  static const double resumeRewindAmount = 2;

  /// 位置小于该值不回退(片头附近回退无意义还会倒到负)。
  static const double resumeRewindMinPos = 4;

  /// 片尾武装保护(秒): 起播点距末尾不足该值 → 本次禁用片尾跳过。
  static const double outroArmedGuard = 1.5;

  /// prev 决策: 已听 >5s → 回本集开头(replay); ≤5s → 切上一集(previous)。
  /// [index] 当前集下标, [position] 当前位置, [isFirst] 是否第 0 集。
  static PrevAction prevAction({
    required int delta,
    required int index,
    required Duration position,
  }) {
    if (delta >= 0) return PrevAction.previous;
    if (index == 0) return PrevAction.replay;
    if (position.inMilliseconds > (prevReplayThreshold * 1000).round()) {
      return PrevAction.replay;
    }
    return PrevAction.previous;
  }

  /// 暂停 [pausedFor] 后再播放: >10s 且位置 >4s 时按 Smart Rewind 曲线回退
  ///（短停顿保底 2s，长停顿按四次方缓出向 [maxInterval] 靠近），否则 null。
  /// [completed] = 处于 completed 态(回卷重播路径已处理, 不重复回退)。
  static Duration? pauseRewind({
    required Duration pausedFor,
    required Duration position,
    bool completed = false,
    Duration maxInterval = const Duration(seconds: 10),
    Duration? chapterStart,
    Duration minPause = const Duration(seconds: 10),
  }) {
    if (completed) return null;
    if (pausedFor.inMilliseconds <= minPause.inMilliseconds) return null;
    if (position <= Duration.zero) return null;
    if (position.inMilliseconds <= resumeRewindMinPos * 1000) return null;
    final target = smartRewindTarget(
      pausedFor: pausedFor,
      position: position,
      chapterStart: chapterStart,
      maxInterval: maxInterval,
    );
    if (target == null || target <= Duration.zero) return null;
    return target;
  }

  /// Smart Rewind（参考开源 BookPlayer `PlayerManager.smartRewind` 的非线性曲线）：
  /// * 饱和时长 [saturation]（默认 1 小时）：`delta = min(pausedFor, saturation) / saturation`；
  /// * 四次方缓出 `ease = 1 - (1 - delta)^4`：停顿越久回退增长越快，越接近上限越平缓；
  /// * 回退量夹在 `[minRewind, maxInterval]`，且**不超过本章/文件可退空间**（有
  ///   [chapterStart] 时不越过本章起点）与**不超过实际暂停时长**；
  /// * 计算结果 < 0.1s（含停在章末边界只超章首零点几秒的情况）返回 null 不 seek。
  static Duration? smartRewindTarget({
    required Duration pausedFor,
    required Duration position,
    Duration? chapterStart,
    Duration maxInterval = const Duration(seconds: 10),
    Duration minRewind = const Duration(seconds: 2),
    Duration saturation = const Duration(hours: 1),
  }) {
    if (pausedFor <= Duration.zero || position <= Duration.zero) return null;
    final posMs = position.inMilliseconds;
    final floorMs = chapterStart != null && chapterStart > Duration.zero
        ? chapterStart.inMilliseconds
        : 0;
    if (posMs <= floorMs) return null;
    final timeInChapterMs = posMs - floorMs;
    final satMs = saturation.inMilliseconds > 0 ? saturation.inMilliseconds : const Duration(hours: 1).inMilliseconds;
    final deltaMs = pausedFor.inMilliseconds > satMs ? satMs : pausedFor.inMilliseconds;
    final delta = deltaMs / satMs;
    final inv = 1.0 - delta;
    final easeOutQuart = 1.0 - inv * inv * inv * inv;
    var rewindMs = (easeOutQuart * maxInterval.inMilliseconds).round();
    if (rewindMs < minRewind.inMilliseconds) rewindMs = minRewind.inMilliseconds;
    if (rewindMs > timeInChapterMs) rewindMs = timeInChapterMs;
    if (rewindMs > pausedFor.inMilliseconds) rewindMs = pausedFor.inMilliseconds;
    if (rewindMs < 100) return null;
    return Duration(milliseconds: posMs - rewindMs);
  }

  /// 打断分档回退（参考 Storii `audio_handler.dart`）：
  /// 打断超过 [longThreshold]（默认 30s，如来电/长时间电话）用 [longSkip]（30s），
  /// 否则用 [shortSkip]（5s）；同样不越过本章/文件开头。< 0.1s 返回 null。
  static Duration? interruptionRewindTarget({
    required Duration interruptedFor,
    required Duration position,
    Duration? chapterStart,
    Duration shortSkip = const Duration(seconds: 5),
    Duration longSkip = const Duration(seconds: 30),
    Duration longThreshold = const Duration(seconds: 30),
  }) {
    if (interruptedFor <= Duration.zero || position <= Duration.zero) return null;
    final skip = longSkip > Duration.zero &&
            longThreshold > Duration.zero &&
            interruptedFor > longThreshold
        ? longSkip
        : shortSkip;
    if (skip <= Duration.zero) return null;
    final floorMs = chapterStart != null && chapterStart > Duration.zero
        ? chapterStart.inMilliseconds
        : 0;
    var rewindMs = skip.inMilliseconds;
    final availableMs = position.inMilliseconds - floorMs;
    if (rewindMs > availableMs) rewindMs = availableMs;
    if (rewindMs < 100) return null;
    return Duration(milliseconds: position.inMilliseconds - rewindMs);
  }

  /// 统一的「恢复播放回退」决策（WebDAV 与非 WebDAV 共用同一入口，避免口径漂移）：
  /// * [interruptedFor] 非空（来电/音频打断后自动续播）→ 打断分档回退；
  /// * 否则按 [pausedFor] 停顿走 Smart Rewind 曲线（门槛 [minPause]、上限 [maxInterval]）；
  /// * [completed] 回卷重播路径不重复回退。
  static Duration? resumeRewindTarget({
    required Duration position,
    Duration? pausedFor,
    Duration? interruptedFor,
    Duration minPause = const Duration(seconds: 10),
    Duration maxInterval = const Duration(seconds: 10),
    Duration? chapterStart,
    bool completed = false,
  }) {
    if (completed) return null;
    if (interruptedFor != null) {
      return interruptionRewindTarget(
        interruptedFor: interruptedFor,
        position: position,
        chapterStart: chapterStart,
      );
    }
    if (pausedFor == null) return null;
    return pauseRewind(
      pausedFor: pausedFor,
      position: position,
      maxInterval: maxInterval,
      chapterStart: chapterStart,
      minPause: minPause,
    );
  }

  /// completed 时睡眠定时是否阻断自动连播：章末定时已武装，或定时器已收尾停播。
  /// WebDAV 与百度的具体收尾动作（落盘 / 通知定时器）各自保留，阻断规则共用这一条。
  static bool blocksCompletedAdvance({
    required bool chapterEndArmed,
    required bool stoppedByTimer,
  }) =>
      chapterEndArmed || stoppedByTimer;

  /// 片尾跳过武装: 本集见过的最小位置 [startPos] 已落片尾窗口内(留
  /// [guard] 保护)→ 本次禁用。startPos == 0(正常起播)恒武装;
  /// duration 未知(duration==null)按武装处理(无信息不冒险)。
  static bool outroArmed({
    required Duration startPos,
    required Duration? duration,
    required Duration outro,
  }) {
    if (startPos <= Duration.zero) return true;
    if (duration == null || duration <= Duration.zero) return true;
    final guardMs = (outroArmedGuard * 1000).round();
    return (duration - startPos).inMilliseconds > outro.inMilliseconds + guardMs;
  }

  /// completed 后下一集下标: loop.one → null(平台原生单曲循环不会 completed,
  /// 这里是兜底); 顺序播 → index+1; 循环全部 → 回 0; 末集 → null(停)。
  /// ❗不依赖 player.hasNext(completed 态它经常误报 false)。
  static int? nextIndexAfterComplete({
    required int? currentIndex,
    required int sequenceLength,
    required LoopMode loopMode,
  }) {
    if (loopMode == LoopMode.one) return null;
    if (currentIndex == null || sequenceLength <= 0) return null;
    if (currentIndex + 1 < sequenceLength) return currentIndex + 1;
    if (loopMode == LoopMode.all && sequenceLength > 1) return 0;
    return null;
  }

  /// 用户意图判定：在 [eventAt]（错误/放弃时刻）之后主动按过暂停、且没有
  /// 再按过播放 → 自动恢复必须让位。任一时间戳缺失按「无意图」处理。
  static bool userPausedSince({
    required DateTime? pauseAt,
    required DateTime? playAt,
    required DateTime? eventAt,
  }) {
    if (pauseAt == null) return false;
    if (eventAt != null && pauseAt.isBefore(eventAt)) return false;
    if (playAt != null && !playAt.isBefore(pauseAt)) return false;
    return true;
  }
}
