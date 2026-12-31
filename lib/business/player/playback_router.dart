import 'package:just_audio/just_audio.dart' show ProcessingState;

import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/audio_source_provider.dart';
import 'package:echoread/business/player/resume_rewind.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/main.dart' show player;

/// 三种播放模式（书架 WebDAV、文件夹 WebDAV、百度网盘）的统一命令路由。
///
/// 播放页、迷你条、队列面板、锁屏/耳机都从这里发起切集，避免各入口各自
/// 判断当前音源、各自处理 completed/loading/seek 失败。具体实现由
/// [AudioSourceProviders] 解析出的 [AudioSourceProvider] 承担（WebDAV 与百度
/// 共用同一套调用口径：校验真实队列 → seek/重载 → pause+play → 出声验收 →
/// 失败恢复），普通 just_audio 队列沿用 [WebDavPlayback] 的兜底路径。
class PlaybackRouter {
  PlaybackRouter._();

  static Future<bool> next({bool userInitiated = true}) =>
      skipEpisode(1, userInitiated: userInitiated);

  /// 用户显式拖动进度（播放页进度条 / ±15 秒 / 锁屏进度条）的统一通知：
  /// 重置无操作睡眠定时、清掉全局共享的「暂停回退」基线，并让音源立刻把新位置落盘。
  /// 位置是用户刚选的，恢复播放时不能又被自动回退拉回去。
  static void noteUserSeek(Duration position) {
    WebDavSleepTimer.noteInteraction();
    ResumeRewindTracker.shared.reset();
    for (final provider in AudioSourceProviders.all) {
      provider.noteUserSeek(position);
    }
  }

  static Future<bool> previous({bool userInitiated = true}) =>
      skipEpisode(-1, userInitiated: userInitiated);

  static Future<bool> skipEpisode(int delta, {bool userInitiated = true}) async {
    final provider = AudioSourceProviders.current;
    if (provider != null) return provider.skipEpisode(delta, userInitiated: userInitiated);
    // 其他普通 just_audio 队列：沿用 WebDavPlayback 的非 WebDAV 兜底路径。
    return WebDavPlayback.skipEpisode(delta, userInitiated: userInitiated);
  }

  static Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true}) async {
    final provider = AudioSourceProviders.current;
    if (provider != null) {
      return provider.switchToIndex(index, position: position, userInitiated: userInitiated);
    }
    final sequence = player.sequenceState.sequence;
    if (index < 0 || index >= sequence.length) return false;
    // 用户明确点选某一集 = 用户播放意图：刷新意图时间并清掉睡眠定时的停下标记与回退基线。
    if (userInitiated) {
      WebDavPlayback.noteUserPlay();
      ResumeRewindTracker.shared.reset();
    }
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() => AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    final target = Duration(milliseconds: (position * 1000).round());
    final ok = await PlayerUtils.seekWithResult(target, index: index);
    if (!ok) return false;
    final audible = await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: index,
      verify: true,
      shouldAbort: aborted,
    );
    return audible || aborted();
  }

  /// 播到末尾（completed）后用户点「重播」的统一入口。
  ///
  /// ❗不能所有音源都走 [WebDavPlayback.replayFromStart]：它固定 seek index 0
  /// （WebDAV 队列 = 整本书，回卷即第 1 集），而百度队列是一本书的分集列表，
  /// 固定 seek 0 会把「重播本集」变成「从全书第 1 集重头听」。
  static Future<void> replayCurrent() async {
    final provider = AudioSourceProviders.current;
    if (provider != null) {
      await provider.replayCurrent();
      return;
    }
    // 普通 just_audio 队列：回卷当前集（不是第 0 集），并走统一出声验收。
    final index = player.sequenceState.currentIndex ?? player.currentIndex;
    if (index == null || index < 0) return;
    WebDavPlayback.noteUserPlay();
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() => AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    try {
      if (player.processingState == ProcessingState.completed) {
        await PlayerUtils.pauseWithResult().timeout(const Duration(seconds: 3), onTimeout: () => false);
      }
      if (aborted()) return;
      await PlayerUtils.seekWithResult(Duration.zero, index: index);
    } catch (_) {
      // seek 失败交给下面的出声验收兜底：至少不要静默停住。
    }
    if (aborted()) return;
    await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: index,
      verify: true,
      shouldAbort: aborted,
    );
  }
}
