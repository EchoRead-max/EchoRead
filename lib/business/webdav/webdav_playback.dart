import 'dart:async';
import 'dart:io';

import 'package:echoread/business/background/background_task_scheduler.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/player/resume_rewind.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart' as book_files;
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_episode_order.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_resume.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

part 'webdav_playback_types.dart';
part 'webdav_playback_playlist.dart';
part 'webdav_playback_loader.dart';
part 'webdav_playback_recovery.dart';
part 'webdav_playback_tick.dart';

/// WebDAV 播放接入：建播放队列、记进度、启动续播、出错后自动恢复。
///
/// 每条 [MediaItem] 的 extras 里带 `sourceType == 'webdav'`，main.dart 的全局
/// 监听据此处理进度。已缓存的文件用本地源（离线可播、不耗流量），其余走带认证头的流。
///
/// 出错恢复要特别注意：iOS 上播放流出错后，just_audio 会把系统播放队列整个清空并
/// 停在空闲态。这时 seek 不起作用、play 也不重新装队列（显示在播、其实没声音），
/// 只有重新载入整个队列才能接着播。所以这里的恢复一律走「重新载入 + 回到上次位置」。
class WebDavPlayback {
  WebDavPlayback._();

  static const String sourceType = 'webdav';

  static const Duration _loadTimeout = Duration(seconds: 30);
  static const Duration _saveInterval = Duration(seconds: 5);
  /// 锁屏/后台的进度落盘周期：没人看界面，少写几次盘；切后台/暂停时会 flush 补上。
  static const Duration _saveIntervalBackground = Duration(seconds: 15);
  /// 换书/续播前列整本书清单的总预算。CD2 这类网盘代理一次 PROPFIND 要 1-2 秒，
  /// 大部头（几十个子目录）走完加内部重试轻松超过 15 秒——预算给太小，换书就
  /// 「经常播放不了」。内部单次请求有 20s 超时×3 次重试，这里只是防挂死的天花板。
  static const Duration listBookTimeout = Duration(seconds: 60);
  static const Duration _listTimeout = listBookTimeout;

  /// 出错后重新载入，稳定播放这么久才算恢复成功，重试次数归零。
  static const Duration _settleTime = Duration(seconds: 10);

  /// 自动恢复的重试间隔。用完还不行就停下来告诉用户。
  static const List<Duration> _defaultRecoverDelays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
  ];

  /// 测试注入：把恢复退避缩短，避免用例等 7 秒以上。
  @visibleForTesting
  static List<Duration>? recoverDelaysForTesting;

  static List<Duration> get _recoverDelays => recoverDelaysForTesting ?? _defaultRecoverDelays;

  /// 断网后最多等这么久；超时就不自动续播了，位置照常记着。
  static const Duration _resumeWaitLimit = Duration(minutes: 30);

  /// 每次载入加一。启动续播要等网络，期间用户可能已经手动选了书。
  static int _generation = 0;

  /// 手动切集令牌：连续快速点击/锁屏与前台同时切集时，只有最新一次切集
  /// 能提交结果；旧任务晚到的 seek/重载/播放不得覆盖新目标，也不得误报错误。
  static int _manualSwitchSeq = 0;

  /// 手动切集的「出声验收」正在进行（计数：并发/被顶掉的旧验收都要各自
  /// 正确收尾，不能用单个 token 判断清标志，否则旧验收晚收尾会漏清或误清）。
  /// 验收里的 pause+play 是内部动作，trackState 的「暂停」分支要跳过（否则它
  /// 会把 _wantPlaying 抹成 false + 记 _pausedAt，后续恢复重载就停在暂停态）。
  /// 用户主动暂停走 noteUserPause() 自己清 _wantPlaying，不靠 trackState 这一分支。
  static int _verifyingManualSwitch = 0;

  /// 同一份播放请求正在装载时复用它的结果：界面双击、或「继续收听」和
  /// 书架行同时触发同一本书时，不应该取消第一次请求——那会打断正在列
  /// 目录/装队列的加载，还可能白耗服务器请求。只有最新一次请求能命中缓存。
  static ({String key, int seq, Future<WebDavPlayResult> future})? _pendingPlay;
  static int _playRequestSeq = 0;

  static bool _loading = false;

  /// 载入刚结束的一小段时间里进度流会先报 0（还没跳到起始位置），这时不能落盘，
  /// 否则被杀掉后进度就丢了。
  static DateTime? _holdPersistUntil;

  /// 当前队列对应的服务器、清单。自动恢复、离线子集换完整队列时用。
  static WebDavConfig? _config;
  static List<WebDavEntry> _files = const [];
  static bool _partial = false;

  /// 当前队列里是否还有未缓存（要走网络）的集。断网时据此决定是否切到本地缓存。
  static bool _queueHasRemote = false;

  // 暂停回退基线已收敛到全局共享的 ResumeRewindTracker.shared（消除与 main 的双状态机）。
  static DateTime? _lastSavedAt;
  static String? _lastSavedKey;
  static bool _dirty = false;

  /// 最近一次确认过的播放位置（哪一集的第几秒）。出错恢复从这里接着播。
  static ({int index, double position})? _lastGood;

  /// 测试用：flush 的额外等待钩子（模拟「落盘很慢，期间用户切书/暂停」）。
  @visibleForTesting
  static Future<void> Function()? flushHook;

  /// 测试用：当前载入的文件清单与 partial 标记（验证升级后用的是最新清单）。
  @visibleForTesting
  static List<WebDavEntry> get filesForTesting => _files;

  @visibleForTesting
  static bool get partialForTesting => _partial;

  /// 测试用：载入/重载链是否还在跑（错误恢复要等它收尾才能清载入态）。
  @visibleForTesting
  static bool get loadingForTesting => _loading;

  /// 测试用：观察「用户/连播想要在播」的意图标记，锁屏连播竞态回归。
  @visibleForTesting
  static bool get wantPlayingForTesting => _wantPlaying;

  /// 测试用：撤销网络状态监听，让下一个用例能重新挂上自己的监听。
  @visibleForTesting
  static void resetNetworkWatcherForTesting() {
    _watchingNetwork = false;
    WebDavNetwork.status.removeListener(_onNetworkChanged);
    _advanceRetryTimer?.cancel();
    _advanceRetryTimer = null;
    _advanceRetryTries = 0;
    _advanceAudibleCheckTimer?.cancel();
    _advanceAudibleCheckTimer = null;
    _advanceAudibleCheckTries = 0;
    _advancePauseAt = null;
    _verifyingManualSwitch = 0;
    _pausedAtCompleted = false;
    _pendingAdvanceIndex = null;
    _pendingPartialAdvanceIndex = null;
    _pendingAdvanceBookPath = null;
    _pendingPartialAdvanceBookPath = null;
    _advanceFromIndex = null;
    _resumeAfterNetworkGiveUp = false;
    _resumeAfterNetworkDeadline = null;
    _resumeRetryTimer?.cancel();
    _resumeRetryTimer = null;
    _resumeRetryTries = 0;
    recoverDelaysForTesting = null;
    _lastErrorIndex = null;
    _pendingErrorIndex = null;
    _pendingPlay = null;
    _playRequestSeq = 0;
    _outroArmKey = null;
    _outroArmMinPos = Duration.zero;
    _lastGiveUpAt = null;
    PlaybackIoGate.resetForTesting();
    flushHook = null;
  }

  /// 自动缓存预取的当前播放下标：同一集只触发一次，切集时把窗口往前推。
  static int? _prefetchIndex;

  /// 整本书都已经在本地：这次会话不再为它排自动缓存任务。
  static bool _bookFullyCached = false;

  /// 出错前用户是不是要听的（按了播放）。
  static bool _wantPlaying = false;
  static int _recoveries = 0;

  /// 在线时因临时错误降级到部分缓存后，把完整列表换回来的定时器/次数。
  static Timer? _partialUpgradeTimer;
  static int _partialUpgradeTries = 0;
  /// 因 401/403 认证失败或 404 文件缺失降级到缓存队列时置 true：
  /// 这种错误在线也不会靠「过几秒重列目录」变好，挂起自动 partialUpgrade
  /// 避免每 60 秒打一次注定失败/401 的请求。用户重新 play 或切歌时清除。
  static bool _holdPartialUpgrade = false;
  static bool _advancingAfterCompleted = false;
  static bool _extendingPartial = false;
  static Timer? _advanceRetryTimer;
  static int _advanceRetryTries = 0;
  /// 连播切到下一集后的一次性「确认真的出声」校验：锁屏/后台下 just_audio 的
  /// play() 在 audioSession.setActive(true) 返回 false 时会把 playing 置回 false
  /// 且不发平台 play 请求（fire-and-forget 的 startPlayback 捕不到），表现为
  /// 「已切到下一集却不出声」。超时仍未出声就补一次 pause+play。
  static Timer? _advanceAudibleCheckTimer;
  static int _advanceAudibleCheckTries = 0;
  /// completed 后正在推进的那一集：切集失败/重试期间，[_currentRelPath]
  /// 必须仍把它当「当前集」，不能用已经对齐到下一集的 [_lastGood] 再 +1。
  static int? _advanceFromIndex;

  /// 切集/连播正在把播放挪向的目标集下标：落定前（或 30 秒超时前），position
  /// tick 若还带着旧集的 extras，不得覆盖恢复基准 [_lastGood]——否则切集/重载
  /// 的 await 窗口里残余的旧集 tick 会把基准拉回旧集，失败恢复就回到刚弃掉的
  /// 那一集（连播重放上一集末尾、手动切集无声回旧集的病根）。
  static int? _switchTargetIndex;
  static DateTime? _switchTargetAt;

  static void _armSwitchTarget(int index) {
    _switchTargetIndex = index;
    _switchTargetAt = DateTime.now();
  }

  static void _clearSwitchTarget() {
    _switchTargetIndex = null;
    _switchTargetAt = null;
  }

  /// 自动连播内部 pause 的时刻：锁屏下 pause 的 playing=false/ready 事件可能
  /// 在 _advancingAfterCompleted 清掉后才到，不能把它当用户暂停而抹掉 _wantPlaying。
  static DateTime? _advancePauseAt;

  /// completed 时正好有一次载入/升级在跑：记住是「哪一集播完了」，
  /// 等载入结束再补一次切集，不能因为 _loading 把连播直接吞掉。
  static int? _pendingAdvanceIndex;
  static int? _pendingPartialAdvanceIndex;
  static String? _pendingAdvanceBookPath;
  static String? _pendingPartialAdvanceBookPath;

  /// 当前队列的书身份。completed 时 currentItem 可能已经被平台清空，
  /// 不能只靠 extras 取 bookPath，否则重载下一集会拿空路径。
  static String _loadedBookPath = '';
  static String _loadedBookName = '';
  static bool _recovering = false;
  static bool _resumeWhenOnline = false;
  static DateTime? _resumeDeadline;
  static DateTime? _resumeWaitStartedAt;
  /// 系统显示在线但服务器不可达：三轮退避后先暂停，等网络事件/定时探测
  /// 再自动续播（电梯里播到下一集开头报错、出来却不再动的场景）。
  static bool _resumeAfterNetworkGiveUp = false;
  static DateTime? _resumeAfterNetworkDeadline;
  static Timer? _resumeRetryTimer;
  static int _resumeRetryTries = 0;
  static int? _pendingErrorIndex;
  static int? _lastErrorIndex;
  static DateTime? _recoveredAt;
  static bool _watchingNetwork = false;

  /// 每个文件只自动跳一次的记号（书#文件）。
  static String? _skipIntroDone;
  static String? _skipOutroDone;
  static final OutroSkipGate _outroSkipGate = OutroSkipGate();

  /// 片尾跳过武装：本集见过的最小位置（key 变化时重置）。
  static String? _outroArmKey;
  static Duration _outroArmMinPos = Duration.zero;

  // ------------------------------------------------------------ 当前播放

  static MediaItem? get currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    return tag is MediaItem ? tag : null;
  }

  static bool get isCurrentSource =>
      currentItem?.extras?['sourceType'] == sourceType;

  /// 播放器现在被别的源（百度）占据：WebDAV 的自主触发（网络监听、部分队列
  /// 升级定时器、凭据钩子）不能再动队列——`_files`/`_partial` 这些会话状态在
  /// 换源时不清空，没这道门就会拿旧 WebDAV 书顶掉正在播的百度书。
  /// extras 被平台清空（iOS 出错 removeAll → currentItem == null）不算「被占据」：
  /// 那正是 WebDAV 自己要恢复的现场。
  static bool get _playerTakenByOtherSource {
    final item = currentItem;
    return item != null && !isCurrentSource;
  }

  static WebDavNowPlaying? nowPlaying() {
    final item = currentItem;
    final extras = item?.extras;
    if (item == null || extras == null || extras['sourceType'] != sourceType) return null;
    final bookPath = extras['webdavBookPath'] as String? ?? '';
    final index = _asInt(extras['webdavFileIndex']);
    return WebDavNowPlaying(
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? '',
      fileIndex: index,
      fileCount: _asInt(extras['webdavFileCount']),
      filePath: extras['webdavFilePath'] as String? ?? (extras['webdavFileName'] as String? ?? ''),
      partial: extras['webdavPartial'] == true,
      coverUrl: extras['webdavCoverUrl'] as String? ?? '',
      coverNeedsAuth: extras['webdavCoverAuth'] == true,
      scopeKey: extras['webdavScopeKey'] as String? ?? '',
    );
  }

  /// 当前播放的是不是 [identity] 这本书。
  ///
  /// 旧数据没有 scopeKey 时按当前配置兼容；两台服务器同路径时不会误判成同一本。
  static bool isPlaying(BookIdentity identity) {
    final now = nowPlaying();
    return now != null && now.identity.matches(identity, currentScopeKey: WebDavStore.currentScopeKey);
  }

  /// 当前播放到哪儿了（睡眠定时用）。
  static WebDavPlayPoint? currentPoint() {
    final item = currentItem;
    final extras = item?.extras;
    if (item == null || extras == null || extras['sourceType'] != sourceType) return null;
    final bookPath = extras['webdavBookPath'] as String? ?? '';
    if (bookPath.isEmpty) return null;
    final index = _asInt(extras['webdavFileIndex']);
    var filePath = extras['webdavFilePath'] as String? ?? '';
    if (filePath.isEmpty && index >= 0 && index < _files.length) {
      filePath = _files[index].relPathUnder(bookPath);
    }
    return (
      scopeKey: extras['webdavScopeKey'] as String? ?? '',
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? '',
      filePath: filePath,
      index: index,
      position: player.position.inMilliseconds / 1000.0,
    );
  }

  /// 由保存的进度算出从哪里开始。
  static ({int index, double position}) resolveStart(
    WebDavProgress? progress,
    List<WebDavEntry> files,
    String bookPath,
  ) => WebDavProgress.resolveStart(progress, files, bookPath);

  static DateTime? _lastGiveUpAt;

  // ---------------------------------------------------------------- 音频会话中断

  /// 中断/耳机路由恢复已抽到与音源无关的 [AudioRouteGuard]：百度网盘播放
  /// 接完电话、蓝牙重连同样会自动续播（旧实现只认 WebDAV 源）。
  /// 用户在 completed（播完停在末尾）时明确按过暂停：之后的自动连播/回网补切集
  /// 必须让位，直到用户重新发起播放（noteUserPlay）或真正重新出声。
  static bool _pausedAtCompleted = false;

  /// 退到后台、被系统回收之前调用：把还没落盘的进度补上，并等它真正写完。
  static Future<void> flush() async {
    // 已经听过的时长先落盘（后台还在出声的话计时不断开）。
    WebDavListenLog.flush();
    if (_dirty && !_loading) {
      final good = _lastGood;
      _persist(_currentExtras(), good?.position ?? player.position.inMilliseconds / 1000.0, DateTime.now());
    }
    // 进度写盘是异步排队的：等链上所有写入真正完成，flush 才算结束。
    final hook = flushHook;
    if (hook != null) await hook();
    await WebDavStore.flushWrites();
  }

  static Map<String, dynamic> _currentExtras() => currentItem?.extras ?? const {};

  /// 恢复备份后调用：进度表刚被外部改写。节拍簿记全部作废；正在播的书按
  /// （可能是新来的）恢复进度重载——否则 ≤5 秒内的进度节拍会用「旧位置 +
  /// 新时间戳」把恢复结果覆盖回去，下次自动备份还会把旧进度写回服务器。
  static Future<void> onProgressRestored() async {
    _lastSavedAt = null;
    _lastSavedKey = null;
    _dirty = false;
    _holdPersistUntil = null;
    final config = _config;
    final bookPath = _loadedBookPath;
    if (config == null || bookPath.isEmpty) return;
    final extras = _currentExtras();
    if (extras['sourceType'] != sourceType) return; // 没在播 WebDAV：复位簿记就够
    final bookName = extras['webdavBookName'] as String? ?? '';
    // completed 后 just_audio 的 playing 仍是残留 true：这时恢复备份不能
    // 突然把已经播完的书重新响起来。
    final wasPlaying = player.playing && player.processingState != ProcessingState.completed;
    try {
      final prepared = await prepareResume(config, bookPath);
      if (prepared.files.isEmpty) return;
      await play(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        audioFiles: prepared.files,
        autoPlay: wasPlaying,
        resume: true,
        partialList: prepared.partial,
        // 同 _continueBook / resumeLastOnLaunch：缓存兜底重建的清单没有版本
        // 验证器，在线时会被判 UNKNOWN 回退网络流；恢复备份后仍应优先本地。
        preferLocalCache: prepared.usedCache,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'reload after restore failed: $e');
    }
  }

  /// completed 时 iOS 偶尔拿不到 currentSource tag（extras 为空），_persist 会
  /// 静默跳过——「整本听完」落不了盘：不触发听完清理、下次启动从头播。
  /// 这里用会话内的书路径 + 队列下标构造进度兜底，位置记满时长（=听完）。
  static void _persistCompletedFallback(double durationSeconds, DateTime now) {
    final idx = _currentQueueIndex();
    final bookPath = _loadedBookPath;
    if (idx < 0 || idx >= _files.length || bookPath.isEmpty) return;
    final entry = _files[idx];
    final config = _config;
    _lastSavedAt = now;
    _lastSavedKey = '$bookPath#$idx';
    _dirty = false;
    WebDavStore.saveProgress(WebDavProgress(
      bookPath: bookPath,
      fileIndex: idx,
      fileName: entry.name,
      filePath: entry.relPathUnder(bookPath),
      positionInFile: durationSeconds,
      fileDuration: durationSeconds,
      fileCount: _files.length,
      partialList: _partial,
      updatedAt: now.toIso8601String(),
    ), scopeKey: config == null ? null : WebDavApi(config).scopeKey);
  }

  /// 当前集在 WebDAV 队列里的下标。completed 时 currentSource 偶尔拿不到 tag，
  /// 用 just_audio 的 currentIndex 兜底，避免自动连播直接放弃。
  static int _currentQueueIndex() {
    // ❗不能用 _asInt：它对缺失键回 0（0>=0 恒真），兜底永远走不到——
    // tag 丢失时当前集被错当成第 0 集，completed 连播会跳错集。
    final raw = _currentExtras()['webdavFileIndex'];
    if (raw is num && raw.toInt() >= 0) return raw.toInt();
    return player.currentIndex ?? -1;
  }

  static void _persist(Map<String, dynamic> extras, double positionSeconds, DateTime now) {
    if (extras['sourceType'] != sourceType) return;
    final bookPath = extras['webdavBookPath'];
    if (bookPath is! String || bookPath.isEmpty) return;
    final durationMs = player.duration?.inMilliseconds;
    final index = _asInt(extras['webdavFileIndex']);
    _lastSavedAt = now;
    _lastSavedKey = '$bookPath#$index';
    _dirty = false;
    final config = _config;
    WebDavStore.saveProgress(WebDavProgress(
      bookPath: bookPath,
      fileIndex: index,
      fileName: extras['webdavFileName'] as String? ?? '',
      filePath: extras['webdavFilePath'] as String? ?? '',
      positionInFile: positionSeconds,
      fileDuration: durationMs == null ? 0.0 : durationMs / 1000.0,
      fileCount: _asInt(extras['webdavFileCount']),
      partialList: extras['webdavPartial'] == true,
      updatedAt: now.toIso8601String(),
    ), scopeKey: config == null ? null : WebDavApi(config).scopeKey);
  }

  static int _asInt(Object? value) => value is num ? value.toInt() : 0;
  // ---- 转发到 webdav_playback_playlist.dart（_WebDavPlaybackPlaylist）
static String extensionOf(String fileName) => _WebDavPlaybackPlaylist.extensionOf(fileName);
static bool isAudioEntry(WebDavEntry entry) => _WebDavPlaybackPlaylist.isAudioEntry(entry);
static bool isPlayableEntry(WebDavEntry entry) => _WebDavPlaybackPlaylist.isPlayableEntry(entry);
static bool isPlayable(WebDavEntry entry, {required bool ios}) => _WebDavPlaybackPlaylist.isPlayable(entry, ios: ios);
static bool isImageEntry(WebDavEntry entry) => _WebDavPlaybackPlaylist.isImageEntry(entry);
static String displayName(String fileName) => _WebDavPlaybackPlaylist.displayName(fileName);
static List<WebDavEntry> audioFilesOf(List<WebDavEntry> entries) => _WebDavPlaybackPlaylist.audioFilesOf(entries);
static bool canReuseQueue(String bookPath, List<WebDavEntry> files) => _WebDavPlaybackPlaylist.canReuseQueue(bookPath, files);
static WebDavEntry? pickCoverEntry(List<WebDavEntry> entries) => _WebDavPlaybackPlaylist.pickCoverEntry(entries);
static String episodeTitle(WebDavEntry entry, String bookPath) => _WebDavPlaybackPlaylist.episodeTitle(entry, bookPath);
static Future<book_files.WebDavBookPlaylist> listBookPlaylist(
    WebDavConfig config,
    String bookPath, {
    bool force = false,
  }) => _WebDavPlaybackPlaylist.listBookPlaylist(config, bookPath, force: force);
static bool shouldSortEpisodes(String bookPath, {required String scopeKey}) => _WebDavPlaybackPlaylist.shouldSortEpisodes(bookPath, scopeKey: scopeKey);
static List<WebDavEntry> applyEpisodeSort(
    String bookPath,
    List<WebDavEntry> files, {
    required String scopeKey,
    List<book_files.WebDavBookGroup>? groups,
  }) => _WebDavPlaybackPlaylist.applyEpisodeSort(bookPath, files, scopeKey: scopeKey, groups: groups);
static Future<({List<WebDavEntry> files, bool partial})> loadPlaylist(
    WebDavConfig config,
    String bookPath, {
    bool force = false,
  }) => _WebDavPlaybackPlaylist.loadPlaylist(config, bookPath, force: force);

  // ---- 转发到 webdav_playback_loader.dart（_WebDavPlaybackLoader）
static String playRequestKey({
    required WebDavConfig config,
    required String bookPath,
    required List<WebDavEntry> audioFiles,
    int startIndex = 0,
    double seekSeconds = 0,
    bool autoPlay = true,
    bool resume = false,
    bool partialList = false,
    bool preferLocalCache = false,
  }) => _WebDavPlaybackLoader.playRequestKey(config: config, bookPath: bookPath, audioFiles: audioFiles, startIndex: startIndex, seekSeconds: seekSeconds, autoPlay: autoPlay, resume: resume, partialList: partialList, preferLocalCache: preferLocalCache);
static Future<WebDavPlayResult> play({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> audioFiles,
    int startIndex = 0,
    double seekSeconds = 0,
    bool autoPlay = true,
    bool resume = false,
    bool partialList = false,
    bool preferLocalCache = false,
  }) => _WebDavPlaybackLoader.play(config: config, bookPath: bookPath, bookName: bookName, audioFiles: audioFiles, startIndex: startIndex, seekSeconds: seekSeconds, autoPlay: autoPlay, resume: resume, partialList: partialList, preferLocalCache: preferLocalCache);
static Future<bool> _reload({
    required bool autoPlay,
    int startIndex = 0,
    double seekSeconds = 0,
    bool resume = false,
    bool? preferLocalCache,
  }) => _WebDavPlaybackLoader._reload(autoPlay: autoPlay, startIndex: startIndex, seekSeconds: seekSeconds, resume: resume, preferLocalCache: preferLocalCache);
static Future<({List<WebDavEntry> files, bool partial, int cachedCount, bool usedCache})> prepareResume(
    WebDavConfig config,
    String bookPath,
  ) => _WebDavPlaybackLoader.prepareResume(config, bookPath);
static Future<void> resumeLastOnLaunch({required bool autoPlay}) => _WebDavPlaybackLoader.resumeLastOnLaunch(autoPlay: autoPlay);
static Future<void> revalidateCacheResume(WebDavConfig config, String bookPath) => _WebDavPlaybackLoader.revalidateCacheResume(config, bookPath);
static int cacheStartIndex(WebDavConfig config, String bookPath, List<WebDavEntry> files) => _WebDavPlaybackLoader.cacheStartIndex(config, bookPath, files);
static Future<void> replayFromStart() => _WebDavPlaybackLoader.replayFromStart();
static Future<bool> skipEpisode(int delta, {bool userInitiated = true}) => _WebDavPlaybackLoader.skipEpisode(delta, userInitiated: userInitiated);
static Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true}) => _WebDavPlaybackLoader.switchToIndex(index, position: position, userInitiated: userInitiated);
static Future<bool> next({bool userInitiated = true}) => _WebDavPlaybackLoader.next(userInitiated: userInitiated);
static Future<bool> seekTo(int index, {double position = 0}) => _WebDavPlaybackLoader.seekTo(index, position: position);
static WebDavSleepStop? sleepStopOf(BookIdentity identity) => _WebDavPlaybackLoader.sleepStopOf(identity);
static Future<bool> restartFromSleepStop() => _WebDavPlaybackLoader.restartFromSleepStop();
static Future<void> resetProgress(String bookPath, {String? scopeKey}) => _WebDavPlaybackLoader.resetProgress(bookPath, scopeKey: scopeKey);

  // ---- 转发到 webdav_playback_recovery.dart（_WebDavPlaybackRecovery）
static bool handleError(PlayerException error) => _WebDavPlaybackRecovery.handleError(error);
static Future<void> _recoverNow() => _WebDavPlaybackRecovery._recoverNow();
static Future<void> _pauseWithDeadline() => _WebDavPlaybackRecovery._pauseWithDeadline();
static void _ensureWatchingNetwork() => _WebDavPlaybackRecovery._ensureWatchingNetwork();
static void _onNetworkChanged() => _WebDavPlaybackRecovery._onNetworkChanged();
static void releasePartialUpgradeHold() => _WebDavPlaybackRecovery.releasePartialUpgradeHold();
static void _schedulePartialUpgrade({Duration delay = const Duration(seconds: 3)}) => _WebDavPlaybackRecovery._schedulePartialUpgrade(delay: delay);
static Future<bool> _shouldReloadForLocal(int index) => _WebDavPlaybackRecovery._shouldReloadForLocal(index);
static Future<bool> _extendPartialFromCache({required bool advanceAfterCompleted}) => _WebDavPlaybackRecovery._extendPartialFromCache(advanceAfterCompleted: advanceAfterCompleted);
static void _persistOnCompleted() => _WebDavPlaybackRecovery._persistOnCompleted();
static Future<void> _advanceAfterCompleted({bool wrapToFirst = false}) => _WebDavPlaybackRecovery._advanceAfterCompleted(wrapToFirst: wrapToFirst);
static void _scheduleAdvanceAudibleCheck(int expectedIndex, String expectedBookPath) => _WebDavPlaybackRecovery._scheduleAdvanceAudibleCheck(expectedIndex, expectedBookPath);
static Future<void> _upgradePartial({bool advanceAfterCompleted = false}) => _WebDavPlaybackRecovery._upgradePartial(advanceAfterCompleted: advanceAfterCompleted);

  // ---- 转发到 webdav_playback_tick.dart（_WebDavPlaybackTick）
static String? skipBookKey(Map<String, dynamic> extras) => _WebDavPlaybackTick.skipBookKey(extras);
static String? skipScopeKey(Map<String, dynamic> extras) => _WebDavPlaybackTick.skipScopeKey(extras);
static bool isBaiduExtras(Map<String, dynamic> extras) => _WebDavPlaybackTick.isBaiduExtras(extras);
static void maybeAutoSkip(Map<String, dynamic> extras, Duration position) => _WebDavPlaybackTick.maybeAutoSkip(extras, position);
static bool handlePositionTick(Map<String, dynamic> extras, Duration position) => _WebDavPlaybackTick.handlePositionTick(extras, position);
static void noteUserPause() => _WebDavPlaybackTick.noteUserPause();
static void noteUserPlay() => _WebDavPlaybackTick.noteUserPlay();
static void noteUserSeek(Duration position) => _WebDavPlaybackTick.noteUserSeek(position);
static DateTime? get pausedAtForTesting => _WebDavPlaybackTick.pausedAtForTesting;
static Future<void> watchInterruptions() => _WebDavPlaybackTick.watchInterruptions();
static void watchBtResume() => _WebDavPlaybackTick.watchBtResume();
static void disposeBtWatch() => _WebDavPlaybackTick.disposeBtWatch();
static void trackState(PlayerState state) => _WebDavPlaybackTick.trackState(state);

}