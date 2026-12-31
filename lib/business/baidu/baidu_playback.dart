import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/foundation.dart' show visibleForTesting, VoidCallback;
import 'package:just_audio/just_audio.dart';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/player/resume_rewind.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_dlink_cache.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/main.dart' show player, eventBus;

part 'baidu_playback_recovery_part.dart';

/// 百度冷启恢复结果：调用方据此决定是否清理「上次在听」记录。
enum BaiduResumeOutcome {
  /// 已装载队列（是否自动出声由 autoPlay/用户暂停/睡眠定时守卫决定）。
  resumed,

  /// 离线且没有任何可用缓存：暂时恢复不了，记录必须保留，等回网再继续。
  offlineNoCache,

  /// 记录缺失/损坏/无有效条目：记录无效，可以清理。
  invalid,

  /// 播放器已被其它源/队列占用：不顶掉，记录保留。
  occupied,

  /// 装载过程异常：保留记录，下次启动/回网再试。
  failed,
}

/// 百度网盘音频的播放收尾（不依赖 WebDAV 队列）。
///
/// 百度是普通 just_audio 队列（[MediaItem] tag，id 前缀 `baidu_`）：
/// * 切集/点播后必须先清掉 completed 残留的 playing=true，避免 just_audio
///   的 `if (playing) return` 本地短路（但不要重复 pause，也不要打断平台
///   已经无缝切好的下一集）；
/// * iOS `completed` 边界上 `player.hasNext` 常误报 false：优先用序列下标
///   判定下一集并直接 `seek(Duration.zero, index: next)`；
/// * 切换失败时做有限次数退避重试，避免锁屏偶发抖动直接停在末尾。
class BaiduPlayback {
  BaiduPlayback._();

  /// 来源标识（与 [AudioSourceProvider] 口径一致）。
  static const String sourceType = 'baidu';

  static bool _advancing = false;

  /// 播放器当前是否有连播推进/错误恢复在进行（片尾自动跳过据此让位，防连跳）。
  static bool get isTransitioning => _advancing || _recovering;

  /// 队列共享的 dlink 缓存：配合 [_maybePrefetchNextDlink] 提前解析下一集 URL，
  /// 切集/就地重装时首个区间请求直接命中缓存直链，少等一次 filemetas 往返。
  static final BaiduDlinkCache _dlinkCache = BaiduDlinkCache();
  static String? _lastDlinkPrefetchKey;

  @visibleForTesting
  static BaiduDlinkCache get dlinkCacheForTesting => _dlinkCache;

  /// 用户在「播到末尾（completed）」时明确按过暂停：晚到的自动连播/恢复/
  /// 回网路径不得再把下一集拉起来（与 WebDAV 的 _pausedAtCompleted 同义）。
  /// 统一取自 [AudioRouteGuard.pausedAtCompleted]（由 noteUserPause 记录），
  /// 不能从 playerState 的 completed+playing=false 推断——平台可能自发把
  /// playing 置回 false，推断会误伤正常自动连播。
  static bool get _pausedAtCompleted => AudioRouteGuard.pausedAtCompleted;

  /// _recover 重入闸：trackState 的 idle 分支与退避定时器可能同时触发。
  static bool _recovering = false;

  /// 意图基准：错误发生时是否在播（暂停态触发的错误，恢复后保持暂停）。
  static bool _errorOccurredWhilePlaying = false;
  static Timer? _retryTimer;
  static int _retryTries = 0;
  static const int _maxRetries = 6;
  static const Duration _retryDelay = Duration(seconds: 5);

  /// 队列装载期限：原生 setAudioSources 永久不返回时不能无限占着全局队列写锁。
  static const Duration _loadTimeout = Duration(seconds: 30);

  /// 当前百度队列的快照：播放中途断流（dlink 过期/网络闪断/短读）时用它
  /// 就地重装队列续播——百度没有 WebDAV 那套 _reload/_downgradeToCache，
  /// 之前只能把错误抛给界面，播到一半就停住。
  static List<BaiduEntry>? _queue;
  static String? _queueFolder;

  static Timer? _errorTimer;
  static int _errorTries = 0;
  static const int _maxErrorRetries = 3;
  static List<Duration> _errorDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 6),
    Duration(seconds: 15),
  ];

  /// 恢复后自检：重装队列成功但播放器掉回 idle（原生载入失败且没走
  /// errorStream）时补一次退避，避免「界面像在播、实际没声」的静默状态。
  static Timer? _verifyTimer;

  /// 锁屏/后台自动连播后的一次性出声校验：just_audio 的 play() 在
  /// audioSession.setActive 返回 false 时会静默翻回 playing=false，
  /// fire-and-forget 的 startPlayback 捕不到，表现为下一集停在暂停态。
  static Timer? _advanceAudibleTimer;
  static int _advanceAudibleTries = 0;

  /// 这次错误发生的时刻：之后用户若主动按过暂停，退避到点不再自动续播。
  static DateTime? _lastErrorAt;

  /// 测试注入：缩短退避窗口。
  @visibleForTesting
  static void setErrorDelaysForTesting(List<Duration>? delays) {
    _errorDelays =
        delays ??
        const [
          Duration(seconds: 2),
          Duration(seconds: 6),
          Duration(seconds: 15),
        ];
  }

  static MediaItem? get currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem) return null;
    // BaiduStreamAudioSource 的 MediaItem id 固定为 baidu_<fsId>；extras 保持
    // 空（百度源与 WebDAV 进度体系解耦），这里用 id 前缀识别。
    return tag.id.startsWith('baidu_') ? tag : null;
  }

  static bool get isCurrentSource => currentItem != null;

  /// 装载队列时登记快照（baidu_folder_page 每次开播调用）。
  static void rememberQueue(String folderPath, List<BaiduEntry> entries) {
    _queueGeneration++;
    _dlinkCache.clear();
    _lastDlinkPrefetchKey = null;
    // 任何「用户主动开播/换书」都回到完整队列语义；离线子集由
    // resumeLastOnLaunch 在本方法之后显式置位。
    _partial = false;
    _fullQueue = null;
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTimer = null;
    _advanceAudibleTries = 0;
    _queue = List<BaiduEntry>.unmodifiable(entries);
    _queueFolder = folderPath;
    // 换书/重新开播：上一本的「已落盘下标」作废，否则新书恰好从同一集下标
    // （尤其 0）开始时会因为「下标没变」跳过落盘，冷启恢复成上一本。
    _lastPersistedIndex = null;
    // 用户重新开播/换书：上一本的「等网自动续播 / 重新授权续播」意图作废。
    _stoppedByError = false;
    _stoppedAt = null;
    _stoppedByAuthError = false;
    AudioRouteGuard.clearPausedAtCompleted();
    _resetErrorState();
  }

  // -------------------------------------------------------- 冷启恢复（上次在听）

  /// 「上次在听」的 SP 记录。百度开播时写入并清掉 WebDAV 的 lastPlaying
  /// （两者互斥：启动恢复只认「最后听的那个源」，否则听百度书杀 App 重开
  /// 会错播上一本 WebDAV 书）。
  static const String _lastKey = 'baidu_last_playing';

  /// 已落盘的「上次在听」集下标：currentIndex 变化时只写一次，避免
  /// 每次状态事件都序列化整份清单。
  static int? _lastPersistedIndex;

  /// 上次把播放位置落盘的时间：播放中按 5 秒节流，暂停/退后台立即补存。
  static DateTime? _lastPositionSavedAt;
  static const Duration _positionSaveGap = Duration(seconds: 5);

  /// 当前播放序列是不是「离线缓存子集」。[_fullQueue] 是升级回完整队列用的
  /// 快照。子集下标与完整队列无关：partial 期间禁止写「上次在听」（否则会
  /// 把完整快照覆盖成只剩缓存的那几集），网络恢复后按 fsId 找回当前集再升级。
  static bool _partial = false;
  static List<BaiduEntry>? _fullQueue;
  static bool _upgrading = false;

  /// 队列代数：rememberQueue/forgetQueue 每次 +1。异步升级用它判断
  /// 「升级期间用户是不是换了书」，避免升级结果覆盖新书。
  static int _queueGeneration = 0;

  /// 串行化所有会改写播放器队列的异步装载（冷启恢复 / 离线子集升级 / 用户开播），
  /// 避免两个 await setAudioSources 交错时后完成的旧队列把新书盖掉。
  ///
  /// 和 WebDAV 的 `_exclusive` 共用**同一把全局队列写锁**
  /// （[PlayerQueueCoordinator.runWrite]）：两个源改的是同一个全局 AudioPlayer，
  /// 各自锁各自的挡不住跨源顶队列（WebDAV 在装、用户又点了百度）。
  static Future<T> runQueueWrite<T>(Future<T> Function() body) {
    return PlayerQueueCoordinator.runWrite('baidu', () async {
      // 上一个源/旧操作发出去的 stop 还在途：等它确认（纯等待，不会主动停掉
      // 任何正在播放的队列；真正替换队列前的 stopForNewQueue 在业务体校验后执行）。
      if (!await PlayerQueueCoordinator.awaitNativeStopQuiet()) {
        throw const PlayerQueueBusyException();
      }
      return body();
    });
  }

  @visibleForTesting
  static bool get partialForTesting => _partial;

  @visibleForTesting
  static int get queueLengthForTesting => _queue?.length ?? 0;

  /// 是否存有「上次在听」的百度书（main 启动分流用）。
  static bool get hasLastPlaying {
    final raw = SPUtils.prefs?.getString(_lastKey);
    return raw != null && raw.isNotEmpty;
  }

  /// 清掉「上次在听」记录（退出登录、记录损坏时用）。
  static void clearLastPlaying() {
    SPUtils.prefs?.remove(_lastKey);
  }

  static void saveLastPlaying({
    required String folderPath,
    required List<BaiduEntry> entries,
    required int index,
    Duration position = Duration.zero,
  }) {
    final prefs = SPUtils.prefs;
    if (prefs == null || entries.isEmpty) return;
    _lastPersistedIndex = index;
    // 换集/换书后立刻允许 5 秒节流窗口重开，让新集的位置尽快落盘，
    // 否则切集后紧接着被杀会恢复成上一次的秒数。
    _lastPositionSavedAt = null;
    final payload = <String, dynamic>{
      'folder': folderPath,
      'index': index,
      'positionMs': position.inMilliseconds,
      'at': DateTime.now().toIso8601String(),
      'entries': [
        for (final e in entries)
          {'fsId': e.fsId, 'path': e.path, 'name': e.name, 'size': e.size},
      ],
    };
    prefs.setString(_lastKey, jsonEncode(payload));
    _lastPositionSavedAt = DateTime.now();
    WebDavStore.clearLastPlaying();
  }

  /// 播放中/暂停/退后台时保存当前集位置。离线缓存子集（_partial）的下标与
  /// 完整队列无关，期间禁止写盘，避免把完整快照覆盖成子集下标。
  static void saveProgress({bool force = false}) {
    final prefs = SPUtils.prefs;
    if (prefs == null || !isCurrentSource || _partial) return;
    final folder = _queueFolder;
    final queue = _queue;
    if (folder == null || folder.isEmpty || queue == null || queue.isEmpty) {
      return;
    }
    final now = DateTime.now();
    if (!force &&
        _lastPositionSavedAt != null &&
        now.difference(_lastPositionSavedAt!) < _positionSaveGap) {
      return;
    }
    final raw = prefs.getString(_lastKey);
    if (raw == null || raw.isEmpty) return;
    Map<String, dynamic>? payload;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) payload = decoded;
    } catch (_) {
      return;
    }
    if (payload == null || payload['folder'] != folder) return;
    final entries = payload['entries'];
    if (entries is! List || entries.isEmpty || entries.length != queue.length) {
      return;
    }
    if (entries.first is Map && entries.first['fsId'] != queue.first.fsId) {
      return;
    }
    // 下标与位置必须属于同一集：_persistIndexIfChanged 在 loading/过渡态跳过写 index，
    // 若这里只写新集的 positionMs、留着旧 index，冷启恢复就会「旧集配新集秒数」跳错位置。
    if (player.processingState == ProcessingState.loading ||
        player.processingState == ProcessingState.idle) {
      return;
    }
    final index = player.sequenceState.currentIndex ?? player.currentIndex;
    if (index == null || index < 0 || index >= queue.length) return;
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.id != 'baidu_${queue[index].fsId}') return;
    payload['index'] = index;
    _lastPersistedIndex = index;
    payload['positionMs'] = player.position.inMilliseconds;
    payload['at'] = now.toIso8601String();
    prefs.setString(_lastKey, jsonEncode(payload));
    _lastPositionSavedAt = now;
  }

  /// 退到后台/被系统回收前调用：立刻补存当前位置。
  static Future<void> flush() async {
    saveProgress(force: true);
  }

  /// 用户显式拖动进度（播放页进度条 / ±15 秒 / 锁屏进度条）后调用：
  /// 立刻把新位置落盘，暂停态拖动后杀进程/被系统回收也不会回到旧位置。
  static void noteUserSeek() {
    if (!isCurrentSource) return;
    ResumeRewindTracker.shared.reset();
    saveProgress(force: true);
  }

  /// 冷启恢复上次的百度书：装载队列（不自动播，除非 [autoPlay]），
  /// 登记连播快照与预取窗口。启动时被占用/没有记录就安静返回。
  ///
  /// 离线（或明确没网）时只用**有本地缓存**的集建临时队列：整条队列里没缓存
  /// 的集一请求就会失败，装进去只会让首播立刻报错。上次那一集没缓存就退回
  /// 第一个缓存集（从 0 秒，兜底不是错播）；一集都没缓存则返回 false 等网。
  /// 网络恢复后按 fsId 找回当前集并升级回完整队列。
  static Future<bool> resumeLastOnLaunch({required bool autoPlay}) async =>
      (await resumeLastOnLaunchDetailed(autoPlay: autoPlay)) ==
      BaiduResumeOutcome.resumed;

  /// 带结果的冷启恢复：调用方据此决定是否清理「上次在听」记录——只有
  /// [BaiduResumeOutcome.invalid] 才该清；离线无缓存/被占用/装载失败都必须
  /// 保留记录（否则用户只是暂时没网，就被抹掉「上次在听」）。
  static Future<BaiduResumeOutcome> resumeLastOnLaunchDetailed({
    required bool autoPlay,
  }) async {
    final saved = _loadLastPlaying();
    if (saved == null) return BaiduResumeOutcome.invalid;
    // 已有别的源占住播放器：不顶掉，记录保留。
    if (player.sequenceState.currentSource?.tag is MediaItem) {
      return BaiduResumeOutcome.occupied;
    }
    // 装载期间用户暂停 / 睡眠定时收尾：只装队列不自动开播。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    try {
      var shouldStart = false;
      final outcome = await runQueueWrite(() async {
        // 等锁期间可能已有别的源/用户开播占住播放器：再核一次，不顶掉。
        if (player.sequenceState.currentSource?.tag is MediaItem) {
          return BaiduResumeOutcome.occupied;
        }
        await _stopOldQueueForWrite();
        final folder = saved['folder'] as String;
        final entries = saved['entries'] as List<BaiduEntry>;
        final index = saved['index'] as int;
        final savedPositionMs = saved['positionMs'] as int;

        var queue = entries;
        var start = index;
        var partial = false;
        var initialPosition = Duration(milliseconds: savedPositionMs);
        if (WebDavNetwork.isOffline) {
          final cached = await BaiduCacheManager.instance.cachedSubsetOf(
            folder,
            entries,
          );
          if (cached.isEmpty) {
            LogUtils.log(
              'BAIDU',
              'offline cold start: no cached episode for $folder',
            );
            return BaiduResumeOutcome.offlineNoCache;
          }
          final at = cached.indexWhere((e) => e.fsId == entries[index].fsId);
          start = at >= 0 ? at : 0;
          // 子集退回第一个缓存集时不能套用上次那一集的位置，否则会从中间
          // 开始播另一集；同一集才恢复秒数。
          if (at < 0) initialPosition = Duration.zero;
          queue = cached;
          partial = true;
          LogUtils.log(
            'BAIDU',
            'offline cold start: ${cached.length}/${entries.length} cached',
          );
        }

        final sources = <BaiduStreamAudioSource>[
          for (var i = 0; i < queue.length; i++)
            BaiduStreamAudioSource(
              fsId: queue[i].fsId,
              path: queue[i].path,
              name: queue[i].name,
              size: queue[i].size,
              folderPath: folder,
              fileIndex: i,
              fileCount: queue.length,
              privacy: WebDavPrefs.privacyMode,
              privacyTitle: '♪ ${i + 1}/${queue.length}',
              dlinkCache: _dlinkCache,
            ),
        ];
        await player
            .setAudioSources(
              sources,
              initialIndex: start,
              initialPosition: initialPosition,
            )
            .timeout(_loadTimeout);
        final afterTag = player.sequenceState.currentSource?.tag;
        final afterIndex =
            player.sequenceState.currentIndex ?? player.currentIndex;
        if (player.sequence.length != queue.length ||
            afterIndex != start ||
            afterTag is! MediaItem ||
            afterTag.id != 'baidu_${queue[start].fsId}') {
          throw StateError('baidu cold-start queue postcondition failed');
        }
        rememberQueue(folder, queue);
        _partial = partial;
        _fullQueue = partial ? List<BaiduEntry>.of(entries) : null;
        _lastPersistedIndex = start;
        BaiduCacheManager.instance.setPlaylist(
          folderPath: folder,
          entries: queue,
          startIndex: start,
        );
        if (autoPlay) {
          // 装载期间用户按了暂停 / 睡眠定时收尾：只装队列不自动开播。
          final stopped =
              WebDavSleepTimer.stoppedByTimer ||
              WebDavSleepTimer.fires != firesAtStart ||
              AudioRouteGuard.lastUserPauseAt != pauseAtStart;
          if (!stopped) shouldStart = true;
        }
        LogUtils.log(
          'BAIDU',
          'cold-start resume at $folder #$start${partial ? ' (cache subset)' : ''}',
        );
        return BaiduResumeOutcome.resumed;
      });
      // 播放命令不在队列写锁内 await（统一 FIFO 下会自己等自己）；锁释放后再起播。
      if (outcome == BaiduResumeOutcome.resumed && shouldStart) {
        final stopped =
            WebDavSleepTimer.stoppedByTimer ||
            WebDavSleepTimer.fires != firesAtStart ||
            AudioRouteGuard.lastUserPauseAt != pauseAtStart;
        if (!stopped) await PlayerUtils.ensureAudibleAfterSkip();
      }
      return outcome;
    } catch (e) {
      // 装载异常（网络/平台错误）：保留记录下次再试，不当作记录损坏。
      LogUtils.loge('BAIDU', 'cold-start resume failed: ${e.runtimeType}');
      return BaiduResumeOutcome.failed;
    }
  }

  /// 重新授权成功后由登录页调用：如果上一回是因授权失效停下的，
  /// 自动重装当前队列从原位置续播；否则什么都不做（不劫持其它音源）。
  static void onReauthorized() {
    if (!_stoppedByAuthError) return;
    _stoppedByAuthError = false;
    if (WebDavNetwork.isOffline ||
        !isCurrentSource ||
        (_queue?.isEmpty ?? true)) {
      return;
    }
    _errorTries = 0;
    LogUtils.log('BAIDU', 'reauthorized, auto resume playback');
    unawaited(_recover());
  }

  /// 播放中途出错（dlink 过期/断流/短读）：重装当前集并从原位置续播，
  /// 有限次数退避（2s/6s/15s）。处理得了返回 true，界面不用弹错提示。
  static bool handleError(PlayerException error) {
    if (!isCurrentSource || (_queue?.isEmpty ?? true)) return false;
    // 授权被吊销/刷新失败：重试同一份流不会变好，直接停下并提示重新授权。
    // 优先认音源抛 BaiduAuthRequired 时打下的显式信号，字符串匹配仅作兜底。
    if (BaiduStore.consumeAuthRequired() ||
        (error.message ?? '').contains('BaiduAuthRequired')) {
      LogUtils.loge('BAIDU', 'playback BaiduAuthRequired, stop auto retry');
      _stoppedByError = false;
      _stoppedAt = null;
      _stoppedByAuthError = true;
      if (player.playing) unawaited(PlayerUtils.pause());
      _resetErrorState();
      eventBus.fire(PlayErrorEvent('webdav.baidu_need_reauth'.tr()));
      return true;
    }
    // 已彻底离线：不用 2/6/15s 连撞 3 次注定失败的 API，直接挂等网标记，
    // 回网时由 _onNetworkChanged 自动续播。
    if (WebDavNetwork.isOffline) {
      LogUtils.log('BAIDU', 'playback error while offline: wait for network');
      _markStoppedByError();
      return true;
    }
    if (_errorTries >= _maxErrorRetries) {
      LogUtils.loge(
        'BAIDU',
        'playback error 放弃恢复 code=${error.code}: ${error.message}',
      );
      // 退避烧完还没好（典型：断网）：挂「等网」标记，网络恢复自动续播——
      // WebDAV 有 _resumeWhenOnline 同款；百度没有的话，地铁/电梯断网后
      // 回到网上播放也不会自己回来，用户必须手动点播放。
      _stoppedByError = true;
      // _resetErrorState 会清 _lastErrorAt（用户暂停守卫的比较基准）：
      // 等网续播的守卫改用放弃时刻，否则「放弃后按过暂停」会失明。
      _stoppedAt = DateTime.now();
      // 出错时在播（残留 playing=true 的死状态）：把播放态压下去，
      // 别让 UI/锁屏永远显示「播放中」而实际无声。
      if (player.playing) unawaited(PlayerUtils.pause());
      _resetErrorState();
      return false;
    }
    final attempt = _errorTries;
    _errorTries++;
    _lastErrorAt = DateTime.now();
    // 意图基准：错误发生时是否在播（暂停态下 seek/快进触发的错误，
    // 恢复后必须保持暂停，不能自己响起来）。
    _errorOccurredWhilePlaying = player.playing;
    LogUtils.log(
      'BAIDU',
      'playback error, retry #$_errorTries in ${_errorDelayFor(attempt).inSeconds}s (code=${error.code})',
    );
    _armErrorRetry(attempt);
    return true;
  }

  /// 出错之后用户主动按过暂停（且之后没有按过播放）：退避到点也不许自动响，
  /// 否则「我明明暂停了它又自己播」。
  static bool _userPausedAfterError() => PlaybackPolicy.userPausedSince(
    pauseAt: AudioRouteGuard.lastUserPauseAt,
    playAt: AudioRouteGuard.lastUserPlayAt,
    eventAt: _lastErrorAt,
  );

  /// 断网放弃后的「等网自动续播」：网络恢复且用户没在中途暂停过 → 重试。
  /// main() 里调一次；可安全重复调用。
  static VoidCallback? _networkListener;
  static bool _networkWatched = false;
  static bool _stoppedByError = false;
  static DateTime? _stoppedAt;

  /// 是否因授权被吊销/刷新失败而停下：只有这种停法才在「重新授权成功」后
  /// 自动恢复播放；用户单纯去绑定账号时不该把别处正在播的源顶掉。
  static bool _stoppedByAuthError = false;

  static void init() {
    if (_networkWatched) return;
    _networkWatched = true;
    _networkListener = _onNetworkChanged;
    WebDavNetwork.status.addListener(_networkListener!);
  }

  /// 网络恢复：把离线冷启的缓存子集升级回完整队列（按 fsId 找回当前集，
  /// 保留播放位置；[resume] 决定升级后要不要继续出声）。
  static Future<void> _upgradePartial({required bool resume}) async {
    if (_upgrading) return;
    final folder = _queueFolder;
    if (!_partial || folder == null || folder.isEmpty) return;
    if (WebDavNetwork.isOffline) return;
    _upgrading = true;
    final generation = _queueGeneration;
    // 升级有多个 await：期间用户暂停 / 睡眠定时收尾时，装完不能再起播。
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final firesAtStart = WebDavSleepTimer.fires;
    bool stoppedByUser() =>
        _pausedAtCompleted ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
        WebDavSleepTimer.fires != firesAtStart ||
        WebDavSleepTimer.stoppedByTimer;
    try {
      // 缓存页/离线回退直接起播的子集没有完整清单快照：现在在线了，先在锁外
      // 取一次权威目录清单（网络请求可能几秒，别占着队列写锁）。取不到就等
      // 下一轮网络事件/重试。
      var full = _fullQueue;
      if (full == null || full.isEmpty) {
        full = await _onlineEntries(folder);
        if (full == null || full.isEmpty) return;
        if (generation != _queueGeneration || !_partial) return;
        _fullQueue = full;
      }
      final resolved = full;
      var shouldResumeAfterLock = false;
      var shouldResumeOldAfterLock = false;
      await runQueueWrite(() async {
        // 等锁期间用户可能已经换书/恢复，重新确认升级前提。
        if (generation != _queueGeneration ||
            !_partial ||
            WebDavNetwork.isOffline) {
          return;
        }
        final fsId = _currentFsId();
        if (fsId == null) return;
        var index = resolved.indexWhere((e) => e.fsId == fsId);
        if (index < 0) return;
        var position = player.position;
        // 回滚快照（停旧队列之前）。
        final oldQueue = _queue;
        final oldFolder = _queueFolder;
        final oldPartial = _partial;
        final oldFull = _fullQueue;
        final oldPersistedIndex = _lastPersistedIndex;
        final oldCacheIndex = BaiduCacheManager.instance.currentIndex;
        final oldPosition = player.position;
        final oldPlaying =
            player.playing &&
            player.processingState != ProcessingState.completed;
        try {
          // 确认仍有效后才停旧队列；stop 回来后再次复核，防止期间切书/暂停/子集已升级。
          await _stopOldQueueForWrite();
          if (generation != _queueGeneration ||
              !_partial ||
              WebDavNetwork.isOffline) {
            return;
          }
          final liveFsId = _currentFsId();
          if (liveFsId != fsId) return;
          index = resolved.indexWhere((e) => e.fsId == liveFsId);
          if (index < 0) return;
          position = player.position > Duration.zero
              ? player.position
              : position;
          final sources = <BaiduStreamAudioSource>[
            for (var i = 0; i < resolved.length; i++)
              BaiduStreamAudioSource(
                fsId: resolved[i].fsId,
                path: resolved[i].path,
                name: resolved[i].name,
                size: resolved[i].size,
                folderPath: folder,
                fileIndex: i,
                fileCount: resolved.length,
                privacy: WebDavPrefs.privacyMode,
                privacyTitle: '♪ ${i + 1}/${resolved.length}',
                dlinkCache: _dlinkCache,
              ),
          ];
          await player
              .setAudioSources(
                sources,
                initialIndex: index,
                initialPosition: position,
              )
              .timeout(_loadTimeout);
          if (generation != _queueGeneration) return;
          // 装载后置条件：只以 setAudioSources 没抛错不算成功，必须核对真实队列长度、
          // 目标下标与 MediaItem fsId 身份都落在期望的完整清单上。
          final afterTag = player.sequenceState.currentSource?.tag;
          final afterIndex =
              player.sequenceState.currentIndex ?? player.currentIndex;
          if (player.sequence.length != resolved.length ||
              afterIndex != index ||
              afterTag is! MediaItem ||
              afterTag.id != 'baidu_${resolved[index].fsId}') {
            throw StateError('baidu upgrade queue postcondition failed');
          }
          rememberQueue(folder, resolved);
          _partial = false;
          _fullQueue = null;
          // 升级回整本：子集期间没写的「上次在听」现在补写成完整队列，
          // 否则要等到下次切集事件才有快照（这期间被杀进程，冷启只能靠旧记录）。
          saveLastPlaying(folderPath: folder, entries: resolved, index: index);
          _lastPersistedIndex = index;
          BaiduCacheManager.instance.setPlaylist(
            folderPath: folder,
            entries: resolved,
            startIndex: index,
          );
          if (resume && !stoppedByUser()) shouldResumeAfterLock = true;
          LogUtils.log(
            'BAIDU',
            'queue upgraded from cache subset to full (${resolved.length}) at #$index',
          );
        } catch (e) {
          // 升级失败：把原生播放器与业务状态都回滚到旧缓存子集，不能只停不恢复。
          var restored = false;
          if (oldQueue != null && oldFolder != null && oldQueue.isNotEmpty) {
            final restoreIndex =
                oldCacheIndex >= 0 && oldCacheIndex < oldQueue.length
                ? oldCacheIndex
                : 0;
            restored = await _restoreNativeBaiduQueue(
              oldQueue,
              restoreIndex,
              oldPosition,
              folderPath: oldFolder,
            );
            if (restored) {
              _queue = oldQueue;
              _queueFolder = oldFolder;
              _partial = oldPartial;
              _fullQueue = oldFull;
              _lastPersistedIndex = oldPersistedIndex;
              BaiduCacheManager.instance.setPlaylist(
                folderPath: oldFolder,
                entries: oldQueue,
                startIndex: restoreIndex,
              );
              if (oldPlaying && !stoppedByUser()) {
                shouldResumeOldAfterLock = true;
              }
            }
          }
          if (!restored) {
            _queue = null;
            _queueFolder = null;
            _partial = false;
            _fullQueue = null;
            _lastPersistedIndex = null;
            BaiduCacheManager.instance.clearPlaylist();
          }
          rethrow;
        }
      });
      // 起播命令放到队列写锁释放之后执行。
      if (shouldResumeAfterLock && !stoppedByUser()) {
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: stoppedByUser);
      } else if (shouldResumeOldAfterLock && !stoppedByUser()) {
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: stoppedByUser);
      }
    } catch (e) {
      LogUtils.loge('BAIDU', 'queue upgrade failed: ${e.runtimeType}');
    } finally {
      _upgrading = false;
    }
  }

  /// 测试入口：清空队列快照、退避计时器与计数器。
  @visibleForTesting
  static void resetForTesting() {
    forgetQueue();
    setErrorDelaysForTesting(null);
    _stoppedByError = false;
    _stoppedAt = null;
    _stoppedByAuthError = false;
    _lastPositionSavedAt = null;
    AudioRouteGuard.clearPausedAtCompleted();
  }

  /// 退出登录/切号：丢掉队列快照与进行中的恢复，不再用旧授权自动续播。
  static void forgetQueue() {
    // 退出登录/切号：dlink 内嵌旧账号 access_token，必须一并清空防串号。
    _dlinkCache.clear();
    _lastDlinkPrefetchKey = null;
    _advancing = false;
    _retryTries = 0;
    _cancelRetry();
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTimer = null;
    _advanceAudibleTries = 0;
    _queue = null;
    _queueFolder = null;
    _lastPersistedIndex = null;
    _lastPositionSavedAt = null;
    _stoppedByAuthError = false;
    _partial = false;
    _fullQueue = null;
    _upgrading = false;
    _queueGeneration++;
    _resetErrorState();
    // 退出登录后旧号的书不该在下次启动被恢复出来。
    clearLastPlaying();
  }

  /// 按当前序列与循环模式推导下一集下标（不盲信 `player.hasNext`）。
  static int? _nextIndexOf(int? currentIndex) {
    // 顺播/循环/停的判定在 PlaybackPolicy（纯函数，审计结论固化处）；
    // 这里只兜底「序列拿不到」的退化路径（player.hasNext 同样常误报）。
    final byPolicy = PlaybackPolicy.nextIndexAfterComplete(
      currentIndex: currentIndex,
      sequenceLength: player.sequenceState.sequence.length,
      loopMode: player.loopMode,
    );
    if (currentIndex != null) return byPolicy;
    return player.hasNext ? -1 : null;
  }

  /// 全局 playerStateStream 的百度分支；不是百度源时直接忽略。
  static void trackState(PlayerState state) {
    if (!isCurrentSource) {
      _advancing = false;
      _retryTries = 0;
      _cancelRetry();
      _resetErrorState();
      return;
    }
    // 连播/切集后「上次在听」跟着走：冷启恢复到当前集，而不是开播时的集。
    _persistIndexIfChanged(
      player.sequenceState.currentIndex ?? player.currentIndex,
    );
    // 出声时顺手预解析下一集的 dlink：后台/弱网切到下一集时直接命中缓存直链。
    if (state.playing) _maybePrefetchNextDlink();
    // 真正出声（playing=true）说明用户已重新开播/连播已恢复：解除末尾暂停标记。
    if (state.playing) AudioRouteGuard.clearPausedAtCompleted();
    if (state.processingState != ProcessingState.completed) {
      // 用户/系统暂停时立即落盘当前位置（播放中由 1 秒节拍节流保存）。
      if (!state.playing) saveProgress(force: true);
      _advancing = false;
      // ❗idle + playing=true 是出错后的死状态：errorStream 先于
      // playerStateStream 触发，handleError 刚武装的退避定时器会被下面
      // 「playing=true 就当恢复成功」的旧逻辑当场取消——恢复链从此无人执行，
      // 界面永远显示播放中、实际无声。就地立即恢复（同 WebDAV idle 分支）。
      if (state.playing && state.processingState == ProcessingState.idle) {
        // handleError 已武装退避定时器时尊重退避窗口，别立即抢跑（_recover
        // 开头会 _cancelErrorRetry()，切网抖动期会把重试次数瞬间打光）。
        if (!_recovering &&
            (_queue?.isNotEmpty ?? false) &&
            !(_errorTimer?.isActive ?? false)) {
          unawaited(_recover());
        }
        return;
      }
      if (state.playing) {
        if (state.processingState == ProcessingState.ready ||
            state.processingState == ProcessingState.buffering) {
          // 恢复成功真正出声了（ready/buffering）：错误退避的计数清零。
          // 同时清掉「等网自动续播」标记：已经出声就不需要在网络事件里再恢复。
          _stoppedByError = false;
          _stoppedAt = null;
          _retryTries = 0;
          _cancelRetry();
          _resetErrorState();
        }
      }
      return;
    }
    // 用户在末尾按了暂停（AudioRouteGuard.pausedAtCompleted）：先把末尾进度
    // 落盘，后面的自动连播/恢复/回网一律让位；不能像旧版那样直接忽略这次
    // 状态变化（末尾进度不落盘）。注意不能在这里直接 return：平台可能在
    // completed 时自发把 playing 置回 false，那种情况仍要允许正常自动连播。
    if (!state.playing) saveProgress(force: true);
    if (_pausedAtCompleted) return;
    // 睡眠定时阻断连播规则与 WebDAV 共用 PlaybackPolicy.blocksCompletedAdvance；
    // 具体收尾（百度收尾定时器 / 定时已停直接让位）各自保留：
    // 若 startPlayback 落在定时 pause 之后会把刚停下的播放又拉起来（通宵播放）。
    final chapterEndArmed = WebDavSleepTimer.chapterEndArmed.value;
    if (PlaybackPolicy.blocksCompletedAdvance(
      chapterEndArmed: chapterEndArmed,
      stoppedByTimer: WebDavSleepTimer.stoppedByTimer,
    )) {
      // 百度队列靠这里的连播推进，completed 不切下一集就是「停住了」；
      // 但章末定时器本身也要收尾（暂停 + 解除武装），不然它会一直挂在 armed，
      // 用户再点播放后整本书都不会自动连播了。
      if (chapterEndArmed) unawaited(WebDavSleepTimer.notifyEpisodeCompleted());
      return;
    }
    final completedIndex =
        player.sequenceState.currentIndex ?? player.currentIndex;
    final nextIndex = _nextIndexOf(completedIndex);
    if (_advancing || nextIndex == null) return;
    _advancing = true;
    unawaited(_advance(completedIndex: completedIndex, targetIndex: nextIndex));
  }

  /// 预解析当前播放集的下一集 dlink（只预解析 1 集、按队列代次去重，失败静默）。
  /// 参考聆云「切集前预解析下一集 URL」：把切集时的 filemetas 网络往返提前到播放中完成。
  static void _maybePrefetchNextDlink() {
    if (WebDavNetwork.isOffline || !isCurrentSource) return;
    final queue = _queue;
    if (queue == null || queue.isEmpty) return;
    final current = player.sequenceState.currentIndex ?? player.currentIndex;
    if (current == null || current < 0 || current + 1 >= queue.length) return;
    final next = queue[current + 1];
    final prefetchKey = '$_queueGeneration:${next.fsId}';
    if (_lastDlinkPrefetchKey == prefetchKey) return;
    _lastDlinkPrefetchKey = prefetchKey;
    unawaited(() async {
      try {
        // 下一集已完整落盘缓存：播放直接读本地文件，不必浪费一次 filemetas 配额。
        final cached = await BaiduCacheManager.instance.cachedFileFor(
          next.fsId,
          next.path,
        );
        if (cached != null || WebDavNetwork.isOffline) return;
        await _dlinkCache.prefetch(
          next.fsId,
          BaiduStreamAudioSource.fetchRemoteDlink,
        );
      } catch (_) {
        // 预解析失败绝不影响当前播放与切集主流程。
      }
    }());
  }

  static void _scheduleRetry() {
    if (_retryTries >= _maxRetries || _retryTimer != null) return;
    _retryTries++;
    // 退避基准：等待期间用户暂停或睡眠定时收尾了，这次重试必须作废。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    _retryTimer = Timer(_retryDelay, () {
      _retryTimer = null;
      if (!isCurrentSource || _advancing) return;
      if (_pausedAtCompleted ||
          WebDavSleepTimer.stoppedByTimer ||
          WebDavSleepTimer.fires != firesAtStart ||
          AudioRouteGuard.lastUserPauseAt != pauseAtStart) {
        return;
      }
      if (player.processingState != ProcessingState.completed) return;
      final completedIndex =
          player.sequenceState.currentIndex ?? player.currentIndex;
      final nextIndex = _nextIndexOf(completedIndex);
      if (nextIndex == null) return;
      _advancing = true;
      unawaited(
        _advance(completedIndex: completedIndex, targetIndex: nextIndex),
      );
    });
  }

  static Future<void> _advance({
    required int? completedIndex,
    required int targetIndex,
  }) async {
    var advanced = false;
    // 连播推进期间用户按了暂停 / 睡眠定时到点 / 定时已收尾：这次推进必须让位，
    // 不能把刚停下的播放又拉起来（通宵播放 / 按停又响）。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    // 意图序号在**调用时**绑定（startPlayback 默认）：推进途中的内部 pause
    // （pauseWithResult）自己会 beginIntent，函数开头取的 token 到这里已过期，
    // 起播会被当成「意图已变」跳过（播完后就不出声）。用户暂停由 stoppedByUser()
    // 与执行时的意图校验拦住。
    bool stoppedByUser() =>
        _pausedAtCompleted ||
        WebDavSleepTimer.stoppedByTimer ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    try {
      // 必须放在 try 内：入口直接 return 会跳过 finally，_advancing 永久卡 true，
      // 之后所有自动连播/恢复都会被 `if (_advancing) return` 吞掉。
      if (stoppedByUser()) return;
      // 平台可能已经自己无缝切到下一集：若已切走且正在播，不要再 pause 打断它。
      final nowIndex = player.sequenceState.currentIndex ?? player.currentIndex;
      if (nowIndex != completedIndex) {
        if (stoppedByUser()) return;
        if (player.processingState == ProcessingState.completed ||
            player.playing) {
          if (player.processingState == ProcessingState.completed) {
            final paused = await PlayerUtils.pauseWithResult().timeout(
              const Duration(seconds: 5),
            );
            if (stoppedByUser()) return;
            if (!paused) {
              _scheduleRetry();
              return;
            }
            PlayerUtils.startPlayback();
            _scheduleAdvanceAudibleCheck(targetIndex);
          }
          advanced = true;
          return;
        }
        PlayerUtils.startPlayback();
        _scheduleAdvanceAudibleCheck(targetIndex);
        advanced = true;
        return;
      }

      if (stoppedByUser()) return;
      // completed 后 playing 可能是残留 true：只在这里 pause 一次清标志，避免双重 pause。
      if (player.processingState == ProcessingState.completed &&
          player.playing) {
        await PlayerUtils.pause().timeout(const Duration(seconds: 5));
        if (stoppedByUser()) return;
      }

      var moved = false;
      if (targetIndex >= 0) {
        moved = await PlayerUtils.seekWithResult(
          Duration.zero,
          index: targetIndex,
        );
      }
      if (!moved && player.hasNext) {
        await PlayerUtils.next();
        // 必须确认真的离开了播完的这一集：seekToNext 在 loading/completed 边界
        // 可能静默空操作，不能盲目当成功（否则会在旧集上 startPlayback）。
        moved =
            (player.sequenceState.currentIndex ?? player.currentIndex) !=
            completedIndex;
      }
      if (!moved) {
        LogUtils.loge(
          'BAIDU',
          'advance failed: could not move from $completedIndex to $targetIndex',
        );
        _scheduleRetry();
        return;
      }

      // 目标集已切过去但此刻应让位（用户暂停/定时收尾）：不发起播放。
      if (stoppedByUser()) {
        advanced = true;
        return;
      }
      // 避免双重 pause：仅当 playing 仍为 true（残留标志）时才走 pause+play。
      if (player.playing) {
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: stoppedByUser);
        if (stoppedByUser()) {
          advanced = true;
          return;
        }
      } else {
        PlayerUtils.startPlayback();
      }
      _scheduleAdvanceAudibleCheck(targetIndex);
      advanced = true;
    } catch (e) {
      LogUtils.loge('BAIDU', 'advance failed: ${e.runtimeType}');
      _scheduleRetry();
    } finally {
      _advancing = false;
      if (advanced) {
        _retryTries = 0;
        _cancelRetry();
      }
    }
  }

  /// 锁屏/后台自动连播后的出声校验；用户主动暂停或定时收尾时自动让位。
  static void _scheduleAdvanceAudibleCheck(int expectedIndex) {
    if (expectedIndex < 0) return;
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTries = 0;
    // 进度探针：要求本集位置连续推进才算真的出声（残留的非零位置不算）。
    final probe = PlaybackProgressProbe();
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    var transientWaits = 0;
    void check() {
      _advanceAudibleTimer = null;
      if (!isCurrentSource) return;
      if ((player.sequenceState.currentIndex ?? player.currentIndex) !=
          expectedIndex) {
        return;
      }
      // 用户主动暂停优先于自动补播。睡眠定时收尾/来电抢占同理。
      if (AudioRouteGuard.lastUserPauseAt != pauseAtStart) return;
      if (WebDavSleepTimer.fires != firesAtStart ||
          WebDavSleepTimer.stoppedByTimer ||
          AudioRouteGuard.isInterrupted ||
          _stoppedByError) {
        return;
      }
      final stillStarting =
          player.playing &&
          player.position == Duration.zero &&
          (player.processingState == ProcessingState.loading ||
              player.processingState == ProcessingState.buffering);
      if (_advancing || _recovering || stillStarting) {
        if (transientWaits < 5) {
          transientWaits++;
          _advanceAudibleTimer = Timer(const Duration(seconds: 1), check);
        }
        return;
      }
      // 只有本集进度「连续推进」才算已出声：锁屏下底层播放器被挂起时
      // playing 可能残留 true 而 position 停在 0；playing=true 配上上一集
      // 残留的非零位置也同样是假成功（旧版只看 position > 0）。
      if (player.playing) {
        if (probe.sample(player.position)) return;
        if (probe.samples < 3) {
          // 刚起播/首帧还没到：再采两拍，别急着判失败去 pause+play。
          _advanceAudibleTimer = Timer(const Duration(seconds: 1), check);
          return;
        }
      } else {
        probe.reset();
      }
      if (_advanceAudibleTries >= 2) return;
      _advanceAudibleTries++;
      LogUtils.log(
        'BAIDU',
        'advance play not audible, retry pause+play at $expectedIndex',
      );
      probe.reset();
      bool abortedRetry() =>
          _pausedAtCompleted ||
          AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
          WebDavSleepTimer.fires != firesAtStart ||
          WebDavSleepTimer.stoppedByTimer ||
          AudioRouteGuard.isInterrupted ||
          _stoppedByError ||
          !isCurrentSource;
      unawaited(() async {
        // 会话激活失败时 just_audio 的 play 会静默翻回 false：重试前先重新激活。
        await PlaybackController.reactivateAudioSession();
        if (abortedRetry()) return;
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: abortedRetry);
      }());
      _advanceAudibleTimer = Timer(const Duration(seconds: 2), check);
    }

    _advanceAudibleTimer = Timer(const Duration(seconds: 1), check);
  }

  // ------------------------------------------------- 统一队列装载与点播入口

  /// 当前登记的完整队列快照（与目录页直连播放同一份清单/顺序）。
  static List<BaiduEntry>? rememberedQueue(String folderPath) =>
      _queueFolder == folderPath ? _queue : null;

  /// 百度网盘全 App 唯一的播放列表入口：在线用网盘目录清单（直连播放与
  /// 缓存点播共用同一份范围/顺序/下标），离线或目录暂不可达时退化为已校验
  /// 的本地缓存子集并标 partial=true。缓存状态只是 UI 叠加标记，不改队列。
  static Future<({List<BaiduEntry> files, bool partial})> loadPlaylist(
    String folderPath, {
    List<BaiduEntry>? onlineEntries,
    bool preferOnline = false,
  }) async {
    if (onlineEntries != null) {
      return (
        files: BaiduAudioFilter.audioEntriesOf(onlineEntries),
        partial: false,
      );
    }
    // 当前播放队列快照优先：必须沿用它的 partial 标记（离线子集不能谎称整本，
    // 否则缓存页会把子集当完整清单展示，也不会走网络恢复升级）。
    // 缓存页展开目录需要在线权威清单时传 preferOnline，避开残留的离线子集快照。
    if (!preferOnline) {
      final remembered = rememberedQueue(folderPath);
      if (remembered != null && remembered.isNotEmpty) {
        return (files: remembered, partial: _partial);
      }
    }
    final files = await _onlineEntries(folderPath) ?? const <BaiduEntry>[];
    if (files.isEmpty) {
      return (
        files: await BaiduCacheManager.instance.cachedEntriesFor(folderPath),
        partial: true,
      );
    }
    return (files: files, partial: false);
  }

  /// 起播代次：连续快速点击不同单集时，旧任务的验收/提示不得覆盖新意图。
  static int _playSeq = 0;

  /// 百度目录点击与统一缓存窗口点播共用的起播入口：核对实际播放器队列，
  /// 能复用就 seek + 出声验收，验不过或队列不一致就重建完整队列，绝不假成功。
  /// 用户主动暂停/睡眠/中断导致的让位不算失败（返回 true），不抢播也不弹错。
  static Future<bool> playQueue({
    required String folderPath,
    required List<BaiduEntry> audio,
    required int index,
    bool? partial,
    List<BaiduEntry>? fullQueue,
    bool userInitiated = true,
  }) async {
    if (index < 0 || index >= audio.length) return false;
    if (userInitiated) {
      AudioRouteGuard.noteUserPlay();
      WebDavSleepTimer.noteInteraction();
    }
    final seq = ++_playSeq;
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() =>
        seq != _playSeq ||
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    if (_canReuseQueue(folderPath, audio)) {
      // 复用现有队列时同步「这份队列是不是缓存子集」：调用方明确这是在线完整
      // 清单（partial=false）就把标记摘掉，否则保持原样。
      if (partial == false && _partial && _sameFsIds(_queue, audio)) {
        _partial = false;
        _fullQueue = null;
      }
      final seeked = await PlayerUtils.seekWithResult(
        Duration.zero,
        index: index,
      );
      if (seeked) {
        final audible = await PlayerUtils.ensureAudibleAfterSkip(
          expectedIndex: index,
          verify: true,
          shouldAbort: aborted,
        );
        if (audible || aborted()) return true;
      }
    }
    if (aborted()) return true;
    try {
      await _loadQueue(
        folderPath: folderPath,
        audio: audio,
        index: index,
        partial: partial,
        fullQueue: fullQueue,
        requestSeq: seq,
      );
    } on PlayerQueueBusyException catch (e) {
      // 别的源发出去的 stop 还没被平台确认：这次不装队列，按失败告知调用方。
      LogUtils.loge('BAIDU', 'queue load refused: ${e.message}');
      return false;
    }
    if (seq != _playSeq) return true;
    // 新装队列同样要验收真正出声：setAudioSources 后只发 play 可能在原生层
    // 音频会话激活失败时静默失败（界面已切、实际暂停）。验收失败交给调用方
    // 明确报错，不假装成功。
    final audible = await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: index,
      verify: true,
      shouldAbort: aborted,
    );
    return audible || aborted();
  }

  /// 在当前百度队列内切到某一集（队列面板/锁屏点选共用；与目录/缓存页同口径）。
  /// 目标不在当前登记队列里时返回 false，由调用方决定是否重新载入目录。
  static Future<bool> switchToIndex(
    int index, {
    double position = 0,
    bool userInitiated = true,
  }) async {
    final folder = _queueFolder;
    final queue = _queue;
    if (folder == null || queue == null || index < 0 || index >= queue.length) {
      return false;
    }
    if (position <= 0) {
      return playQueue(
        folderPath: folder,
        audio: queue,
        index: index,
        partial: _partial,
        fullQueue: _fullQueue,
        userInitiated: userInitiated,
      );
    }
    if (userInitiated) {
      AudioRouteGuard.noteUserPlay();
      WebDavSleepTimer.noteInteraction();
      // 用户明确跳到某个位置：清掉「暂停回退」基线，不能把刚跳到的位置往回拉。
      ResumeRewindTracker.shared.reset();
    }
    final seq = ++_playSeq;
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() =>
        seq != _playSeq ||
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    final target = Duration(milliseconds: (position * 1000).round());
    if (_canReuseQueue(folder, queue)) {
      final seeked = await PlayerUtils.seekWithResult(target, index: index);
      if (seeked) {
        final audible = await PlayerUtils.ensureAudibleAfterSkip(
          expectedIndex: index,
          verify: true,
          shouldAbort: aborted,
        );
        if (audible || aborted()) return true;
      }
    }
    if (aborted()) return true;
    try {
      await _loadQueue(
        folderPath: folder,
        audio: queue,
        index: index,
        partial: _partial,
        fullQueue: _fullQueue,
        requestSeq: seq,
      );
    } on PlayerQueueBusyException catch (e) {
      LogUtils.loge('BAIDU', 'queue load refused: ${e.message}');
      return false;
    }
    if (seq != _playSeq) return true;
    // 重建队列后补一次目标位置 seek（锁屏选书签/拖动位置场景）。
    if (position > 0) await PlayerUtils.seekWithResult(target, index: index);
    if (seq != _playSeq) return true;
    final audible = await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: index,
      verify: true,
      shouldAbort: aborted,
    );
    return audible || aborted();
  }

  /// 播到末尾后用户点「重播」：回卷**当前集**开头并真正出声。
  ///
  /// ❗不能复用 [WebDavPlayback.replayFromStart]：它固定 seek index 0（WebDAV
  /// 队列 = 整本书），而百度队列是一本书的分集列表，固定 0 会把「重播本集」
  /// 变成「从全书第 1 集重头听」。这里与 skipEpisode/switchToIndex 同口径：
  /// pause 清掉 completed 残留的 playing=true → seek 当前集 → 统一出声验收，
  /// 并带暂停/睡眠定时基线让位。
  static Future<void> replayCurrent() async {
    if (!isCurrentSource) return;
    // 连播推进正在切下一集：别跟它抢 seek（谁后写谁赢会取决于毫秒时序），
    // 让位给连播——连播本身会出声。
    if (_advancing) return;
    final current = player.sequenceState.currentIndex ?? player.currentIndex;
    if (current == null || current < 0) return;
    final folder = _queueFolder;
    final queue = _queue;
    if (folder != null &&
        queue != null &&
        current < queue.length &&
        _canReuseQueue(folder, queue)) {
      // 复用现有队列直接重播当前集，不重装 setAudioSources：锁屏下重建队列
      // 容易被系统挂起，正是「点了重播却没声」的常见来源。
      await _replayAt(current);
      return;
    }
    // 队列快照缺失/已过期：按统一入口核对/重建当前集（内部带出声验收）。
    final ok = await switchToIndex(current, position: 0);
    if (!ok && isCurrentSource) {
      // 连队列都重建不了：至少回退到当前序列下标 seek 当前集，别跳去第 1 集。
      await _replayAt(current);
    }
  }

  /// 在已装载的队列内回卷某一集开头并验收出声（带用户暂停/睡眠定时基线）。
  static Future<void> _replayAt(int index) async {
    AudioRouteGuard.noteUserPlay();
    WebDavSleepTimer.noteInteraction();
    final seq = ++_playSeq;
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() =>
        seq != _playSeq ||
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    try {
      if (player.processingState == ProcessingState.completed) {
        // completed 时 playing 常残留 true：先 pause 清掉，seek 后 play 才不被短路。
        await PlayerUtils.pauseWithResult().timeout(
          const Duration(seconds: 3),
          onTimeout: () => false,
        );
      }
      if (aborted()) return;
      await PlayerUtils.seekWithResult(Duration.zero, index: index);
    } catch (e) {
      LogUtils.loge('BAIDU', 'replay seek failed: $e');
    }
    if (aborted()) return;
    await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: index,
      verify: true,
      shouldAbort: aborted,
    );
  }

  /// 网盘模式手动上一集/下一集（播放页、迷你条、锁屏/耳机共用）。
  /// 完整队列优先走 playQueue/switchToIndex；队列快照缺失时退回平台序列下标
  /// 直接 seek + 出声验收，不依赖 completed 时不可靠的 hasNext。
  static Future<bool> skipEpisode(
    int delta, {
    bool userInitiated = true,
  }) async {
    if (!isCurrentSource) return false;
    final folder = _queueFolder;
    final queue = _queue;
    final current = player.sequenceState.currentIndex ?? player.currentIndex;
    if (folder != null &&
        queue != null &&
        queue.isNotEmpty &&
        current != null &&
        current >= 0 &&
        current < queue.length) {
      if (delta > 0) {
        final target = current + 1;
        if (target >= queue.length) return false;
        return playQueue(
          folderPath: folder,
          audio: queue,
          index: target,
          partial: _partial,
          fullQueue: _fullQueue,
          userInitiated: userInitiated,
        );
      }
      // 听书惯例：上一集在本集已听 >5s（或已是首集）→ 回本集开头；否则真切上一集。
      if (current <= 0 || player.position > const Duration(seconds: 5)) {
        return switchToIndex(
          current,
          position: 0,
          userInitiated: userInitiated,
        );
      }
      return switchToIndex(current - 1, userInitiated: userInitiated);
    }
    final sequence = player.sequenceState.sequence;
    if (current == null || sequence.isEmpty) return false;
    final target = (current + delta).clamp(0, sequence.length - 1);
    final replayCurrent =
        delta < 0 &&
        (target == current || player.position > const Duration(seconds: 5));
    final seekIndex = replayCurrent ? current : target;
    if (userInitiated) {
      AudioRouteGuard.noteUserPlay();
      WebDavSleepTimer.noteInteraction();
    }
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() =>
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    final ok = await PlayerUtils.seekWithResult(
      Duration.zero,
      index: seekIndex,
    );
    if (!ok) return false;
    final audible = await PlayerUtils.ensureAudibleAfterSkip(
      expectedIndex: seekIndex,
      verify: true,
      shouldAbort: aborted,
    );
    return audible || aborted();
  }

  static Future<void> _loadQueue({
    required String folderPath,
    required List<BaiduEntry> audio,
    required int index,
    bool? partial,
    List<BaiduEntry>? fullQueue,
    int? requestSeq,
  }) async {
    var resumeRestoredOld = false;
    // 恢复旧队列出声前要确认失败期间用户没有暂停/睡眠定时未收尾/被来电打断。
    final pauseBaseline = AudioRouteGuard.lastUserPauseAt;
    final firesBaseline = WebDavSleepTimer.fires;
    // 与冷启恢复 / 离线子集升级共用队列写锁：换书不会被在途的旧队列升级盖掉。
    try {
      await runQueueWrite(() async {
        // 等锁期间用户已点别的新请求：过期请求不能停当前播放器，直接作废。
        if (requestSeq != null && requestSeq != _playSeq) return;
        // 这份队列是不是「离线缓存子集」：调用方明确传 partial=true（离线回退 /
        // 缓存页点播）或者当前登记的就是同一份子集在重装。标记必须留住：
        // partial 期间不写「上次在听」/进度（子集下标与完整队列无关），
        // 网络恢复后还要按 fsId 升级回完整队列。
        final wasPartial =
            _partial && _queueFolder == folderPath && _sameFsIds(_queue, audio);
        final previousFull = _fullQueue;
        // 失败回滚快照：原生装载失败时不能留下「业务层已登记新书、播放器还是旧队列」。
        final prevQueue = _queue;
        final prevFolder = _queueFolder;
        final prevPartial = _partial;
        final prevFull = _fullQueue;
        final prevPersistedIndex = _lastPersistedIndex;
        final prevCacheIndex = BaiduCacheManager.instance.currentIndex;
        final prevStoppedByError = _stoppedByError;
        final prevStoppedAt = _stoppedAt;
        final prevStoppedByAuthError = _stoppedByAuthError;
        final prevPosition = player.position;
        final prevWasPlaying =
            player.playing &&
            player.processingState != ProcessingState.completed;
        // 确认请求仍有效后才停旧队列；stop 回来后再核一次，期间新点击/换源则放弃。
        await _stopOldQueueForWrite();
        if (requestSeq != null && requestSeq != _playSeq) return;
        // 先登记缓存窗口再装载队列：装载过程会触发 currentIndex 事件，此刻
        // 监听器若还拿着上一本书的快照，会把旧书的集下进旧目录。
        BaiduCacheManager.instance.setPlaylist(
          folderPath: folderPath,
          entries: audio,
          startIndex: index,
        );
        // 播放中途断流恢复要用到队列快照（重装当前集、从原位置续播）。
        // rememberQueue 会把 partial/fullQueue 复位（用户主动开播默认整本）。
        rememberQueue(folderPath, audio);
        if (partial ?? wasPartial) {
          _partial = true;
          _fullQueue = fullQueue ?? (wasPartial ? previousFull : null);
        }
        // 上一队列播完时 playing 是残留 true：先 pause，装好新队列后
        // ensureAudibleAfterSkip 才能真的把 play 发到平台。
        if (player.processingState == ProcessingState.completed) {
          await PlaybackController.pauseWithinQueueLock(
            timeout: const Duration(seconds: 5),
          );
        }
        final privacy = WebDavPrefs.privacyMode;
        try {
          await player
              .setAudioSources([
                for (var i = 0; i < audio.length; i++)
                  BaiduStreamAudioSource(
                    fsId: audio[i].fsId,
                    path: audio[i].path,
                    name: audio[i].name,
                    size: audio[i].size,
                    folderPath: folderPath,
                    fileIndex: i,
                    fileCount: audio.length,
                    privacy: privacy,
                    privacyTitle: '♪ ${i + 1}/${audio.length}',
                    dlinkCache: _dlinkCache,
                  ),
              ], initialIndex: index)
              .timeout(_loadTimeout);
          // 装载后置条件：真实序列长度、目标下标与 MediaItem fsId 必须全部落地，
          // 不能只以 setAudioSources 没抛异常作为成功。
          final afterTag = player.sequenceState.currentSource?.tag;
          final afterIndex =
              player.sequenceState.currentIndex ?? player.currentIndex;
          if (player.sequence.length != audio.length ||
              afterIndex != index ||
              afterTag is! MediaItem ||
              afterTag.id != 'baidu_${audio[index].fsId}') {
            throw StateError('baidu load queue postcondition failed');
          }
        } catch (e) {
          // 真正的事务回滚：业务层恢复旧快照的同时，必须把原生播放器也恢复成
          // 旧队列（尽量回到原下标/原位置）；原生也恢复不了就清掉业务登记，
          // 绝不出现「业务层说旧队列还在、原生播放器却已经停了」的假回滚。
          var restoredNative = false;
          if (prevQueue != null && prevFolder != null && prevQueue.isNotEmpty) {
            final restoreIndex =
                prevCacheIndex >= 0 && prevCacheIndex < prevQueue.length
                ? prevCacheIndex
                : 0;
            try {
              final oldSources = <BaiduStreamAudioSource>[
                for (var i = 0; i < prevQueue.length; i++)
                  BaiduStreamAudioSource(
                    fsId: prevQueue[i].fsId,
                    path: prevQueue[i].path,
                    name: prevQueue[i].name,
                    size: prevQueue[i].size,
                    folderPath: prevFolder,
                    fileIndex: i,
                    fileCount: prevQueue.length,
                    privacy: WebDavPrefs.privacyMode,
                    privacyTitle: '♪ ${i + 1}/${prevQueue.length}',
                    dlinkCache: _dlinkCache,
                  ),
              ];
              await player
                  .setAudioSources(
                    oldSources,
                    initialIndex: restoreIndex,
                    initialPosition: prevPosition,
                  )
                  .timeout(_loadTimeout);
              final oldTag = player.sequenceState.currentSource?.tag;
              final oldIndex =
                  player.sequenceState.currentIndex ?? player.currentIndex;
              restoredNative =
                  player.sequence.length == prevQueue.length &&
                  oldIndex == restoreIndex &&
                  oldTag is MediaItem &&
                  oldTag.id == 'baidu_${prevQueue[restoreIndex].fsId}';
            } catch (restoreError) {
              LogUtils.loge(
                'BAIDU',
                'restore old native queue failed: ${restoreError.runtimeType}',
              );
            }
          }
          if (restoredNative) {
            _queue = prevQueue;
            _queueFolder = prevFolder;
            _partial = prevPartial;
            _fullQueue = prevFull;
            _lastPersistedIndex = prevPersistedIndex;
            _stoppedByError = prevStoppedByError;
            _stoppedAt = prevStoppedAt;
            _stoppedByAuthError = prevStoppedByAuthError;
            final restoredQueue = prevQueue!;
            final restoredFolder = prevFolder!;
            final restoreIndex =
                prevCacheIndex >= 0 && prevCacheIndex < restoredQueue.length
                ? prevCacheIndex
                : 0;
            BaiduCacheManager.instance.setPlaylist(
              folderPath: restoredFolder,
              entries: restoredQueue,
              startIndex: restoreIndex,
            );
            resumeRestoredOld = prevWasPlaying;
          } else {
            // 旧队列不存在或恢复失败：清掉业务登记，界面/缓存页不再误以为旧书仍可播。
            _queue = null;
            _queueFolder = null;
            _partial = false;
            _fullQueue = null;
            _lastPersistedIndex = null;
            _stoppedByError = false;
            _stoppedAt = null;
            _stoppedByAuthError = false;
            BaiduCacheManager.instance.clearPlaylist();
          }
          rethrow;
        }
        // 装载成功才记「上次在听」：装载失败的书不该下次启动又被恢复出来。
        // 百度开播 = 「最后听的是百度」（同时互斥清掉 WebDAV 记录）。
        // 缓存子集（_partial）不写：子集下标与完整队列无关，写了会把完整快照
        // 覆盖成只剩缓存的那几集，下次在线冷启就按错的下标续播。
        if (!_partial) {
          saveLastPlaying(folderPath: folderPath, entries: audio, index: index);
        }
      });
    } catch (e) {
      // 旧队列已恢复且原来在播：释放全局写锁后再恢复出声；失败期间若用户已暂停/
      // 睡眠定时收尾/来电打断则保持静默。新请求失败仍如实抛给调用方。
      final stillWantsPlay =
          AudioRouteGuard.lastUserPauseAt == pauseBaseline &&
          WebDavSleepTimer.fires == firesBaseline &&
          !WebDavSleepTimer.stoppedByTimer &&
          !AudioRouteGuard.isInterrupted;
      if (resumeRestoredOld && stillWantsPlay) {
        try {
          await PlayerUtils.ensureAudibleAfterSkip(
            shouldAbort: () =>
                AudioRouteGuard.lastUserPauseAt != pauseBaseline ||
                WebDavSleepTimer.fires != firesBaseline ||
                WebDavSleepTimer.stoppedByTimer ||
                AudioRouteGuard.isInterrupted,
          );
        } catch (_) {}
      }
      rethrow;
    }
  }
}
