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

  /// 暂停 [pausedFor] 后再播放: >10s 且位置 >4s → 回退 2s, 否则 null(不回退)。
  /// [completed] = 处于 completed 态(回卷重播路径已处理, 不重复回退)。
  static Duration? pauseRewind({
    required Duration pausedFor,
    required Duration position,
    bool completed = false,
  }) {
    if (completed) return null;
    if (pausedFor.inMilliseconds <= resumeRewindGap * 1000) return null;
    if (position <= Duration.zero) return null;
    if (position.inMilliseconds <= resumeRewindMinPos * 1000) return null;
    final target = position - Duration(milliseconds: (resumeRewindAmount * 1000).toInt());
    if (target <= Duration.zero) return null;
    return target;
  }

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
