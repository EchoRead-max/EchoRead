import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:just_audio/just_audio.dart' show PlayerException, PlayerState;

import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/player/resume_rewind.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';

/// 音源统一接口：WebDAV（书架 / 文件夹）与百度网盘各自实现这一组语义，
/// 上层（路由、锁屏、队列面板、启动恢复、后台任务）只依赖本接口，不再到处写
/// `WebDavPlayback.isCurrentSource ? ... : BaiduPlayback...` 的分支。
///
/// 实现类都是无状态适配器：真正的状态仍由 [WebDavPlayback] / [BaiduPlayback]
/// 的静态成员持有，这里只做「同一件事在两套音源上的统一入口」。
abstract class AudioSourceProvider {
  const AudioSourceProvider();

  /// 来源标识，与 MediaItem.extras['sourceType'] 口径一致。
  String get sourceType;

  /// 当前播放器队列是否属于本音源。
  bool get isCurrentSource;

  /// 当前正在播放 / 加载的媒体条目（不属于本音源时为 null）。
  MediaItem? get currentItem;

  /// 切到上一集 / 下一集（delta 为 ±1）。
  /// [userInitiated] 为 false（如片尾自动跳过）时不刷新用户播放意图与睡眠无操作计时。
  Future<bool> skipEpisode(int delta, {bool userInitiated = true});

  /// 切到当前队列的指定下标（[position] 为秒；[userInitiated] 语义同 [skipEpisode]）。
  Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true});

  /// 播到末尾后重播（WebDAV = 整本回卷；百度 = 重播当前集）。
  Future<void> replayCurrent();

  /// 用户显式拖动进度：重置回退基线并立即落盘。
  void noteUserSeek(Duration position);

  /// 每秒进度节拍：本音源的节流进度落盘与自动预取（跨源片头片尾跳过由注册表统一触发一次）。
  void onPositionTick(Duration position);

  /// 播放器状态变化（播放 / 暂停 / completed）。
  void trackState(PlayerState state);

  /// 播放出错：本音源能接管恢复时返回 true，上层不再弹错。
  bool handleError(PlayerException error);

  /// 把未落盘的进度/状态立即写盘（切后台 / 退出前）。
  Future<void> flush();
}

/// WebDAV 音源适配器（书架 + 文件夹两种 WebDAV 播放模式共用）。
class WebDavAudioSourceProvider extends AudioSourceProvider {
  const WebDavAudioSourceProvider();

  @override
  String get sourceType => WebDavPlayback.sourceType;

  @override
  bool get isCurrentSource => WebDavPlayback.isCurrentSource;

  @override
  MediaItem? get currentItem => WebDavPlayback.currentItem;

  @override
  Future<bool> skipEpisode(int delta, {bool userInitiated = true}) =>
      WebDavPlayback.skipEpisode(delta, userInitiated: userInitiated);

  @override
  Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true}) =>
      WebDavPlayback.switchToIndex(index, position: position, userInitiated: userInitiated);

  @override
  Future<void> replayCurrent() => WebDavPlayback.replayFromStart();

  @override
  void noteUserSeek(Duration position) => WebDavPlayback.noteUserSeek(position);

  @override
  void onPositionTick(Duration position) {
    // handlePositionTick 内部按 extras['sourceType'] 过滤并自行判断 loading/切集保护。
    final map = PlayerUtils.getCurrentExtraMap();
    if (map != null) WebDavPlayback.handlePositionTick(map, position);
  }

  @override
  void trackState(PlayerState state) => WebDavPlayback.trackState(state);

  @override
  bool handleError(PlayerException error) => WebDavPlayback.handleError(error);

  @override
  Future<void> flush() => WebDavPlayback.flush();
}

/// 百度网盘音源适配器。
class BaiduAudioSourceProvider extends AudioSourceProvider {
  const BaiduAudioSourceProvider();

  @override
  String get sourceType => BaiduPlayback.sourceType;

  @override
  bool get isCurrentSource => BaiduPlayback.isCurrentSource;

  @override
  MediaItem? get currentItem => BaiduPlayback.currentItem;

  @override
  Future<bool> skipEpisode(int delta, {bool userInitiated = true}) =>
      BaiduPlayback.skipEpisode(delta, userInitiated: userInitiated);

  @override
  Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true}) =>
      BaiduPlayback.switchToIndex(index, position: position, userInitiated: userInitiated);

  @override
  Future<void> replayCurrent() => BaiduPlayback.replayCurrent();

  @override
  void noteUserSeek(Duration position) => BaiduPlayback.noteUserSeek();

  @override
  void onPositionTick(Duration position) {
    // 百度源没有 WebDAV 的 map 体系，按 5 秒节流补存当前位置（saveProgress 内部
    // 严格校验当前源/队列/条目，非百度源立即返回）；预取窗口由 BaiduCacheManager
    // 的换集监听推进，无需在每秒节拍里重复触发。
    BaiduPlayback.saveProgress();
  }

  @override
  void trackState(PlayerState state) => BaiduPlayback.trackState(state);

  @override
  bool handleError(PlayerException error) => BaiduPlayback.handleError(error);

  @override
  Future<void> flush() => BaiduPlayback.flush();
}

/// 音源注册表：所有已知音源与「当前音源」的统一查询入口。
class AudioSourceProviders {
  AudioSourceProviders._();

  static const WebDavAudioSourceProvider webdav = WebDavAudioSourceProvider();
  static const BaiduAudioSourceProvider baidu = BaiduAudioSourceProvider();

  /// 全部已接入的音源（顺序即错误接管 / 状态分发的优先顺序）。
  static const List<AudioSourceProvider> all = [webdav, baidu];

  /// 当前播放器队列所属的音源；不属于任何已知音源（普通 just_audio 队列、
  /// 队列为空）时返回 null。
  static AudioSourceProvider? get current {
    for (final provider in all) {
      if (provider.isCurrentSource) return provider;
    }
    return null;
  }

  /// 当前音源；没有匹配时退回 WebDAV（普通 just_audio 队列沿用其兜底路径）。
  static AudioSourceProvider get currentOrWebDav => current ?? webdav;

  /// 按媒体条目识别所属音源：WebDAV 看 extras['sourceType']，百度看 id 前缀。
  static AudioSourceProvider? forItem(MediaItem? item) {
    if (item == null) return null;
    if (item.extras?['sourceType'] == webdav.sourceType) return webdav;
    if (item.id.startsWith('baidu_')) return baidu;
    return null;
  }

  /// 按当前播放条目的 tag 识别音源（tag 不是 MediaItem 时为 null）。
  static AudioSourceProvider? forTag(Object? tag) =>
      tag is MediaItem ? forItem(tag) : null;

  /// 让所有音源依次尝试接管播放错误；任一接管即返回 true。
  static bool handleError(PlayerException error) {
    for (final provider in all) {
      if (provider.handleError(error)) return true;
    }
    return false;
  }

  /// 把播放器状态分发给所有音源（各自只处理属于自己的条目），并统一驱动
  /// 非 WebDAV 队列的暂停恢复回退（与 WebDAV 共用同一个 ResumeRewindTracker.shared）。
  static void trackState(PlayerState state) {
    for (final provider in all) {
      provider.trackState(state);
    }
    if (!webdav.isCurrentSource) {
      ResumeRewindCoordinator.trackState(state);
    }
  }

  /// 每秒进度节拍统一入口：片头片尾自动跳过跨源共用（只调一次），再分发给
  /// 各音源做自身的节流落盘与自动缓存预取，替代过去 main.dart 里的手写分支。
  static void handlePositionTick(Duration position) {
    final map = PlayerUtils.getCurrentExtraMap();
    if (map != null) {
      WebDavPlayback.maybeAutoSkip(map, position);
    }
    for (final provider in all) {
      provider.onPositionTick(position);
    }
  }

  /// 把所有音源未落盘的状态立即写盘。
  static Future<void> flushAll() async {
    await Future.wait(all.map((provider) => provider.flush()));
  }
}
