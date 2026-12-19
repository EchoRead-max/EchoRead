import 'dart:async';
import 'dart:io' show Platform;

import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart' as book_files;
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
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
import 'package:audio_session/audio_session.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart' show AlertDialog, Text, TextButton;
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart';

/// 一次载入请求的结果。
enum WebDavPlayResult {
  /// 载入成功。
  ok,

  /// 载入失败（断网、服务器出错、文件播不了）。
  failed,

  /// 被后来的请求顶掉了（用户又选了别的书），界面不用提示。
  superseded,
}

/// 当前播放到哪儿了（书、文件相对路径、文件内秒数）。
typedef WebDavPlayPoint = ({
  String scopeKey,
  String bookPath,
  String bookName,
  String filePath,
  int index,
  double position,
});

/// 正在播放的这一集的 WebDAV 上下文，供界面读取。
class WebDavNowPlaying {
  final String bookPath;
  final String bookName;
  final int fileIndex;
  final int fileCount;

  /// 当前文件相对书目录的路径（多碟的书是 `CD2/03.mp3`）。
  final String filePath;

  /// 队列只是已缓存的子集（离线时的兜底），联网后会自动换成完整队列。
  final bool partial;

  /// 封面地址，没有封面时为空串。
  final String coverUrl;

  /// 封面在 WebDAV 上，取图时要带认证头。
  final bool coverNeedsAuth;

  /// 当前队列所属书库（服务器/根路径/账号）的隔离键；旧数据可能为空。
  final String scopeKey;

  const WebDavNowPlaying({
    required this.bookPath,
    required this.bookName,
    required this.fileIndex,
    required this.fileCount,
    required this.filePath,
    required this.partial,
    required this.coverUrl,
    required this.coverNeedsAuth,
    this.scopeKey = '',
  });

  /// 这本书的身份：书库 + 路径（旧数据 scope 为空）。
  BookIdentity get identity => BookIdentity(scopeKey: scopeKey, bookPath: bookPath);
}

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
  static const List<Duration> _recoverDelays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
  ];

  /// 断网后最多等这么久；超时就不自动续播了，位置照常记着。
  static const Duration _resumeWaitLimit = Duration(minutes: 30);

  /// 每次载入加一。启动续播要等网络，期间用户可能已经手动选了书。
  static int _generation = 0;

  /// 载入请求排队执行。并发加载会互相覆盖队列，之后的 seek / play 就错位了。
  static Future<void> _gate = Future<void>.value();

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

  static DateTime? _pausedAt;
  static String? _pausedItemId;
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

  /// 测试用：撤销网络状态监听，让下一个用例能重新挂上自己的监听。
  @visibleForTesting
  static void resetNetworkWatcherForTesting() {
    _watchingNetwork = false;
    WebDavNetwork.status.removeListener(_onNetworkChanged);
    flushHook = null;
  }

  /// 自动缓存预取的当前播放下标：同一集只触发一次，切集时把窗口往前推。
  static int? _prefetchIndex;

  /// 整本书都已经在本地：这次会话不再为它排自动缓存任务。
  static bool _bookFullyCached = false;

  /// 出错前用户是不是要听的（按了播放）。
  static bool _wantPlaying = false;
  static int _recoveries = 0;
  static bool _recovering = false;
  static bool _resumeWhenOnline = false;
  static DateTime? _resumeDeadline;
  static int? _pendingErrorIndex;
  static int? _lastErrorIndex;
  static DateTime? _recoveredAt;
  static bool _watchingNetwork = false;

  /// 每个文件只自动跳一次的记号（书#文件）。
  static String? _skipIntroDone;
  static String? _skipOutroDone;

  // ------------------------------------------------------------ 条目判定

  /// 下面几个判定和播放列表的规则都在 webdav_book_files / webdav_sort 里，
  /// 这里留一层同名入口，页面不用关心规则放在哪个文件。
  static String extensionOf(String fileName) => book_files.extensionOf(fileName);

  static bool isAudioEntry(WebDavEntry entry) => book_files.isAudioEntry(entry);

  static bool isPlayableEntry(WebDavEntry entry) => isPlayable(entry, ios: Platform.isIOS);

  static bool isPlayable(WebDavEntry entry, {required bool ios}) =>
      book_files.isPlayableEntry(entry, ios: ios);

  static bool isImageEntry(WebDavEntry entry) {
    if (entry.isCollection) return false;
    return const {'jpg', 'jpeg', 'png', 'webp'}.contains(extensionOf(entry.name));
  }

  /// 文件名去掉扩展名，用作集名。
  static String displayName(String fileName) => book_files.displayName(fileName);

  /// 目录里能播的音频，保持传入的顺序。
  static List<WebDavEntry> audioFilesOf(List<WebDavEntry> entries) =>
      book_files.audioFilesOf(entries, ios: Platform.isIOS);

  /// 书目录里的封面：优先叫 cover / folder / front 的图，其次第一张图。
  static WebDavEntry? pickCoverEntry(List<WebDavEntry> entries) {
    WebDavEntry? firstImage;
    for (final entry in entries) {
      if (!isImageEntry(entry)) continue;
      firstImage ??= entry;
      final lower = entry.name.toLowerCase();
      final stem = lower.substring(0, lower.length - extensionOf(lower).length - 1);
      if (stem.startsWith('cover') || stem == 'folder' || stem.startsWith('front')) return entry;
    }
    return firstImage;
  }

  /// 多碟的书里，集名带上碟名（`CD2 / 03`），不然锁屏和队列里全是 `01`。
  static String episodeTitle(WebDavEntry entry, String bookPath) {
    final relPath = entry.relPathUnder(bookPath);
    final slash = relPath.lastIndexOf('/');
    final name = displayName(entry.name);
    return slash < 0 ? name : '${relPath.substring(0, slash)} / $name';
  }

  /// 这本书的完整播放列表（多文件夹的书按文件夹顺序连成一张）。
  ///
  /// 有子文件夹没列出来时抛错：拿一份缺了角的清单去恢复播放，会认错集。
  static Future<book_files.WebDavBookPlaylist> listBookPlaylist(
    WebDavConfig config,
    String bookPath, {
    bool force = false,
  }) async {
    final api = WebDavApi(config);
    final top = await WebDavDirCache.list(api, bookPath, force: force);
    final playlist = await book_files.buildWebDavPlaylist(
      list: (path) => WebDavDirCache.list(api, path, force: force),
      bookPath: bookPath,
      topEntries: top,
      ios: Platform.isIOS,
    );
    if (playlist.failedFolders > 0) throw WebDavException('webdav.err_list'.tr());
    return playlist;
  }

  // ------------------------------------------------------------ 当前播放

  static MediaItem? get currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    return tag is MediaItem ? tag : null;
  }

  static bool get isCurrentSource =>
      currentItem?.extras?['sourceType'] == sourceType;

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

  // ---------------------------------------------------------------- 加载

  /// 载入播放队列。
  ///
  /// [resume] 为 true 时忽略 [startIndex] / [seekSeconds]，改用保存的进度。
  /// [partialList] 为 true 表示 [audioFiles] 只是已缓存的子集（离线），这种进度
  /// 不会被当成「整本听完」，联网后队列会自动换成完整的。
  ///
  /// 返回 [WebDavPlayResult.failed] 才需要提示用户；被后来的请求顶掉的那种不用管。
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
  }) async {
    ++_generation;
    final generation = _generation;
    _lastErrorIndex = null;
    _recoveries = 0;
    _resumeWhenOnline = false;
    if (_loading) unawaited(_interruptLoad());
    return await _exclusive(() => _load(
          config: config,
          bookPath: bookPath,
          bookName: bookName,
          audioFiles: audioFiles,
          startIndex: startIndex,
          seekSeconds: seekSeconds,
          autoPlay: autoPlay,
          resume: resume,
          partialList: partialList,
          generation: generation,
        ));
  }

  /// 用当前清单重新载入（出错恢复、离线子集换完整队列用）。
  static Future<bool> _reload({
    required bool autoPlay,
    int startIndex = 0,
    double seekSeconds = 0,
    bool resume = false,
  }) async {
    final config = _config;
    final files = _files;
    if (config == null || files.isEmpty) return false;
    final extras = _currentExtras();
    ++_generation;
    final result = await _exclusive(() => _load(
          config: config,
          bookPath: extras['webdavBookPath'] as String? ?? '',
          bookName: extras['webdavBookName'] as String? ?? '',
          audioFiles: files,
          startIndex: startIndex,
          seekSeconds: seekSeconds,
          autoPlay: autoPlay,
          resume: resume,
          // 当前队列本来就是部分清单时，重载后仍然是部分清单：不能因为「重新
          // 载入」就把它当完整书，否则听完判定/自动缓存都会失真。
          partialList: _partial,
          generation: _generation,
        ));
    return result == WebDavPlayResult.ok;
  }

  /// 停掉正在进行的载入。超时的那一次其实还在后台跑，不停掉的话它晚点完成时
  /// 会顶掉现在的队列；用户换书时同理。
  static Future<void> _interruptLoad() async {
    try {
      // 原生层一旦卡住，stop() 可能永不返回；不设超时会把载入闸门堵死，
      // 之后所有播放请求都排在它后面，表现就是「点播放一直没反应」。
      await player.stop().timeout(const Duration(seconds: 5));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'interrupt load failed: $e');
    }
  }

  /// 续播前先把清单备好。
  ///
  /// 缓存已经是整本：直接用缓存，不用等网络，没网也一样。否则联网取完整清单；
  /// 取不到（断网、服务器没响应）退回缓存里有的那几集，[partial] 标成不完整。
  static Future<({List<WebDavEntry> files, bool partial, int cachedCount, bool usedCache})> prepareResume(
    WebDavConfig config,
    String bookPath,
  ) async {
    // 缓存按书库（服务器/账号）隔离，读写都带这份配置的 scope。
    final scopeKey = WebDavApi(config).scopeKey;
    final progress = WebDavStore.loadProgress(bookPath, scopeKey: scopeKey);
    // 一次 reconcile 同时拿条目和统计：启动恢复以前要为此扫两遍缓存目录。
    final snapshot = await WebDavCacheManager.cacheSnapshot(bookPath, scopeKey: scopeKey);
    final cached = snapshot?.entries ?? const <WebDavEntry>[];
    final summary = snapshot?.summary;
    final plan = planLaunch(
      progress: progress,
      cached: cached,
      cacheTotal: summary?.total,
      cacheComplete: summary?.complete,
      offline: WebDavNetwork.isOffline,
    );
    if (plan.useCache) {
      return (files: cached, partial: plan.partial, cachedCount: cached.length, usedCache: true);
    }
    try {
      final playlist = await listBookPlaylist(config, bookPath).timeout(_listTimeout);
      // 目录展开超限/列目录失败的书清单不完整：照常续播，但要按部分列表
      // 传下去，不能当整本书——听完判定/自动缓存都会失真。
      return (files: playlist.files, partial: !playlist.complete, cachedCount: cached.length, usedCache: false);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'list for resume failed, fall back to cache: $e');
      // 本地一份缓存都没有时（第一次听/换的新书），回退只会给出空清单，
      // 让用户看到的是「没有音频」这种假原因。把真实原因（超时/HTTP错误）
      // 抛出去，界面才能提示重试；有缓存的书才走回退。
      if (cached.isEmpty) rethrow;
      return (files: cached, partial: true, cachedCount: cached.length, usedCache: true);
    }
  }

  /// 启动时恢复上次的书：[autoPlay] 决定直接播还是停在原位等用户点。
  ///
  /// 用户在这期间手动选了书就直接让位（[play] 一被调用这里就作废）。
  /// 睡眠定时停在半夜里的那种，第二天打开不自己响起来，停在原地等用户点。
  static Future<void> resumeLastOnLaunch({required bool autoPlay}) async {
    try {
      if (_generation != 0) return;
      final last = WebDavStore.loadLastPlaying();
      final config = WebDavStore.loadConfig();
      final bookPath = last?['bookPath'];
      if (last == null || config == null || bookPath == null) return;
      final bookName = last['bookName'] ?? '';
      final progress = WebDavStore.loadProgress(bookPath, scopeKey: WebDavApi(config).scopeKey);
      final prepared = await prepareResume(config, bookPath);
      if (_generation != 0) return;
      if (prepared.files.isEmpty) return;
      final sleepStop = WebDavStore.loadSleepStop();
      final launchIdentity = BookIdentity(scopeKey: WebDavApi(config).scopeKey, bookPath: bookPath);
      final stoppedByTimer =
          sleepStop != null && sleepStop.identity.matches(launchIdentity, currentScopeKey: launchIdentity.scopeKey);
      final result = await play(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        audioFiles: prepared.files,
        autoPlay: autoPlay && !stoppedByTimer && progress?.isFinished != true,
        resume: true,
        partialList: prepared.partial,
      );
      // 缓存的“完整”只能证明清单里的路径都下过，不能证明服务器没换过内容。
      // 已经用缓存起播后，后台再对一次清单：内容变了/增删集时用新清单重载。
      if (result == WebDavPlayResult.ok && prepared.usedCache && !WebDavNetwork.isOffline) {
        unawaited(revalidateCacheResume(config, bookPath));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'resume on launch failed: $e');
    }
  }

  /// 用完整性缓存起播后的后台校验：网络清单和本地缓存不一致时重载到新清单。
  ///
  /// 不阻塞启动/播放；网络失败、用户换书、正在载入时直接放弃。只处理完整清单，
  /// 截断清单不能替换当前播放队列。
  static Future<void> revalidateCacheResume(WebDavConfig config, String bookPath) async {
    final generation = _generation;
    final extras = _currentExtras();
    if (extras['webdavBookPath'] != bookPath || _partial || _loading || WebDavNetwork.isOffline) return;
    final book_files.WebDavBookPlaylist playlist;
    try {
      playlist = await listBookPlaylist(config, bookPath).timeout(_listTimeout);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'revalidate cache resume failed: $e');
      return;
    }
    if (generation != _generation || _partial || _loading || WebDavNetwork.isOffline) return;
    final nowExtras = _currentExtras();
    if (nowExtras['webdavBookPath'] != bookPath || !playlist.complete) return;
    final currentPath = nowExtras['webdavFilePath'] as String? ?? '';
    final decision = book_files.decidePartialUpgrade(
      current: _files,
      next: playlist.files,
      bookPath: bookPath,
      playingPath: currentPath,
    );
    final scopeKey = WebDavApi(config).scopeKey;
    final stale = await WebDavCacheManager.stalePathsFor(bookPath, playlist.files, scopeKey: scopeKey);
    if (decision == book_files.PartialUpgrade.none && stale.isEmpty) return;
    await flush();
    if (generation != _generation) return;
    await play(
      config: config,
      bookPath: bookPath,
      bookName: nowExtras['webdavBookName'] as String? ?? '',
      audioFiles: playlist.files,
      autoPlay: _wantPlaying,
      resume: true,
      partialList: false,
    );
  }

  /// 手动缓存从哪一集开始：正在播的书用当前集（按相对路径校验），否则用保存的进度。
  /// 已经听过的集不再缓存；整本听完时也从最后一集开始，而不是回到第 0 集。
  static int cacheStartIndex(WebDavConfig config, String bookPath, List<WebDavEntry> files) {
    if (files.isEmpty) return 0;
    final scopeKey = WebDavApi(config).scopeKey;
    final now = nowPlaying();
    // 同路径的书可能在两台服务器上：正在播的必须属于同一书库，不能拿另一台的
    // 当前集来定起点（旧数据没有 scopeKey 时按兼容处理）。
    final target = BookIdentity(scopeKey: scopeKey, bookPath: bookPath);
    if (now != null && now.identity.matches(target, currentScopeKey: scopeKey)) {
      final byPath = files.indexWhere((file) => file.relPathUnder(bookPath) == now.filePath);
      if (byPath >= 0) return byPath;
      if (now.fileIndex >= 0 && now.fileIndex < files.length) return now.fileIndex;
    }
    final progress = WebDavStore.loadProgress(bookPath, scopeKey: scopeKey);
    return WebDavProgress.cacheStartIndex(progress, files, bookPath);
  }

  static Future<WebDavPlayResult> _load({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> audioFiles,
    required int startIndex,
    required double seekSeconds,
    required bool autoPlay,
    required bool resume,
    required bool partialList,
    required int generation,
  }) async {
    // 排在后面的请求已经作废（用户又选了别的书）。
    if (generation != _generation) return WebDavPlayResult.superseded;
    try {
      // 只有当前代才拥有 loading 状态：旧加载的 finally 不能把新加载的 loading 清掉。
      // 放进 try 里：空清单/任何早退都由下面的 finally 负责清掉，不能把
      // _loading 永久留在 true（界面会一直显示加载中，恢复/重试都被挡住）。
      // 先置 loading 再处理 completed：这期间 errorStream 的恢复不能被放进来
      // 抢 generation，把刚排队的新载入顶掉。
      _loading = true;
      if (audioFiles.isEmpty) return WebDavPlayResult.failed;
      // 上一本（或文件夹队列）播到了末尾：just_audio 播完后 playing 仍保持 true、
      // play() 会直接返回，此时只 setAudioSources 不会出声（界面还显示「在播」）。
      // 先把播放态清零，装好新队列后再 play() 才真正开始播。
      if (player.processingState == ProcessingState.completed) {
        try {
          // 原生层卡住时 pause 也可能永不返回：不能让加载闸门被它堵死。
          await PlayerUtils.pause().timeout(const Duration(seconds: 5));
        } catch (e) {
          LogUtils.loge('WEBDAV', 'reset completed state failed: $e');
        }
      }
      WebDavProgress? saved;
      var index = startIndex;
      var position = seekSeconds < 0 ? 0.0 : seekSeconds;
      if (resume) {
        saved = WebDavStore.loadProgress(bookPath, scopeKey: WebDavApi(config).scopeKey);
        final start = WebDavProgress.resolveStart(saved, audioFiles, bookPath, allowIndexFallback: !partialList);
        index = start.index;
        position = start.position;
      } else if (index < 0 || index >= audioFiles.length) {
        index = 0;
      }
      // 越界防御（兜底保险）：resolveStart 和上面的分支都已把值收在安全范围，
      // 这里在真正使用前再夹一道，防后续改动引入越界下标；position 还要防
      // NaN/∞——它们会让下面的 Duration 构造直接抛异常。
      final clamped = WebDavProgress.clampStart(index, position, audioFiles.length);
      index = clamped.index;
      position = clamped.position;

      final scopeKey = WebDavApi(config).scopeKey;
      final meta = WebDavMetadata.display(bookPath, bookName);
      final title = meta.title.isNotEmpty ? meta.title : bookName;
      final author = meta.author;
      final metaCover = meta.coverUrl;
      final savedCoverHref = metaCover.isNotEmpty ? WebDavStore.noCover : (WebDavStore.loadCoverHref(bookPath) ?? WebDavStore.noCover);
      final hasDavCover = savedCoverHref != WebDavStore.noCover;
      // 封面优先级：用户自定义 > 刮削（公开图床）> 书目录（只用本地安全缓存）。
      // 绝不把 WebDAV 认证头交给通知栏/Image 的图片加载器：它们会跟随跨域重定向
      // 并继续把 Authorization 发出去，等于把账号密码送给第三方（与音频源的
      // 安全重定向是同一个必须守住的边界）。书目录封面由 BookCover 走
      // WebDavApi.downloadBytes（同源才带认证）落到本地缓存，这里只读本地文件。
      final customCoverPath = WebDavStore.customCoverVersionOf(bookPath, scopeKey: scopeKey) > 0
          ? await WebDavStore.loadCustomCover(bookPath, scopeKey: scopeKey)
          : null;
      Uri? artUri;
      Map<String, String>? artHeaders;
      if (customCoverPath != null) {
        artUri = Uri.file(customCoverPath);
      } else if (metaCover.isNotEmpty) {
        // 刮削封面只接受网络图片：file/content 等协议不交给通知栏的图片加载器。
        final parsed = Uri.tryParse(metaCover);
        if (parsed != null && (parsed.scheme == 'http' || parsed.scheme == 'https')) {
          artUri = parsed;
          artHeaders = WebDavMetadata.coverHeaders(metaCover);
        }
      } else if (hasDavCover) {
        final localCover = await WebDavCacheManager.cachedCoverFile(savedCoverHref, scopeKey: scopeKey);
        if (localCover != null) artUri = Uri.file(localCover.path);
      }

      final cachedDir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      final cached = cachedDir == null
          ? <String, int>{}
          : await WebDavCacheManager.cachedFilesIn(cachedDir);
      // 服务器原地换过内容（ETag/Last-Modified/大小变了）：本地那份不能再用。
      // 删掉过期文件并回退成网络源；自动缓存会在后续窗口重新下载它。
      var stalePaths = const <String>{};
      if (cachedDir != null && cached.isNotEmpty) {
        final stale = await WebDavCacheManager.stalePathsFor(bookPath, audioFiles, scopeKey: scopeKey);
        if (stale.isNotEmpty) {
          await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: scopeKey);
          for (final relPath in stale) {
            cached.remove(relPath);
          }
          stalePaths = stale;
        }
      }
      // 这一份队列里还有多少集要靠网络：断网时只有当前集在缓存里才切到缓存队列。
      final allCached = audioFiles.every((entry) => cached.containsKey(entry.relPathUnder(bookPath)));
      _bookFullyCached = !partialList && allCached;
      _queueHasRemote = !allCached;

      final fileCount = audioFiles.length;
      final sources = <AudioSource>[];
      // AudioSource 基类不暴露 tag，下标对应的 MediaItem 另存一份。
      final items = <MediaItem>[];
      // 隐私模式：锁屏和通知里不露书名/集名/封面。
      final privacy = WebDavPrefs.privacyMode;
      for (var i = 0; i < fileCount; i++) {
        final entry = audioFiles[i];
        final relPath = entry.relPathUnder(bookPath);
        final isLocal = cached.containsKey(relPath);
        final tag = MediaItem(
          id: 'webdav_${WebDavApi.djb2Hex(bookPath)}_$i',
          title: privacy ? '♪ ${i + 1}/$fileCount' : episodeTitle(entry, bookPath),
          album: privacy ? 'EchoRead' : title,
          artist: privacy ? '' : author,
          artUri: privacy ? null : artUri,
          artHeaders: privacy ? null : artHeaders,
          extras: {
            'sourceType': sourceType,
            'webdavBookPath': bookPath,
            'webdavBookName': bookName,
            'webdavScopeKey': scopeKey,
            'webdavFileIndex': i,
            'webdavFileCount': fileCount,
            'webdavFileName': entry.name,
            'webdavFilePath': relPath,
            'webdavIsLocal': isLocal,
            'webdavPartial': partialList,
            'webdavPrivacy': privacy,
            'webdavCoverUrl': artUri?.toString() ?? '',
            // 封面认证头已不再交给通知栏/图片加载器，这里恒为 false（保留字段兼容旧读取方）。
            'webdavCoverAuth': false,
          },
        );
        final AudioSource source;
        if (isLocal && cachedDir != null) {
          source = AudioSource.file(
            WebDavCacheManager.localFilePath(cachedDir, relPath),
            tag: tag,
          );
        } else {
          // 不能把认证头直接交给 just_audio：它的本地代理在跨域重定向后仍会
          // 带原始 Authorization。改走 WebDavStreamAudioSource，由 WebDavApi
          // 统一做「同源才带认证」的安全重定向和 Range 校验。
          source = WebDavStreamAudioSource(config: config, entry: entry, tag: tag);
        }
        sources.add(source);
        items.add(tag);
      }
      if (generation != _generation) return WebDavPlayResult.superseded;

      // 启动续播时把「上次暂停时刻」设成进度保存时间，第一次按播放才知道要回退多少。
      _pausedAt = saved != null && saved.updatedAt.isNotEmpty
          ? DateTime.tryParse(saved.updatedAt)
          : null;
      _pausedItemId = items[index].id;
      _lastSavedAt = null;
      _lastSavedKey = null;
      _dirty = false;

      try {
        // 切书/重载前显式停掉旧队列：只依赖 setAudioSources 自动替换时，平台层
        // 的旧回调/旧原生队列可能晚到，把新队列顶掉——表现就是「切书后无法播放、
        // 必须重启 App」。stop 带超时，原生卡住也不能把加载闸门堵死。
        if (player.processingState != ProcessingState.idle || player.sequenceState.sequence.isNotEmpty) {
          try {
            await player.stop().timeout(const Duration(seconds: 5));
          } catch (e) {
            LogUtils.loge('WEBDAV', 'stop old queue before load failed: $e');
          }
        }
        if (generation != _generation) return WebDavPlayResult.superseded;
        await player
            .setAudioSources(
              sources,
              initialIndex: index,
              initialPosition: Duration(milliseconds: (position * 1000).round()),
            )
            .timeout(_loadTimeout);
      } on TimeoutException {
        await _interruptLoad();
        return generation == _generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
      } on PlayerInterruptedException {
        return WebDavPlayResult.superseded;
      } on PlayerException catch (e) {
        // 音源装载失败（404、格式不支持、解码器出错等）：不外抛打断加载流程，
        // 停掉半装的队列、记日志，走 failed 让既有 errorStream → handleError
        // 链路提示用户，可重试换集。外层 catch 仍是最后兜底。
        LogUtils.loge('WEBDAV', 'setAudioSources failed: ${e.code} ${e.message}');
        await _interruptLoad();
        return generation == _generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
      }
      // 加载期间用户又选了别的书：这一份不播，马上会被下一次载入顶掉。
      if (generation != _generation) return WebDavPlayResult.superseded;

      _config = config;
      // 容量淘汰时保护正在播放的这本书（按它自己的书库身份）。
      WebDavCacheManager.notePlaying(bookPath, WebDavApi(config).scopeKey);
      _files = List<WebDavEntry>.unmodifiable(audioFiles);
      _partial = partialList;
      _wantPlaying = autoPlay;
      _holdPersistUntil = DateTime.now().add(const Duration(seconds: 2));
      _skipIntroDone = null;
      _skipOutroDone = null;
      _ensureWatchingNetwork();
      if (autoPlay) {
        // 播放启动 fire-and-forget：只发起播放并立即返回，加载流程不再挂在
        // 「播放中」——_loading 长期为 true、最近在听/自动缓存/清理全部被推迟。
        // 源此刻已装好，播放启动失败不回滚加载（用户手点播放键即可重试），
        // 错误经这里记日志并走既有 errorStream 链路。
        PlayerUtils.startPlayback();
      }

      // 载入成功才记「最近在听」：加载失败的书不该下次启动又被恢复出来。
      // 不等播放启动——加载成功即保存，保证最近在听/自动缓存数秒内就位。
      WebDavStore.saveLastPlaying(bookPath: bookPath, bookName: bookName);
      if (!partialList) {
        // 不变式：只有完整清单才允许自动缓存。部分列表（离线兜底子集、目录
        // 截断）缺哪些集是未知的，自动缓存会把缺角清单记成「整本已缓存」，
        // 之后离线恢复就会拿它当完整书。截断/离线的书让用户手动按需缓存。
        // 自动缓存只预取当前集之后的几集：当前集正在流式播放，不重复下载。
        _prefetchIndex = index;
        if (!allCached) {
          WebDavCacheManager.downloadBook(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            files: audioFiles,
            priorityStartIndex: index,
            priority: true,
            autoAhead: WebDavCacheManager.autoCacheAhead,
            refreshPaths: stalePaths,
            knownCached: cached,
          );
        }
      } else {
        _prefetchIndex = index;
      }
      // 换了书，之前听完的那些可以清缓存了（它们已经不在播放器里）。
      unawaited(WebDavCacheManager.cleanupFinishedIfEnabled(
        exceptBookPath: bookPath,
        exceptScopeKey: WebDavApi(config).scopeKey,
      ));
      return WebDavPlayResult.ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load $bookPath failed: $e');
      return generation == _generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
    } finally {
      // 旧代加载结束时新一代可能已经在跑：不能把新的 _loading 清掉。
      if (generation == _generation) _loading = false;
    }
  }

  /// 播完（completed）后从头重播。
  ///
  /// just_audio 播完后 playing 仍为 true、play() 会直接返回；seek 回起点会让原生端
  /// 自动接着播。若此前被手动暂停（playing=false），seek 后再补一次 play。
  static Future<void> replayFromStart() async {
    try {
      await PlayerUtils.seek(Duration.zero, index: 0);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'replay seek failed: $e');
    }
    if (!player.playing) PlayerUtils.startPlayback();
  }

  /// 跳到某一集的某个位置。出错后的队列 seek 不起作用，这种情况改成重新载入。
  /// 返回是否真的跳成功：睡眠恢复等调用方只有在 seek 成功后才能认为恢复成功。
  static Future<bool> seekTo(int index, {double position = 0}) async {
    final target = Duration(milliseconds: (position * 1000).round());
    if (!isCurrentSource || _loading || player.processingState != ProcessingState.idle) {
      return PlayerUtils.seekWithResult(target, index: index);
    }
    _pausedAt = null;
    final result = await _reload(autoPlay: _wantPlaying || player.playing, startIndex: index, seekSeconds: position);
    return result;
  }

  /// 上一次睡眠定时停在了哪儿；不是这本书、或者用户已经手动接着听过，返回 null。
  ///
  /// 必须同时比较书库与书路径：两台服务器同路径的书不能共用一条睡眠记录。
  static WebDavSleepStop? sleepStopOf(BookIdentity identity) {
    final stop = WebDavStore.loadSleepStop();
    return stop != null && stop.identity.matches(identity, currentScopeKey: WebDavStore.currentScopeKey) ? stop : null;
  }

  /// 回到睡眠定时开始的地方重听。
  ///
  /// 身份、失败语义（D13）：只恢复当前配置这本书自己的记录；网络清单/载入
  /// 期间用户切了书（generation 变化）就作废；任何一步失败都返回 false 并
  /// **保留停止记录**，成功真正起播后才清除。
  static Future<bool> restartFromSleepStop() async {
    final stop = WebDavStore.loadSleepStop();
    final config = WebDavStore.loadConfig();
    if (stop == null || config == null) return false;
    final scopeKey = WebDavApi(config).scopeKey;
    final target = BookIdentity(scopeKey: scopeKey, bookPath: stop.bookPath);
    // 睡眠记录属于别的书库（或旧数据无法兼容当前书库）：不能拿当前配置的队列恢复。
    if (!stop.identity.matches(target, currentScopeKey: scopeKey)) return false;
    final position = stop.startPosition < 0 ? 0.0 : stop.startPosition;
    _pausedAt = null; // 明确要求回到那一处，不要再自动回退几秒
    final generation = _generation;
    final now = nowPlaying();
    if (now != null && now.identity.matches(target, currentScopeKey: scopeKey) && _files.isNotEmpty) {
      final index = _files.indexWhere((file) => file.relPathUnder(stop.bookPath) == stop.startFilePath);
      if (index >= 0) {
        final seeked = await seekTo(index, position: position);
        if (!seeked) return false;
        // seekTo 在队列失效（idle）时会内部重载并递增 generation——那是恢复
        // 自己做的，不是用户切书；真正要防的是「等它的时候已经换了别的书」，
        // 用身份判断，不能把内部重载误判成失败。
        if (!isPlaying(target)) return false;
        PlayerUtils.startPlayback();
        if (!isPlaying(target)) return false;
        WebDavStore.clearSleepStop();
        return true;
      }
    }
    var files = <WebDavEntry>[];
    var partial = true;
    try {
      final playlist = await listBookPlaylist(config, stop.bookPath).timeout(_listTimeout);
      files = playlist.files;
      // 章节太多/目录太深时服务器清单不完整：不能当成整本书续播。
      partial = !playlist.complete;
    } catch (e) {
      files = await WebDavCacheManager.loadCachedEntries(stop.bookPath, scopeKey: scopeKey);
      partial = true;
    }
    // 请求期间用户已经选了别的书：旧恢复作废，停止记录保留。
    if (generation != _generation) return false;
    final index = files.indexWhere((file) => file.relPathUnder(stop.bookPath) == stop.startFilePath);
    if (index < 0) return false;
    final result = await play(
      config: config,
      bookPath: stop.bookPath,
      bookName: stop.bookName,
      audioFiles: files,
      startIndex: index,
      seekSeconds: position,
      partialList: partial,
    );
    if (result != WebDavPlayResult.ok) return false;
    // play 期间又被别的书顶掉：不把新书的起播当成恢复成功，也不清旧记录。
    if (!isPlaying(target)) return false;
    WebDavStore.clearSleepStop();
    return true;
  }

  /// 把这本书的收听进度清零（详情页「重置进度」入口）。
  ///
  /// 正在播这本书时不能只删存储：播放器仍停在原位置，进度流几秒内就会把
  /// 刚删掉的进度写回来。所以先把播放器拉回第 1 集 0 秒、复位节流/回退/
  /// 跳片头片尾状态，再排队清除并立刻落一份零进度，后续进度流从零接着记。
  /// 书没在播时仅清存储。
  ///
  /// 身份用 [BookIdentity]：两台服务器同路径的书，重置 B 不能影响正在播的 A。
  static Future<void> resetProgress(String bookPath, {String? scopeKey}) async {
    final currentScope = WebDavStore.currentScopeKey;
    final targetScope = scopeKey ?? currentScope;
    final target = BookIdentity(scopeKey: targetScope, bookPath: bookPath);
    final now = nowPlaying();
    if (now != null && now.identity.matches(target, currentScopeKey: currentScope)) {
      _pausedAt = null;
      _pausedItemId = null;
      _lastSavedAt = null;
      _lastSavedKey = null;
      _dirty = false;
      // 复位后不再压制落盘：下一个进度节拍（第 1 集 0 秒）可以立刻写盘。
      _holdPersistUntil = null;
      _skipIntroDone = null;
      _skipOutroDone = null;
      // 出错恢复的快照同步归零，免得重置后一两秒内出错又跳回原位置。
      _lastGood = (index: 0, position: 0);
      final stop = WebDavStore.loadSleepStop();
      if (stop != null && stop.identity.matches(target, currentScopeKey: currentScope)) {
        WebDavStore.clearSleepStop();
      }
      try {
        await PlayerUtils.seek(Duration.zero, index: 0);
      } catch (e) {
        LogUtils.loge('WEBDAV', 'reset progress seek failed: $e');
      }
      // 先排队清除（等链上既有写盘完成后删除），紧接着落零进度：
      // 界面马上显示「第 1 集 0 秒」，而不是等下一个进度节拍。
      WebDavStore.clearProgress(bookPath, scopeKey: targetScope);
      final first = _files.isNotEmpty ? _files[0] : null;
      WebDavStore.saveProgress(WebDavProgress(
        bookPath: bookPath,
        fileIndex: 0,
        fileName: first?.name ?? '',
        filePath: first?.relPathUnder(bookPath) ?? '',
        positionInFile: 0,
        fileDuration: 0,
        fileCount: _files.length,
        partialList: _partial,
        updatedAt: DateTime.now().toIso8601String(),
      ), scopeKey: targetScope);
      return;
    }
    WebDavStore.clearProgress(bookPath, scopeKey: targetScope);
  }

  static Future<T> _exclusive<T>(Future<T> Function() task) {
    final completer = Completer<T>();
    _gate = _gate
        .then((_) async {
          try {
            completer.complete(await task());
          } catch (e, stack) {
            completer.completeError(e, stack);
          }
        })
        .catchError((Object _) {});
    return completer.future;
  }

  // ------------------------------------------------------------ 出错恢复

  /// 播放器报错了。处理得了的返回 true，界面不用再提示。
  ///
  /// * 断网：等网络回来自动从上次位置续播，这期间不反复报错。
  /// * 偶发出错：隔几秒重新载入，从上次位置接着播。
  /// * 试了几次都不行：停下并提示一次。
  static bool handleError(PlayerException error) {
    if (!isCurrentSource) return false;
    // 正在载入新队列：这时报的错由载入流程自己收尾。
    if (_loading) return true;
    LogUtils.loge('WEBDAV', 'playback error code=${error.code} index=${error.index}: ${error.message}');
    _pendingErrorIndex = error.index;
    unawaited(_recoverNow());
    return true;
  }

  static Future<void> _recoverNow() async {
    if (_recovering) return;
    final config = _config;
    if (_loading || config == null || _files.isEmpty) return;
    _recovering = true;
    try {
      final generation = _generation;
      while (true) {
        if (WebDavNetwork.isOffline) {
          // 先看看能不能切到本地缓存继续；切成功的话这一轮恢复就作废了。
          if (!_partial && _queueHasRemote) {
            await _downgradeToCache();
            if (generation != _generation) return;
          }
          // 没网时重试也没用：先停下（界面别显示成在播），等网络回来再续。
          final firstTime = !_resumeWhenOnline;
          _resumeWhenOnline = true;
          _resumeDeadline = DateTime.now().add(_resumeWaitLimit);
          await _pauseQuietly();
          if (firstTime && _wantPlaying) eventBus.fire(PlayErrorEvent('webdav.msg_wait_network'.tr()));
          return;
        }
        if (_recoveries >= _recoverDelays.length) {
          await _giveUp();
          return;
        }
        await Future<void>.delayed(_recoverDelays[_recoveries]);
        _recoveries++;
        // 等的这会儿用户已经选了别的书：不打扰。
        if (generation != _generation || _loading) return;
        if (WebDavNetwork.isOffline) continue;
        var good = _lastGood;
        final errorIndex = _pendingErrorIndex;
        _pendingErrorIndex = null;
        if (errorIndex != null && good != null && errorIndex != good.index) {
          // 出错的不是刚才在播的那一集（多半是自动跳到了下一集、而下一集坏了）：
          // 同一集第二次出错就跳过它，别整本书卡死在这一集上。
          if (_lastErrorIndex == errorIndex && errorIndex + 1 < _files.length) {
            good = (index: errorIndex + 1, position: 0);
          }
          _lastErrorIndex = errorIndex;
        } else {
          _lastErrorIndex = null;
        }
        final ok = await _reload(
          autoPlay: _wantPlaying,
          startIndex: good?.index ?? 0,
          seekSeconds: good?.position ?? 0,
        );
        if (ok) {
          _recoveredAt = DateTime.now();
          return;
        }
        // 重新载入本身就失败了：隔一会儿接着试。
      }
    } finally {
      _recovering = false;
    }
  }

  static Future<void> _giveUp() async {
    _wantPlaying = false;
    _resumeWhenOnline = false;
    await _pauseQuietly();
    eventBus.fire(PlayErrorEvent('webdav.msg_play_failed'.tr()));
  }

  static Future<void> _pauseQuietly() async {
    try {
      await PlayerUtils.pause();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'pause failed: $e');
    }
  }

  static void _ensureWatchingNetwork() {
    if (_watchingNetwork) return;
    _watchingNetwork = true;
    WebDavNetwork.status.addListener(_onNetworkChanged);
  }

  static void _onNetworkChanged() {
    if (WebDavNetwork.isOffline) {
      // 有缓存就切到本地缓存继续播；当前集没缓存则保持原状，交给错误恢复暂停/等网络。
      if (!_partial && _queueHasRemote) unawaited(_downgradeToCache());
      return;
    }
    if (_resumeWhenOnline) {
      final deadline = _resumeDeadline;
      _resumeWhenOnline = false;
      if (deadline == null || DateTime.now().isAfter(deadline)) return;
      unawaited(_recoverNow());
      return;
    }
    // 离线时只装进了已缓存的那几集：联网了换成完整队列，位置不变。
    if (_partial && !_loading && _files.isNotEmpty) unawaited(_upgradePartial());
  }

  /// 网络断开但本地有缓存：把队列换成「已缓存的那几集」，从上次位置继续。
  ///
  /// 只有当前这一集确实在缓存里才切；当前集没缓存就保持原状，交给正常的
  /// 离线暂停/等网络逻辑。切换后标记 partial，联网时再由 [_upgradePartial] 换回完整队列。
  static Future<void> _downgradeToCache() async {
    final config = _config;
    if (config == null || _files.isEmpty || _loading) return;
    final extras = _currentExtras();
    final bookPath = extras['webdavBookPath'] as String? ?? '';
    if (bookPath.isEmpty) return;
    final generation = _generation;
    final good = _lastGood;
    var relPath = extras['webdavFilePath'] as String? ?? '';
    var position = player.position.inMilliseconds / 1000.0;
    if (good != null && good.index >= 0 && good.index < _files.length) {
      relPath = _files[good.index].relPathUnder(bookPath);
      position = good.position;
    }
    if (relPath.isEmpty) return;
    final rel = relPath;
    final List<WebDavEntry> cachedList;
    try {
      var cached = await WebDavCacheManager.loadCachedEntries(bookPath, scopeKey: WebDavApi(config).scopeKey);
      final stale = await WebDavCacheManager.stalePathsFor(bookPath, _files, scopeKey: WebDavApi(config).scopeKey);
      if (stale.isNotEmpty) {
        await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: WebDavApi(config).scopeKey);
        cached = [for (final entry in cached) if (!stale.contains(entry.relPathUnder(bookPath))) entry];
      }
      cachedList = cached;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'downgrade to cache failed: $e');
      return;
    }
    if (generation != _generation || _loading || cachedList.isEmpty) return;
    final index = cachedList.indexWhere((entry) => entry.relPathUnder(bookPath) == rel);
    if (index < 0) return; // 当前集不在缓存里，不能跳到别的集
    if (_partial && _files.length == cachedList.length) return;
    LogUtils.log('WEBDAV', 'offline: switch to ${cachedList.length} cached files at $rel');
    await flush();
    if (generation != _generation) return;
    await play(
      config: config,
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? '',
      audioFiles: cachedList,
      startIndex: index,
      seekSeconds: position,
      autoPlay: _wantPlaying,
      partialList: true,
    );
  }

  static Future<void> _upgradePartial() async {
    final config = _config;
    final extras = _currentExtras();
    final bookPath = extras['webdavBookPath'] as String? ?? '';
    if (config == null || bookPath.isEmpty) return;
    final generation = _generation;
    final book_files.WebDavBookPlaylist playlist;
    try {
      playlist = await listBookPlaylist(config, bookPath).timeout(_listTimeout);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'upgrade partial queue failed: $e');
      return;
    }
    if (generation != _generation || !_partial || _loading) return;
    // 服务器清单本身不完整（截断/失败/重复）：不能拿来升级。
    if (!playlist.complete) return;
    final decision = book_files.decidePartialUpgrade(
      current: _files,
      next: playlist.files,
      bookPath: bookPath,
      playingPath: extras['webdavFilePath'] as String? ?? '',
    );
    if (decision == book_files.PartialUpgrade.none) return;
    // 等进度落盘。这里会 await：flush 期间用户可能切书、暂停、切集，所以
    // flush 之后必须重新检查 generation/partial/loading，并重新读取当前
    // 文件和位置——不能沿用 flush 前的 extras / playlist 决策。
    final capturedGeneration = generation;
    await flush();
    if (capturedGeneration != _generation || !_partial || _loading) return;
    final nowExtras = _currentExtras();
    if (nowExtras['webdavBookPath'] != bookPath) return;
    // markComplete 与完整升级都使用最新 playlist.files（含最新 ETag/大小），
    // 不再用可能过期的 _files。
    final currentPath = nowExtras['webdavFilePath'] as String? ?? '';
    var nextIndex = _indexOfRelPath(playlist.files, bookPath, currentPath);
    if (nextIndex < 0 && currentPath.isEmpty) {
      final currentIndex = _asInt(nowExtras['webdavFileIndex']);
      if (currentIndex >= 0 && currentIndex < playlist.files.length) nextIndex = currentIndex;
    }
    if (nextIndex < 0) {
      // 正在播的集在新清单里不存在了（服务器删集/改名）：升级会跳到别的集，
      // 不能覆盖用户正在听的内容。
      return;
    }
    final position = player.position.inMilliseconds / 1000.0;
    final autoPlay = _wantPlaying;
    await play(
      config: config,
      bookPath: bookPath,
      bookName: nowExtras['webdavBookName'] as String? ?? '',
      audioFiles: playlist.files,
      startIndex: nextIndex,
      seekSeconds: position,
      autoPlay: autoPlay,
      // 完整升级后队列就是完整书：路径集合来自权威清单。
      partialList: false,
    );
  }

  static int _indexOfRelPath(List<WebDavEntry> files, String bookPath, String relPath) {
    if (relPath.isEmpty) return -1;
    for (var i = 0; i < files.length; i++) {
      if (files[i].relPathUnder(bookPath) == relPath) return i;
    }
    return -1;
  }

  // ---------------------------------------------------------------- 跳过片头片尾

  /// 在播的内容用什么 key 存「跳过片头片尾」设置：书路径。没有在播内容返回 null。
  static String? skipBookKey(Map<String, dynamic> extras) {
    final bookPath = extras['webdavBookPath'];
    if (bookPath is String && bookPath.isNotEmpty) return bookPath;
    return null;
  }

  static String _skipItemKey(Map<String, dynamic> extras) {
    final path = extras['webdavFilePath'];
    if (path is String && path.isNotEmpty) return path;
    final index = extras['webdavFileIndex'];
    if (index is num) return '#${index.toInt()}';
    return '';
  }

  /// 跳过片头片尾设置的缓存：positionStream 每秒一个节拍，不能每秒都去读
  /// SharedPreferences + 解一次 JSON（锁屏听书时纯耗电）。按「书库 + 书」缓存，
  /// 用户在面板里改过设置（revision 变化）立刻失效。
  static String? _skipCacheKey;
  static int _skipCacheRevision = -1;
  static WebDavSkipSettings? _skipCacheValue;

  static WebDavSkipSettings? _skipSettingsFor(String bookKey) {
    final cacheKey = '${WebDavStore.currentScopeKey}|$bookKey';
    if (_skipCacheKey == cacheKey && _skipCacheRevision == WebDavStore.skipSettingsRevision) {
      return _skipCacheValue;
    }
    _skipCacheKey = cacheKey;
    _skipCacheRevision = WebDavStore.skipSettingsRevision;
    _skipCacheValue = WebDavStore.loadSkip(bookKey);
    return _skipCacheValue;
  }

  /// positionStream 每个节拍都会进来：按这本书的设置自动跳过片头、片尾切下一集。
  /// 只在真的在播时生效；同一集各只跳一次。
  static void maybeAutoSkip(Map<String, dynamic> extras, Duration position) {
    if (!player.playing) return;
    final bookKey = skipBookKey(extras);
    if (bookKey == null) return;
    final settings = _skipSettingsFor(bookKey);
    if (settings == null) return;
    final key = '$bookKey#${_skipItemKey(extras)}';
    final duration = player.duration;

    final introMs = skipIntroTargetMs(settings: settings, position: position, duration: duration);
    if (introMs != null && _skipIntroDone != key) {
      _skipIntroDone = key;
      LogUtils.log('WEBDAV', 'skip intro ${settings.introSeconds}s');
      unawaited(PlayerUtils.seek(Duration(milliseconds: introMs)));
      return;
    }

    if (_skipOutroDone == key) return;
    if (!shouldSkipOutro(
      settings: settings,
      position: position,
      duration: duration ?? Duration.zero,
      hasNext: player.hasNext,
    )) {
      return;
    }
    final index = player.currentIndex;
    if (index == null || !player.hasNext) return;
    _skipOutroDone = key;
    LogUtils.log('WEBDAV', 'skip outro ${settings.outroSeconds}s -> next');
    unawaited(PlayerUtils.seek(Duration.zero, index: index + 1));
  }

  /// 播放推进到新的一集：把自动缓存窗口往前推（只预取接下来几集）。
  ///
  /// 在 position tick 里调用，每秒一次；按当前下标去重，只有切集/拖动进度才真正
  /// 触发。锁屏后台也照常工作。
  static void _maybePrefetch(Map<String, dynamic> extras, String bookPath, int fileIndex) {
    if (_partial || _bookFullyCached) return;
    final config = _config;
    if (config == null || _files.isEmpty) return;
    if (_prefetchIndex == fileIndex) return;
    _prefetchIndex = fileIndex;
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? '',
      files: _files,
      priorityStartIndex: fileIndex,
      priority: true,
      autoAhead: WebDavCacheManager.autoCacheAhead,
    );
  }

  // ---------------------------------------------------------------- 进度

  /// 全局 positionStream 的 WebDAV 分支：节流落盘并广播进度。
  ///
  /// 返回 true 表示这条是 WebDAV 的，进度已处理。
  static bool handlePositionTick(Map<String, dynamic> extras, Duration position) {
    if (extras['sourceType'] != sourceType) return false;
    final bookPath = extras['webdavBookPath'];
    if (bookPath is! String || bookPath.isEmpty) return false;
    final fileIndex = _asInt(extras['webdavFileIndex']);
    final positionSeconds = position.inMilliseconds / 1000.0;
    final now = DateTime.now();
    // 播放推进到新的一集：把自动缓存窗口往前推。
    _maybePrefetch(extras, bookPath, fileIndex);
    final hold = _holdPersistUntil;
    if (!_loading && (hold == null || now.isAfter(hold))) {
      _lastGood = (index: fileIndex, position: positionSeconds);
      // 睡眠定时开着但还没记上起点（先定定时、后按播放）：现在记。
      if (WebDavSleepTimer.needsStartPoint) {
        final point = currentPoint();
        if (point != null) WebDavSleepTimer.noteStart(point);
      }
      final recoveredAt = _recoveredAt;
      if (recoveredAt != null && _recoveries > 0 && now.difference(recoveredAt) >= _settleTime) {
        _recoveries = 0;
        _recoveredAt = null;
      }
      final lastSavedAt = _lastSavedAt;
      final key = '$bookPath#$fileIndex';
      final saveInterval = AppLifecycle.backgrounded ? _saveIntervalBackground : _saveInterval;
      if (key != _lastSavedKey ||
          lastSavedAt == null ||
          now.difference(lastSavedAt) >= saveInterval) {
        _persist(extras, positionSeconds, now);
      } else {
        _dirty = true;
      }
    }
    // 进度只进界面（详情页/播放页的已播文本）。锁屏听书时没人看，后台不广播，
    // 免得每个进度节拍都把一串界面监听者叫醒——落盘和自动跳过片头片尾照常。
    if (!AppLifecycle.backgrounded) {
      eventBus.fire(PlayPositionEvent(
        playItemID: bookPath,
        playItemLibraryID: sourceType,
        fileIno: '$fileIndex',
        chapterStartDuration: 0,
        mediaItem: currentItem,
        currentSyncDuration: positionSeconds,
      ));
    }
    return true;
  }

  // ---------------------------------------------------------------- 音频会话中断

  static bool _interruptedWhilePlaying = false;
  static bool _interruptionsWatched = false;

  /// 中断进行期间用户主动暂停过：对方让出会话后不再自动续播，尊重暂停意愿。
  static bool _pausedByUserDuringInterruption = false;

  /// 用户主动暂停（播放页/队列/底栏/快捷指令）。音频会话中断期间用户按了暂停，
  /// 靠这个标记识别，避免通话结束后违背意愿自动续播。
  static void noteUserPause() => _pausedByUserDuringInterruption = true;

  /// 用户主动发起播放：恢复「中断结束后可自动续播」的资格。
  static void noteUserPlay() => _pausedByUserDuringInterruption = false;

  /// 音频会话中断事件：被抢占时记标记，对方让出会话（退出/播完）时接着播。
  ///
  /// just_audio 只对带 shouldResume 的 pause 型自动续播；「另一个音频 App 被杀掉」
  /// 这种结束往往不带 shouldResume（unknown 型），它就不处理——正是「切到别的
  /// 听书软件再退出后不继续」的原因，这里补上。
  static void watchInterruptions() {
    if (_interruptionsWatched) return;
    _interruptionsWatched = true;
    unawaited(AudioSession.instance.then((session) {
      session.interruptionEventStream.listen((event) {
        if (event.begin) {
          // 新中断开始：此刻用户还没在中断期间表达过暂停意愿。
          _pausedByUserDuringInterruption = false;
          if (player.playing) _interruptedWhilePlaying = true;
          return;
        }
        final shouldResume = _interruptedWhilePlaying &&
            !player.playing &&
            !_pausedByUserDuringInterruption;
        _interruptedWhilePlaying = false;
        if (shouldResume && isCurrentSource) {
          LogUtils.log('WEBDAV', 'interruption ended, resume playback');
          PlayerUtils.startPlayback();
        }
      });
    }));
  }

  // ---------------------------------------------------------------- 蓝牙重连

  static bool _btWatched = false;
  static bool _btDialogShowing = false;

  /// 耳机/车载蓝牙断开的那一刻（在播的话系统会把播放暂停）。
  static DateTime? _pausedByRouteLossAt;

  /// 蓝牙耳机断开又重新连上时，问一声要不要接着听。main() 里调一次。
  ///
  /// 断开本身不用管：iOS 会自动暂停（我们只记个时间戳）。重连只在「刚才确实是
  /// 因为拔/断开停的、且在 10 分钟内」才弹窗，免得早上进车里弹昨晚停的那本。
  static void watchBtResume() {
    if (_btWatched) return;
    _btWatched = true;
    try {
      unawaited(AudioSession.instance.then((session) {
        // 拔/断开那一刻系统自己会暂停，这里只记时间戳。
        session.becomingNoisyEventStream.listen((_) {
          if (player.playing) _pausedByRouteLossAt = DateTime.now();
        });
        // 路由变化事件只有 iOS 侧有实现。
        if (!kIsWeb && Platform.isIOS) {
          AVAudioSession().routeChangeStream.listen((change) {
            if (change.reason == AVAudioSessionRouteChangeReason.newDeviceAvailable) {
              unawaited(_maybeOfferBtResume());
            }
          });
        }
      }));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'bt resume watcher failed: $e');
    }
  }

  static Future<void> _maybeOfferBtResume() async {
    if (AppLifecycle.backgrounded || _btDialogShowing) return;
    final markedAt = _pausedByRouteLossAt;
    if (markedAt == null || DateTime.now().difference(markedAt) > const Duration(minutes: 10)) return;
    if (!isCurrentSource || player.playing) return;
    final item = currentItem;
    if (item == null) return;
    _btDialogShowing = true;
    try {
      final resume = await Get.dialog<bool>(
        AlertDialog(
          content: Text('webdav.bt_resume'.tr()),
          actions: [
            TextButton(onPressed: () => Get.back<bool>(result: false), child: Text('webdav.cancel'.tr())),
            TextButton(
              onPressed: () => Get.back<bool>(result: true),
              child: Text('webdav.bt_resume_go'.tr()),
            ),
          ],
        ),
      );
      if (resume == true) PlayerUtils.startPlayback();
    } finally {
      _btDialogShowing = false;
      _pausedByRouteLossAt = null;
    }
  }

  /// 全局 playerStateStream 的 WebDAV 分支：暂停即落盘，恢复播放时按需要回退。
  /// 播放历史和收听时长：不是 WebDAV 的内容也要过一遍（在里面把计时结束掉）。
  static void trackState(PlayerState state) {
    WebDavListenLog.onPlayerState(state.playing, currentItem);
    if (!isCurrentSource) return;
    if (state.playing) {
      _wantPlaying = true;
      if (state.processingState == ProcessingState.idle) {
        // 出错后的死状态（显示在播、其实队列已经空了）：重新载入才能接着播。
        if (!_loading) unawaited(_recoverNow());
        return;
      }
      final item = currentItem;
      // 这本书真的响起来了：睡眠定时那一篇翻过去了。不能只放在「从暂停恢复」
      // 分支里——从定时停下的位置点重播时 _pausedAt 已被主动清空，旧标记会一直
      // 留到下次启动，让已经重新听过的书不再自动续播。
      final playingBook = item?.extras?['webdavBookPath'];
      final playingScope = item?.extras?['webdavScopeKey'] as String? ?? '';
      if (playingBook is String && playingBook.isNotEmpty) {
        final stop = WebDavStore.loadSleepStop();
        final playingIdentity = BookIdentity(scopeKey: playingScope, bookPath: playingBook);
        if (stop != null && stop.identity.matches(playingIdentity, currentScopeKey: WebDavStore.currentScopeKey)) {
          WebDavStore.clearSleepStop();
        }
      }
      final pausedAt = _pausedAt;
      final pausedItemId = _pausedItemId;
      _pausedAt = null;
      _pausedItemId = null;
      if (pausedAt == null || item == null || pausedItemId != item.id) return;
      if (!WebDavPrefs.autoRewind) return;
      final pausedFor = DateTime.now().difference(pausedAt);
      if (pausedFor <= WebDavPrefs.rewindThreshold) return;
      final target = player.position - const Duration(seconds: WebDavPrefs.rewindSeconds);
      if (target > Duration.zero) {
        LogUtils.log('WEBDAV', 'rewind ${WebDavPrefs.rewindSeconds}s after a ${pausedFor.inSeconds}s pause');
        unawaited(PlayerUtils.seek(target));
      }
    } else if (state.processingState == ProcessingState.ready) {
      // 真正的暂停（加载、缓冲不算）：把没落盘的进度补上，并记下暂停时刻。
      _wantPlaying = false;
      if (_dirty) {
        _persist(_currentExtras(), player.position.inMilliseconds / 1000.0, DateTime.now());
      }
      _lastGood = (index: _asInt(_currentExtras()['webdavFileIndex']), position: player.position.inMilliseconds / 1000.0);
      _pausedAt ??= DateTime.now();
      _pausedItemId = currentItem?.id;
    } else if (state.processingState == ProcessingState.completed) {
      _wantPlaying = false;
      _pausedAt = null;
      _pausedItemId = null;
      final duration = player.duration;
      if (duration != null) {
        _persist(_currentExtras(), duration.inMilliseconds / 1000.0, DateTime.now());
      }
    }
  }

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
}