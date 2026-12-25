import 'dart:async';
import 'dart:io';

import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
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
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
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

/// 全 App 唯一的一条「1 秒播放位置节拍」。
///
/// main() 用 [ensure] 注册自己的处理逻辑（跳片头片尾、落盘、界面广播）；
/// 睡眠定时的「按章停」等只需要节拍的模块订阅 [ticks]——不要再各自
/// `createPositionStream`，否则锁屏时会多出一条每秒唤醒的流。
class WebDavPositionTicker {
  WebDavPositionTicker._();

  static StreamController<Duration>? _controller;
  static StreamSubscription<Duration>? _sub;
  static AudioPlayer? _player;
  static void Function(Duration)? _handler;

  /// 每秒一拍的位置流（有订阅者时才广播）。
  static Stream<Duration> get ticks => (_controller ??= StreamController<Duration>.broadcast()).stream;

  /// main() 里调一次；睡眠定时在测试/无 main 场景下也会幂等兜底调用。
  /// 同一个 player 不会重复建流；换 player（测试重开）时自动换绑。
  static void ensure(AudioPlayer player, {void Function(Duration)? onTick}) {
    if (onTick != null) _handler = onTick;
    if (identical(_player, player) && _sub != null) return;
    _sub?.cancel();
    _player = player;
    _sub = player
        .createPositionStream(steps: 1, minPeriod: const Duration(seconds: 1), maxPeriod: const Duration(seconds: 1))
        .listen((position) {
      _handler?.call(position);
      final controller = _controller;
      if (controller != null && controller.hasListener) controller.add(position);
    });
  }

  @visibleForTesting
  static void resetForTesting() {
    _sub?.cancel();
    _sub = null;
    _player = null;
    _handler = null;
    _controller?.close();
    _controller = null;
  }
}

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

  /// 载入请求排队执行。并发加载会互相覆盖队列，之后的 seek / play 就错位了。
  static Future<void> _gate = Future<void>.value();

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

  /// 片尾跳过武装：本集见过的最小位置（key 变化时重置）。
  static String? _outroArmKey;
  static Duration _outroArmMinPos = Duration.zero;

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
    // gif/bmp 由引擎原生解码；avif/heic 在支持的系统上可解，解不了由 Image errorBuilder 兜底。
    return const {'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'avif', 'heic'}.contains(extensionOf(entry.name));
  }

  /// 文件名去掉扩展名，用作集名。
  static String displayName(String fileName) => book_files.displayName(fileName);

  /// 目录里能播的音频，保持传入的顺序。
  static List<WebDavEntry> audioFilesOf(List<WebDavEntry> entries) =>
      book_files.audioFilesOf(entries, ios: Platform.isIOS);

  /// 当前播放器里的队列是否和这份清单完全一致（路径和顺序）。
  ///
  /// 只比集数不够：服务器原地替换/改名但数量不变时，按同一个下标 seek
  /// 会把用户点的那一集放到旧队列的另一集上。路径不一致就让调用方重新
  /// play 这份新清单。
  static bool canReuseQueue(String bookPath, List<WebDavEntry> files) {
    if (_files.length != files.length) return false;
    for (var i = 0; i < files.length; i++) {
      final current = _files[i];
      final incoming = files[i];
      if (current.relPathUnder(bookPath) != incoming.relPathUnder(bookPath) ||
          current.contentLength != incoming.contentLength ||
          current.etag != incoming.etag ||
          current.lastModified != incoming.lastModified) {
        return false;
      }
    }
    return true;
  }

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
    // 文件名里的推广尾巴/规避连字符不该进锁屏和通知：展示前统一清理。
    final name = book_files.cleanAudioTitle(displayName(entry.name));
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

  /// 「同一份播放请求」的身份键：覆盖配置、起播参数和整份清单（路径/大小/
  /// 版本）。只比首尾路径会把「集数相同但中间一集或版本变了」误判成同一份，
  /// 复用出旧队列。
  @visibleForTesting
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
  }) {
    final buffer = StringBuffer(WebDavApi(config).scopeKey)
      ..write('|')
      ..write(bookPath)
      ..write('|')
      ..write(startIndex)
      ..write('|')
      ..write(seekSeconds.toStringAsFixed(3))
      ..write('|')
      ..write(autoPlay)
      ..write('|')
      ..write(resume)
      ..write('|')
      ..write(partialList)
      ..write('|')
      ..write(preferLocalCache);
    for (final entry in audioFiles) {
      buffer
        ..write('|')
        ..write(entry.hrefPath)
        ..write('|')
        ..write(entry.contentLength ?? -1)
        ..write('|')
        ..write(entry.etag)
        ..write('|')
        ..write(entry.lastModified);
    }
    return buffer.toString();
  }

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
    bool preferLocalCache = false,
  }) async {
    // 同一份请求已经在装载：复用它的结果。重复调用如果继续走下面的
    // _interruptLoad + ++_generation，会把正在列目录/装队列的那次打断，
    // 用户连点两下播放反而起不来。只有最新一次请求能命中这个缓存。
    final requestKey = playRequestKey(
      config: config,
      bookPath: bookPath,
      audioFiles: audioFiles,
      startIndex: startIndex,
      seekSeconds: seekSeconds,
      autoPlay: autoPlay,
      resume: resume,
      partialList: partialList,
      preferLocalCache: preferLocalCache,
    );
    final pending = _pendingPlay;
    if (pending != null && pending.key == requestKey && pending.seq == _playRequestSeq) {
      LogUtils.log('WEBDAV', 'play($bookPath) reuses in-flight request');
      return pending.future;
    }
    final requestSeq = ++_playRequestSeq;
    final completer = Completer<WebDavPlayResult>();
    // 无人复用的常见情况（单次调用）下 future 没有监听者：出错时 completeError
    // 会变成未捕获异步异常。挂一个忽略结果的监听，复用方仍能收到同一错误。
    completer.future.ignore();
    _pendingPlay = (key: requestKey, seq: requestSeq, future: completer.future);
    try {
      ++_generation;
      final generation = _generation;
      _lastErrorIndex = null;
      _recoveries = 0;
      _resumeWhenOnline = false;
      _resumeWaitStartedAt = null;
      _holdPartialUpgrade = false;
      // 用户主动选新书/新队列：上一集遗留的连播意图作废。
      _pendingAdvanceIndex = null;
      _pendingPartialAdvanceIndex = null;
      _pendingAdvanceBookPath = null;
      _pendingPartialAdvanceBookPath = null;
      _advanceRetryTimer?.cancel();
      _advanceRetryTimer = null;
      _advanceAudibleCheckTimer?.cancel();
      _advanceAudibleCheckTimer = null;
      _advanceAudibleCheckTries = 0;
      _advanceFromIndex = null;
      _advancePauseAt = null;
      _resumeAfterNetworkGiveUp = false;
      _resumeAfterNetworkDeadline = null;
      _resumeRetryTimer?.cancel();
      _resumeRetryTimer = null;
      _resumeRetryTries = 0;
      if (_loading) unawaited(_interruptLoad());
      final result = await _exclusive(() => _load(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            audioFiles: audioFiles,
            startIndex: startIndex,
            seekSeconds: seekSeconds,
            autoPlay: autoPlay,
            resume: resume,
            partialList: partialList,
            preferLocalCache: preferLocalCache,
            generation: generation,
          ));
      completer.complete(result);
      return result;
    } catch (e, stack) {
      completer.completeError(e, stack);
      rethrow;
    } finally {
      if (_pendingPlay?.seq == requestSeq) _pendingPlay = null;
    }
  }

  /// 用当前清单重新载入（出错恢复、离线子集换完整队列用）。
  /// 流式装载失败时的兜底：只把当前这一集缓存下来，返回本地文件路径。

  /// 轮询 .part 转正（上限 120 秒）；失败返回 null，调用方照常报错。

  static Future<String?> _cacheCurrentForPlayback(
    WebDavConfig config,
    String bookPath,
    String bookName,
    WebDavEntry entry, {
    int? generation,
  }) async {
    // 代际必须在第一个 await 之前定下来：等目录/起下载期间用户可能换书，
    // 那时代际已经变了，若等到下面才读 _generation，拿到的是新值，循环里的
    // 「代际变了就放弃」永远不成立——旧加载会抱着闸门干等最多 120 秒。
    final gen = generation ?? _generation;
    try {
      WebDavCacheManager.downloadBook(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        files: [entry],
        manual: true,
        limit: 1,
        priorityStartIndex: 0,
        priority: true,
        // 兜底不是「整本缓存」：只补这一集，不能把清单改写成「这本书只有 1 集」。
        authoritativeList: false,
        playbackRecovery: true,
      );

      final scope = WebDavApi(config).scopeKey;
      // 确定性路径：新书没有任何缓存时 existingBookDir 会返回 null（目录到下载
      // 任务 create 才建出来），兜底在最需要它的场景（新书全远程）反而失效。
      // 直接构造路径，让轮询等到自动缓存把文件写进来。
      final cacheRoot = await WebDavCacheManager.cacheRoot();
      final bookDirName = WebDavCacheManager.bookDirName(bookPath);
      final dir = Directory('${cacheRoot.path}${Platform.pathSeparator}$scope${Platform.pathSeparator}$bookDirName');
      final path = WebDavCacheManager.localFilePath(dir, entry.relPathUnder(bookPath));
      final file = File(path);
      final want = entry.contentLength ?? 0;
      // 记住进闸时的代际：这段轮询跑在 _exclusive 闸门任务体里，一旦用户
      // 换书/发起下一次播放，立刻放弃等待——否则新书要干等最多 120 秒才起播。
      for (var i = 0; i < 240; i++) {
        if (await file.exists() && await file.length() > 0 && (want <= 0 || await file.length() >= want)) return path;
        // 用户在「仅 Wi-Fi / 低电量」下不让自动下载：别在这里干等 120 秒，
        // 直接回去走原来的错误提示/恢复流程。
        if (!WebDavNetwork.allowsAutoDownload()) return null;
        if (gen != _generation) return null;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'auto-cache before retry failed: $e');
    }
    return null;
  }

  static Future<bool> _reload({
    required bool autoPlay,
    int startIndex = 0,
    double seekSeconds = 0,
    bool resume = false,
    bool? preferLocalCache,
  }) async {
    final config = _config;
    final files = _files;
    if (config == null || files.isEmpty) return false;
    final extras = _currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : _loadedBookPath;
    final extraName = extras['webdavBookName'] as String? ?? '';
    final bookName = extraName.isNotEmpty ? extraName : _loadedBookName;
    if (bookPath.isEmpty) return false;
    ++_generation;
    final result = await _exclusive(() => _load(
          config: config,
          bookPath: bookPath,
          bookName: bookName,
          audioFiles: files,
          startIndex: startIndex,
          seekSeconds: seekSeconds,
          autoPlay: autoPlay,
          resume: resume,
          // 当前队列本来就是部分清单时，重载后仍然是部分清单：不能因为「重新
          // 载入」就把它当完整书，否则听完判定/自动缓存都会失真。
          partialList: _partial,
          // 部分队列本来就是「本地缓存兜底」：重载时继续优先用磁盘上已有的
          // 文件，不能因为 connectivity 还显示在线就把它们换成网络流。
          preferLocalCache: preferLocalCache ?? _partial,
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
    // iOS 可播口径（legacy 无清单缓存里可能混着 ogg/wma——AVPlayer 必炸）。
    final cached = (snapshot?.entries ?? const <WebDavEntry>[])
        // 按当前平台的可播口径过滤：iOS 排除 AVPlayer 必炸的 ogg/wma，
        // Android 不应跟着排除（原先硬编码 true 会误伤 Android 的缓存续播）。
        .where((e) => book_files.isPlayableEntry(e, ios: Platform.isIOS))
        .toList();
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
      // 启动续播在名单/缓存上可能要等几秒：这期间用户点了百度网盘的书，
      // 播放器已经被别的源占住，不能再拿上次的 WebDAV 队列把人家顶掉。
      if (player.sequenceState.currentSource?.tag is MediaItem) return;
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
        // 整本缓存续播：prepareResume 返回的是从缓存清单重建的条目（不带
        // ETag/LM），在线时会被判成 UNKNOWN 而回退网络流。这里明确要求
        // 优先本地，否则「缓存已整本，不用等网络」的承诺会被悄悄破坏。
        preferLocalCache: prepared.usedCache,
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
    required bool preferLocalCache,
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
      // 上一轮/上一本书留下的源错误类型不能影响这一代的恢复判断。
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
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
      final savedCoverHref = metaCover.isNotEmpty
          ? WebDavStore.noCover
          : (WebDavStore.loadCoverHref(bookPath, scopeKey: scopeKey) ?? WebDavStore.noCover);
      final hasDavCover = savedCoverHref != WebDavStore.noCover;
      // 封面优先级：用户自定义 > 刮削（公开图床）> 书目录（只用本地安全缓存）。
      // 绝不把 WebDAV 认证头交给通知栏/Image 的图片加载器：它们会跟随跨域重定向
      // 并继续把 Authorization 发出去，等于把账号密码送给第三方（与音频源的
      // 安全重定向是同一个必须守住的边界）。书目录封面由 BookCover 走
      // WebDavApi.downloadBytes（同源才带认证）落到本地缓存，这里只读本地文件。
      final customCoverPath = WebDavStore.customCoverVersionOf(bookPath, scopeKey: scopeKey) > 0
          ? await WebDavStore.loadCustomCover(bookPath, scopeKey: scopeKey)
          : null;
      final isAutoVector = customCoverPath != null &&
          WebDavStore.isAutoCustomCover(bookPath, scopeKey: scopeKey);
      Uri? artUri;
      Map<String, String>? artHeaders;
      if (customCoverPath != null && !isAutoVector) {
        // 用户亲手挑的封面最高优先级；自动矢量书封只是占位兜底，让位给真实封面。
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
      if (artUri == null && customCoverPath != null) artUri = Uri.file(customCoverPath);

      final cachedDir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      final local = await WebDavCacheManager.localCacheSnapshot(bookPath, audioFiles, scopeKey: scopeKey);
      final cached = local.files;
      final states = local.states;
      // 服务器原地换过内容（ETag/Last-Modified/大小变了）：本地那份不能再用。
      // 删掉过期文件并回退成网络源；自动缓存会在后续窗口重新下载它。
      var stalePaths = const <String>{};
      final stale = <String>{
        for (final item in states.entries)
          if (item.value == CacheFileVersionState.stale) item.key,
      };
      if (stale.isNotEmpty) {
        await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: scopeKey);
        for (final relPath in stale) {
          cached.remove(relPath);
          states.remove(relPath);
        }
        stalePaths = stale;
      }
      // 当前这一集的本地文件做一次完整性校验：大小相同但尾部损坏/截断的
      // 文件不能当有效缓存（edge_fp 是下载时记的首尾指纹）。
      final startRel = audioFiles[index].relPathUnder(bookPath);
      // 当前集 + 下一集一起做指纹校验：连播/手动切集马上要用的就是下一集，
      // 损坏的 VALID 文件拖到切集才暴露，恢复链还要先吃几秒退避。
      final checkRels = <String>{startRel};
      if (index + 1 < audioFiles.length) {
        checkRels.add(audioFiles[index + 1].relPathUnder(bookPath));
      }
      for (final rel in checkRels) {
        if (states[rel] != CacheFileVersionState.valid) continue;
        try {
          final broken = await WebDavCacheManager.verifyIntegrity(
            bookPath,
            scopeKey: scopeKey,
            only: {rel},
          );
          if (broken.isNotEmpty) {
            LogUtils.logw('WEBDAV', 'cached file integrity broken: ${broken.first.reason}');
            // 指纹「读不了」可能是临时锁/IO 抖动：保留文件只当无效本轮走流，
            // 真损坏（缺失/大小不一致/指纹不一致）才删残片。
            final unreadable = broken.any((b) => b.reason == '边缘指纹无法读取');
            if (!unreadable) {
              await WebDavCacheManager.discardCachedFiles(bookPath, {rel}, scopeKey: scopeKey);
              stalePaths = {...stalePaths, rel};
            }
            cached.remove(rel);
            states.remove(rel);
          }
        } catch (e) {
          LogUtils.loge('WEBDAV', 'verify current cache failed: $e');
        }
      }
      final offline = WebDavNetwork.isOffline;
      // 部分队列是缓存兜底：即使 connectivity 还显示在线（NAS 关机/路由没外网
      // 时很常见），也必须优先用磁盘上已有的文件，否则缓存等于白下。
      final allowUnverified = offline || preferLocalCache || partialList;
      bool usable(String relPath) {
        final state = states[relPath];
        if (state == CacheFileVersionState.valid) return true;
        // 离线/缓存兜底：版本不明/清单丢失的旧缓存允许播放（标成未验证）；
        // 在线走流时不能把旧文件当成服务器当前版本。
        return allowUnverified &&
            (state == CacheFileVersionState.unknown || state == CacheFileVersionState.invalid);
      }

      // 这一份队列里还有多少集要本地播：在线只算 VALID，离线允许 UNKNOWN 降级。
      final allCached = audioFiles.every((entry) => usable(entry.relPathUnder(bookPath)));
      _bookFullyCached = !partialList && allCached;
      _queueHasRemote = !allCached;

      final fileCount = audioFiles.length;
      // 播放决策追踪（排查「明明有缓存却走网络/下一集没声」用）：一行看懂这代
      // 队列每集判了什么状态、各选了什么源。v=版本证实 u=未知 i=无效 s=过期。
      var vCount = 0, uCount = 0, iCount = 0, sCount = 0;
      for (final entry in audioFiles) {
        switch (states[entry.relPathUnder(bookPath)]) {
          case CacheFileVersionState.valid: vCount++;
          case CacheFileVersionState.unknown: uCount++;
          case CacheFileVersionState.invalid: iCount++;
          case CacheFileVersionState.stale: sCount++;
          case null: break;
        }
      }
      LogUtils.log(
        'WEBDAV',
        'queue decision: total=$fileCount offline=$offline v=$vCount u=$uCount i=$iCount s=$sCount',
      );
      final sources = <AudioSource>[];
      // AudioSource 基类不暴露 tag，下标对应的 MediaItem 另存一份。
      final items = <MediaItem>[];
      // 隐私模式：锁屏和通知里不露书名/集名/封面。
      final privacy = WebDavPrefs.privacyMode;
      for (var i = 0; i < fileCount; i++) {
        final entry = audioFiles[i];
        final relPath = entry.relPathUnder(bookPath);
        final isLocal = usable(relPath);
        final unverified = isLocal && states[relPath] != CacheFileVersionState.valid;
        if (unverified) LogUtils.logw('WEBDAV', 'playing unverified cache: $relPath');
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
            // 文件版本指纹：静音/响度段表按它判断缓存是否过期；不带上的话
            // 服务器原地换文件后旧段表还会继续用。
            'webdavETag': entry.etag,
            'webdavLastModified': entry.lastModified,
            'webdavContentLength': entry.contentLength ?? 0,
            'webdavIsLocal': isLocal,
            'webdavCacheUnverified': unverified,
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
          //
          // 边播边缓存：这一集还没缓存时，把流里已经收到的字节顺手写进缓存
          // （旁路写盘，不额外发请求）。跳到中途开始播/用户拖进度时会自动放弃。
          final writer = WebDavCacheManager.streamWriter(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            entry: entry,
          );
          source = WebDavStreamAudioSource(
            config: config,
            entry: entry,
            tag: tag,
            onChunk: writer?.accept,
            onWindowEnd: writer?.pause,
          );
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
        // 在线流装载失败（服务器/代理的 Range、TLS、连接问题等）而这一集还没缓存：
        // 自动缓存当前集后重试一次，避免「必须先手动缓存才能听」。
        final currentRel = audioFiles[index].relPathUnder(bookPath);
        var rescued = false;
        if (!cached.containsKey(currentRel)) {
          LogUtils.logw('WEBDAV', 'stream load failed (${e.code} ${e.message}), auto-cache current file and retry');
          final localPath = await _cacheCurrentForPlayback(
            config,
            bookPath,
            bookName,
            audioFiles[index],
            generation: generation,
          );
          if (localPath != null && generation == _generation) {
            try {
              sources[index] = AudioSource.file(localPath, tag: items[index]);
              await player
                  .setAudioSources(
                    sources,
                    initialIndex: index,
                    initialPosition: Duration(milliseconds: (position * 1000).round()),
                  )
                  .timeout(_loadTimeout);
              rescued = true;
            } catch (retryError) {
              LogUtils.loge('WEBDAV', 'retry with cached source failed: $retryError');
            }
          }
        }
        if (!rescued) {
          // 音源装载失败（404、格式不支持、解码器出错等）：不外抛打断加载流程，
          // 停掉半装的队列、记日志，走 failed 让既有 errorStream → handleError
          // 链路提示用户，可重试换集。外层 catch 仍是最后兜底。
          LogUtils.loge('WEBDAV', 'setAudioSources failed: ${e.code} ${e.message}');
          await _interruptLoad();
          return generation == _generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
        }
      }
      // 加载期间用户又选了别的书：这一份不播，马上会被下一次载入顶掉。
      if (generation != _generation) return WebDavPlayResult.superseded;

      _config = config;
      _loadedBookPath = bookPath;
      _loadedBookName = bookName;
      // 容量淘汰时保护正在播放的这本书（按它自己的书库身份）。
      WebDavCacheManager.notePlaying(bookPath, WebDavApi(config).scopeKey);
      _files = List<WebDavEntry>.unmodifiable(audioFiles);
      _partial = partialList;
      if (!partialList) {
        _partialUpgradeTries = 0;
      } else if (!WebDavNetwork.isOffline) {
        // 在线却装进了部分队列（旧的离线子集/截断列表/缓存兜底）：尽快重列完整
        // 播放清单，否则用户会看到「只有 6 集、下一集播不了」。
        _partialUpgradeTries = 0;
        _schedulePartialUpgrade();
      }
      // 刚换书/重载：先把「上一集/上一位置」对齐到这次的起点。否则换书后
      // 一秒内出错，降级缓存会拿旧书的 _lastGood 下标去找另一集。
      _lastGood = (index: index, position: position);
      _wantPlaying = autoPlay;
      _holdPersistUntil = DateTime.now().add(const Duration(seconds: 2));
      _skipIntroDone = null;
      _skipOutroDone = null;
      // 片尾武装按「本集见过的最小位置」判定：换书/重载必须清掉上一轮的最小值，
      // 否则上一次正常从 0 播过的同一集会让「从片尾附近恢复」被误判为已武装。
      _outroArmKey = null;
      _outroArmMinPos = Duration.zero;
      _ensureWatchingNetwork();
      if (autoPlay) {
        // 播放启动 fire-and-forget：只发起播放并立即返回，加载流程不再挂在
        // 「播放中」——_loading 长期为 true、最近在听/自动缓存/清理全部被推迟。
        // 源此刻已装好，播放启动失败不回滚加载（用户手点播放键即可重试），
        // 错误经这里记日志并走既有 errorStream 链路。
        PlayerUtils.startPlayback();
        // 锁屏/后台的重载也走这条起播路径（completed 后队列只剩当前一集、
        // 缓存后重载下一集等）。just_audio 的 play() 在 audioSession.setActive
        // 返回 false 时会静默翻回 playing=false，必须同样挂出声校验；否则只有
        // 直接 seek 的连播有兜底，重载路径会出现「下一集已切过去却暂停」。
        if (AppLifecycle.backgrounded) {
          _scheduleAdvanceAudibleCheck(index, bookPath);
        }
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
      // 这一代已经装好：上一次源错误的类型不应再影响后续恢复判断。
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
      return WebDavPlayResult.ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load $bookPath failed: $e');
      return generation == _generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
    } finally {
      // 旧代加载结束时新一代可能已经在跑：不能把新的 _loading 清掉。
      if (generation == _generation) {
        _loading = false;
        _runPendingAdvanceIfAny();
      }
    }
  }

  /// completed 事件被 _loading 挡住时，载入结束后在这里补一次切集。
  ///
  /// 电梯/Wi-Fi 切换常见时序：网络事件触发降级/升级重载，正好同时这集播完；
  /// 旧逻辑直接 return，连播意图就永久丢了。这里按「播完那一集的下标」判断，
  /// 如果重载已经换了当前集（例如降级跳集），就不重复跳。
  static void _runPendingAdvanceIfAny() {
    if (_loading) return;
    final pending = _pendingAdvanceIndex;
    if (pending != null) {
      _pendingAdvanceIndex = null;
      final pendingBook = _pendingAdvanceBookPath;
      _pendingAdvanceBookPath = null;
      if (pendingBook != null && pendingBook.isNotEmpty && _loadedBookPath.isNotEmpty && pendingBook != _loadedBookPath) {
        return;
      }
      if (_currentQueueIndex() != pending) return;
      if (!_advancingAfterCompleted) unawaited(_advanceAfterCompleted());
      return;
    }
    final partialPending = _pendingPartialAdvanceIndex;
    if (partialPending != null) {
      _pendingPartialAdvanceIndex = null;
      final pendingBook = _pendingPartialAdvanceBookPath;
      _pendingPartialAdvanceBookPath = null;
      if (pendingBook != null && pendingBook.isNotEmpty && _loadedBookPath.isNotEmpty && pendingBook != _loadedBookPath) {
        return;
      }
      if (_currentQueueIndex() != partialPending) return;
      if (!_partial) {
        // 重载已经把 partial 升级成完整清单：按普通 completed 继续。
        if (!_advancingAfterCompleted) unawaited(_advanceAfterCompleted());
        return;
      }
      unawaited(_extendPartialFromCache(advanceAfterCompleted: true).then((extended) {
        if (!extended && !_extendingPartial && _partial && !_loading && !WebDavNetwork.isOffline) {
          unawaited(_upgradePartial(advanceAfterCompleted: true));
        }
      }));
    }
  }

  /// 播完（completed）后从头重播。
  ///
  /// completed 时 playing 是残留的 true：seek 只会切换条目不出声，直接 play()
  /// 又会被 just_audio 的 `if (playing) return` 本地短路（见
  /// [PlayerUtils.ensureAudibleAfterSkip]）。pause+play 才是完整的「重播」。
  static Future<void> replayFromStart() async {
    // completed 瞬间自动连播可能正在推进（_advanceAfterCompleted）：别跟它抢
    // seek——谁后写谁赢会让终态取决于毫秒级时序。连播本身就会出声，直接让位。
    if (_advancingAfterCompleted) return;
    WebDavSleepTimer.noteInteraction();
    try {
      // completed 时 playing 仍为 true，直接 seek 不保证原生端重新出声；
      // 先 pause 清播放态，seek 回起点后再显式 play。
      if (player.processingState == ProcessingState.completed) {
        await PlayerUtils.pause();
      }
      await PlayerUtils.seek(Duration.zero, index: 0);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'replay seek failed: $e');
    }
    await PlayerUtils.ensureAudibleAfterSkip();
  }

  /// 手动切上一集/下一集（播放页按钮、队列面板、书签跳转共用）。
  ///
  /// 关键在收尾的 [PlayerUtils.ensureAudibleAfterSkip]：completed 后 playing 是
  /// 残留的 true，直接 play() 会被 just_audio 本地短路（「有缓存的下一集点了
  /// 没声」的根因）；pause+play 才真正发到平台。
  static Future<void> skipEpisode(int delta) async {
    WebDavSleepTimer.noteInteraction();
    final now = nowPlaying();
    if (now == null) {
      // 非 WebDAV 队列（如百度网盘）：用序列下标直接 seek，不依赖
      // hasNext——completed 态它经常是 false，next() 会变空操作。
      final sequence = player.sequenceState.sequence;
      final index = player.sequenceState.currentIndex ?? player.currentIndex;
      if (index != null && sequence.isNotEmpty) {
        final target = (index + delta).clamp(0, sequence.length - 1);
        // 听书惯例：上一集在本集已听 >5s → 回本集开头；≤5s 才真切上一集。
        // 首集按上一集 = 重头播当前集（与 WebDAV 分支/player.dart 契约一致）；
        // 末集按下一集保持无动作（与 WebDAV 的 next() 越界语义一致）。
        final replayCurrent = delta < 0 &&
            (target == index || player.position > const Duration(seconds: 5));
        if (replayCurrent ||
            target != index ||
            player.processingState == ProcessingState.completed) {
          await PlayerUtils.seek(Duration.zero, index: target);
        }
      } else if (delta < 0) {
        await PlayerUtils.previous();
      } else {
        await PlayerUtils.next();
      }
      await PlayerUtils.ensureAudibleAfterSkip();
      return;
    }
    if (delta > 0) {
      // WebDAV 下一集：缓存后本地源 / partial 补缓存都由 next() 收口。
      await next();
      return;
    }
    // 听书惯例：上一集在本集已听 >5s → 先回本集开头，≤5s 才真切
    // 上一集——回听语境的高频意图是「重听这段」，不是换集。
    if (PlaybackPolicy.prevAction(delta: delta, index: now.fileIndex, position: player.position) ==
        PrevAction.replay) {
      final ok = await seekTo(now.fileIndex, position: 0);
      LogUtils.log('WEBDAV', 'prev: >5s into episode, replay from 0 (seekOk=$ok)');
      await PlayerUtils.ensureAudibleAfterSkip();
      return;
    }
    // fileCount 异常（旧队列/损坏 tag）时不能拿 -1 当 clamp 上界：直接退回
    // 平台的上一个，避免 ArgumentError 把切集按钮变成崩溃。
    if (now.fileCount <= 0) {
      await PlayerUtils.previous();
      await PlayerUtils.ensureAudibleAfterSkip();
      return;
    }
    final target = (now.fileIndex + delta).clamp(0, now.fileCount - 1);
    final ok = await seekTo(target);
    LogUtils.log('WEBDAV', 'skip: business=$target player=${player.currentIndex} seekOk=$ok completed=${player.processingState.name}');
    await PlayerUtils.ensureAudibleAfterSkip();
  }

  /// 手动「下一集」：统一处理 completed 的残留播放态、装载后才缓存好的下一集，
  /// 以及 partial 队列末尾还能从磁盘补进来的集。返回是否真的切过去了。
  static Future<bool> next() async {
    WebDavSleepTimer.noteInteraction();
    final now = nowPlaying();
    if (now == null) {
      if (!player.hasNext) return false;
      if (player.processingState == ProcessingState.completed) {
        await PlayerUtils.pause();
      }
      await PlayerUtils.next();
      // playing 可能是残留 true：pause+play 才发得到平台。
      await PlayerUtils.ensureAudibleAfterSkip();
      return true;
    }
    final target = now.fileIndex + 1;
    if (target < _files.length) {
      if (await _shouldReloadForLocal(target)) {
        _wantPlaying = true;
        _lastGood = (index: target, position: 0.0);
        final reloaded = await _reload(autoPlay: true, startIndex: target);
        if (reloaded) return true;
        if (player.sequence.isEmpty) return false;
      }
      // completed 时 just_audio 的 playing 仍是 true：只 pause 一次清播放态。
      if (player.processingState == ProcessingState.completed && player.playing) {
        await PlayerUtils.pause();
      }
      final ok = await PlayerUtils.seekWithResult(Duration.zero, index: target);
      if (!ok && player.hasNext) {
        await PlayerUtils.next();
      }
      _wantPlaying = true;
      _lastGood = (index: target, position: 0.0);
      // 避免双重 pause：playing 已清零时直接 startPlayback。
      if (player.playing) {
        await PlayerUtils.ensureAudibleAfterSkip();
      } else {
        PlayerUtils.startPlayback();
      }
      return true;
    }
    // 部分队列播到末尾：磁盘上还有后续缓存就补进队列继续。
    return _extendPartialFromCache(advanceAfterCompleted: true);
  }

  /// 跳到某一集的某个位置。出错后的队列 seek 不起作用，这种情况改成重新载入。
  /// 返回是否真的跳成功：睡眠恢复等调用方只有在 seek 成功后才能认为恢复成功。
  static Future<bool> seekTo(int index, {double position = 0}) async {
    WebDavSleepTimer.noteInteraction();
    final target = Duration(milliseconds: (position * 1000).round());
    final directSeek = isCurrentSource && !_loading && player.processingState != ProcessingState.idle;
    if (directSeek) {
      // 目标是装载后才缓存好的集：先按最新缓存快照重载成文件源，
      // 免得用户点了「有缓存」的一集却去请求必然失败的网络流。
      if (await _shouldReloadForLocal(index)) {
        _pausedAt = null;
        return _reload(autoPlay: _wantPlaying || player.playing, startIndex: index, seekSeconds: position);
      }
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
        // 收尾走 pause+play: completed(睡停在整本末尾)时 startPlayback 被短路。
        await PlayerUtils.ensureAudibleAfterSkip();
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
      _outroArmKey = null;
      _outroArmMinPos = Duration.zero;
      // 出错恢复的快照同步归零，免得重置后一两秒内出错又跳回原位置。
      _lastGood = (index: 0, position: 0);
      final stop = WebDavStore.loadSleepStop();
      if (stop != null && stop.identity.matches(target, currentScopeKey: currentScope)) {
        WebDavStore.clearSleepStop();
      }
      try {
        // 听完整本后停在 completed：playing 是残留的 true，只 seek 会出现
        // 「显示在播其实无声」。先 pause 把播放态清零（重置后不自动开播）。
        if (player.processingState == ProcessingState.completed) {
          await PlayerUtils.pause();
        }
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
      var generation = _generation;
      final wasPlaying = _wantPlaying || player.playing;
      // 任何播放错误都先试缓存：NAS 关机 / 路由没外网时系统仍显示有网，
      // WebDavNetwork 不会报 offline；有缓存就切本地，别等三轮退避后直接停。
      if (!_partial && _queueHasRemote) {
        final preDowngradeError = WebDavStreamAudioSource.lastErrorType;
        final switched = await _downgradeToCache(autoPlay: wasPlaying);
        // 先看 switched：降级成功时它内部走 play() 自己会把代际 +1，
        // 先比代际会把成功分支当「用户换了书」直接 return，后面的收尾全是死代码。
        if (switched) {
          _recoveredAt = DateTime.now();
          _resumeWhenOnline = false;
          _resumeDeadline = null;
          _resumeAfterNetworkGiveUp = false;
          _resumeAfterNetworkDeadline = null;
          _resumeRetryTimer?.cancel();
          _resumeRetryTimer = null;
          _resumeRetryTries = 0;
          // 在线时缓存只是临时兜底：尽快换回完整播放列表，不能停在
          // 旧的部分缓存上（会出现「只剩 6 集、下一集播不了」）。
          _holdPartialUpgrade = preDowngradeError == WebDavSourceExceptionType.authFailed ||
              preDowngradeError == WebDavSourceExceptionType.notFound;
          if (!WebDavNetwork.isOffline && !_holdPartialUpgrade) {
            _partialUpgradeTries = 0;
            _schedulePartialUpgrade();
          }
          return;
        }
        if (generation != _generation) return;
      }
      // 源错误先分类再决定等不等网络：只有网络类错误值得退避重试。
      // 认证失败/文件不存在重试同一份流不会变好，直接给出具体原因。
      final sourceError = WebDavStreamAudioSource.lastErrorType;
      final sourceErrorKey = WebDavStreamAudioSource.lastErrorKey;
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
      if (sourceError != null) {
        // 错误归属校验：静态错误可能来自另一集（预加载/连播窗口），不是当前
        // 出错集的就不采信，避免把别集的错误错安到这集头上。
        final errIdx = _pendingErrorIndex;
        final errHref = (errIdx != null && errIdx >= 0 && errIdx < _files.length)
            ? _files[errIdx].hrefPath
            : null;
        final attributed = sourceErrorKey == null || errHref == null || sourceErrorKey == errHref;
        if (attributed) {
          if (sourceError == WebDavSourceExceptionType.seekUnsupported) {
            _pendingErrorIndex = null;
            _clearResumeIntent();
            await _giveUp('webdav.err_seek_unsupported');
            return;
          }
          if (sourceError == WebDavSourceExceptionType.authFailed) {
            // 账号/权限问题：再等网络也不会恢复，停下并提示去设置里改账号。
            _pendingErrorIndex = null;
            _clearResumeIntent();
            await _giveUp('webdav.err_source_auth');
            return;
          }
          if (sourceError == WebDavSourceExceptionType.notFound) {
            // 这一集在服务器上没了：直接跳过去，别让整本书卡在缺失的一集上。
            _pendingErrorIndex = null;
            final from = errIdx ?? _lastGood?.index ?? _currentQueueIndex();
            final next = from >= 0 ? from + 1 : -1;
            if (next >= 0 && next < _files.length) {
              eventBus.fire(PlayErrorEvent('webdav.err_source_missing'.tr()));
              final generationBeforeReload = _generation;
              final ok = await _reload(
                autoPlay: _wantPlaying || player.playing,
                startIndex: next,
                seekSeconds: 0,
              );
              if (ok) {
                _recoveredAt = DateTime.now();
                _clearResumeIntent();
                return;
              }
              if (_generation != generationBeforeReload + 1) return;
            }
            _clearResumeIntent();
            await _giveUp('webdav.err_source_missing');
            return;
          }
        }
      }
      while (true) {
        if (WebDavNetwork.isOffline) {
          // 缓存已经在上面试过了：没网时只暂停等网络，不跳到别的集。
          final firstTime = !_resumeWhenOnline;
          _resumeWhenOnline = true;
          if (firstTime || _resumeWaitStartedAt == null) {
            _resumeWaitStartedAt = DateTime.now();
          }
          _resumeDeadline = DateTime.now().add(_resumeWaitLimit);
          _resumeAfterNetworkGiveUp = false;
          _resumeAfterNetworkDeadline = null;
          _resumeRetryTimer?.cancel();
          _resumeRetryTimer = null;
          await _pauseQuietly();
          if (firstTime && _wantPlaying) eventBus.fire(PlayErrorEvent('webdav.msg_wait_network'.tr()));
          return;
        }
        if (_recoveries >= _recoverDelays.length) {
          // 系统一直显示有网、服务器却连不上：先停下来，但记住续播意图。
          // 电梯里下一集开头报错、出电梯后网络恢复但 connectivity 没变化时，
          // 靠定时探测把播放接回来。
          _resumeAfterNetworkGiveUp = true;
          _resumeAfterNetworkDeadline ??= DateTime.now().add(_resumeWaitLimit);
          await _giveUp();
          _scheduleResumeRetry();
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
        // 同一集连续第二次出错 → 跳过它，别整本书卡死在这一集上。
        // 只统计「当前恢复目标」的错误：预加载/其它集报的错不能把播放跳走。
        if (errorIndex != null && (good == null ? errorIndex == 0 : errorIndex == good.index)) {
          if (_lastErrorIndex == errorIndex) {
            if (errorIndex + 1 < _files.length) {
              good = (index: errorIndex + 1, position: 0);
            }
            // 新目标重新给两次机会；没有下一集时保持原位，交给后续恢复/提示。
            _lastErrorIndex = null;
          } else {
            _lastErrorIndex = errorIndex;
          }
        } else if (errorIndex != null) {
          // 报错的不是当前恢复目标（例如平台预加载的另一集）：不因它跳集。
          _lastErrorIndex = null;
        }
        final generationBeforeReload = _generation;
        final ok = await _reload(
          autoPlay: _wantPlaying,
          startIndex: good?.index ?? 0,
          seekSeconds: good?.position ?? 0,
        );
        if (ok) {
          _recoveredAt = DateTime.now();
          _resumeAfterNetworkGiveUp = false;
          _resumeAfterNetworkDeadline = null;
          _resumeRetryTimer?.cancel();
          _resumeRetryTimer = null;
          _resumeRetryTries = 0;
          return;
        }
        // _reload 自己会 ++_generation。若还拿旧的 generation 做守卫，下一次
        // 循环开头必然 generation != _generation 直接 return——退避重试和
        // 「同一集第二次出错跳集」都会变成死代码。只有这次重载是我们发起的
        //（generation 只 +1）才继续重试；用户中途换书/换集（+2 以上）则放弃。
        if (_generation != generationBeforeReload + 1) return;
        generation = _generation;
        // 重新载入本身就失败了：隔一会儿接着试。
      }
    } catch (e) {
      // 恢复链路自己也会失败（磁盘/播放器异常）：记日志并吞掉，不能变成未捕获
      // 异步错误——否则调用方的 .then（补升级/重试）会整段跳过。
      LogUtils.loge('WEBDAV', 'recover failed: ${e.runtimeType}: $e');
    } finally {
      _recovering = false;
    }
  }

  static DateTime? _lastGiveUpAt;

  static Future<void> _giveUp([String messageKey = 'webdav.msg_play_failed']) async {
    _lastGiveUpAt = DateTime.now();
    _wantPlaying = false;
    _resumeWhenOnline = false;
    await _pauseQuietly();
    eventBus.fire(PlayErrorEvent(messageKey.tr()));
  }

  /// 放弃「等网络恢复再续播」的意图和定时探测。
  ///
  /// 只给「重试也不会好」的终态用（定位不支持、账号失效、文件缺失）；
  /// 网络类失败要保留这个意图，靠 [_scheduleResumeRetry] 把播放接回来。
  static void _clearResumeIntent() {
    _resumeWhenOnline = false;
    _resumeDeadline = null;
    _resumeAfterNetworkGiveUp = false;
    _resumeAfterNetworkDeadline = null;
    _resumeRetryTimer?.cancel();
    _resumeRetryTimer = null;
    _resumeRetryTries = 0;
  }

  /// 退避用完但网络可能只是暂时不可达：每分钟探一次，恢复就接着播。
  /// 不依赖 connectivity 变化（Wi-Fi 一直连着、只是没外网时它不会报事件）。
  static void _scheduleResumeRetry() {
    if (_resumeRetryTimer != null) return;
    if (_resumeRetryTries >= 30) return;
    _resumeRetryTries++;
    _resumeRetryTimer = Timer(const Duration(seconds: 60), () {
      _resumeRetryTimer = null;
      if (!_resumeAfterNetworkGiveUp) return;
      final deadline = _resumeAfterNetworkDeadline;
      if (deadline == null || DateTime.now().isAfter(deadline)) {
        _resumeAfterNetworkGiveUp = false;
        return;
      }
      if (!isCurrentSource) {
        _resumeAfterNetworkGiveUp = false;
        return;
      }
      if (_loading || _recovering || _files.isEmpty) {
        _scheduleResumeRetry();
        return;
      }
      // f986995 只给百度补了「放弃后用户暂停不让位」——WebDAV 侧同场景
      // （退避期暂停→重载失败→放弃）此前会强设 _wantPlaying=true 自动开播。
      if (_userPausedAfterGiveUp()) {
        _resumeAfterNetworkGiveUp = false;
        return;
      }
      _wantPlaying = true;
      unawaited(_recoverNow());
    });
  }

  /// 放弃等网之后用户主动按过暂停（且没再按播放）：探测/回网不得自动响。
  /// 基准用放弃时刻（_giveUp 里记录），与百度侧 _stoppedAt 同构。
  static bool _userPausedAfterGiveUp() => PlaybackPolicy.userPausedSince(
        pauseAt: AudioRouteGuard.lastUserPauseAt,
        playAt: AudioRouteGuard.lastUserPlayAt,
        eventAt: _lastGiveUpAt,
      );

  /// 带超时的 pause：completed 连播路径用。原生层卡住时 pause 可能永不
  /// 返回，_advancingAfterCompleted 会永远 true——整个会话的自动连播失效。
  static Future<void> _pauseWithDeadline() async {
    // 记录内部 pause 的时刻：它的 playing=false/ready 事件可能晚于
    // _advancingAfterCompleted 的生命周期，trackState 要能认出这不是用户暂停。
    _advancePauseAt = DateTime.now();
    try {
      await PlayerUtils.pause().timeout(const Duration(seconds: 5));
    } catch (e) {
      LogUtils.logw('WEBDAV', 'advance pause timeout/failure: $e');
    }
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
    // 电梯里断网正好赶上本集播完：自动连播那次切集会失败并停在 completed。
    // 网络一恢复就先补一次切集，别等用户手动点下一集。
    if (player.processingState == ProcessingState.completed &&
        !_advancingAfterCompleted &&
        _files.isNotEmpty) {
      unawaited(_advanceAfterCompleted());
    }
    if (_resumeAfterNetworkGiveUp) {
      final deadline = _resumeAfterNetworkDeadline;
      _resumeAfterNetworkGiveUp = false;
      _resumeAfterNetworkDeadline = null;
      _resumeRetryTimer?.cancel();
      _resumeRetryTimer = null;
      _resumeRetryTries = 0;
      if (deadline == null || DateTime.now().isAfter(deadline)) return;
      if (_userPausedAfterGiveUp()) {
        _resumeAfterNetworkGiveUp = false;
        return;
      }
      _wantPlaying = true;
      unawaited(_recoverNow().then((_) {
        final upgrade = _startPartialUpgrade();
        if (upgrade != null) unawaited(upgrade);
      }));
      return;
    }
    if (_resumeWhenOnline) {
      final deadline = _resumeDeadline;
      final waitStartedAt = _resumeWaitStartedAt;
      _resumeWhenOnline = false;
      _resumeWaitStartedAt = null;
      if (deadline == null || DateTime.now().isAfter(deadline)) return;
      // 等网期间用户在锁屏/蓝牙上明确按过暂停（且之后没再按播放）：不回网自动响。
      if (PlaybackPolicy.userPausedSince(
        pauseAt: AudioRouteGuard.lastUserPauseAt,
        playAt: AudioRouteGuard.lastUserPlayAt,
        eventAt: waitStartedAt,
      )) {
        LogUtils.log('WEBDAV', 'network back but user paused during offline wait, skip auto resume');
        return;
      }
      // 先恢复播放；恢复完如果队列还是离线子集，再换成完整队列。
      // 只做前者会一直停在「已缓存的那几集」，联网后拿不回完整播放列表。
      unawaited(_recoverNow().then((_) {
        final upgrade = _startPartialUpgrade();
        if (upgrade != null) unawaited(upgrade);
      }));
      return;
    }
    // 离线时只装进了已缓存的那几集：联网了换成完整队列，位置不变。
    final upgrade = _startPartialUpgrade();
    if (upgrade != null) unawaited(upgrade);
  }

  /// 网络断开但本地有缓存：把队列换成「已缓存的那几集」，从上次位置继续。
  ///
  /// 只有当前这一集确实在缓存里才切；当前集没缓存就保持原状，交给正常的
  /// 离线暂停/等网络逻辑。切换后标记 partial，联网时再由 [_upgradePartial] 换回完整队列。
  /// 网络断开/服务器连不上但本地有缓存：把队列换成「当前清单里实际缓存的
  /// 那几集」，从上次位置继续。返回是否真的切换成功。
  ///
  /// 用「播放清单 + 磁盘实际文件」而不是 manifest expected：旧清单/部分清单
  /// 可能漏登记已经缓存好的这一集，不能因此把有缓存的播放误判成没缓存。
  static Future<bool> _downgradeToCache({bool? autoPlay}) async {
    final config = _config;
    if (config == null || _files.isEmpty || _loading) return false;
    final extras = _currentExtras();
    // 队列被平台清空后 currentItem 可能拿不到 extras（iOS 出错即 removeAll）：
    // 和 _reload 一样退回载入时登记的书身份，不能因为拿不到就放弃降级。
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : _loadedBookPath;
    if (bookPath.isEmpty) return false;
    final generation = _generation;
    final good = _lastGood;
    var relPath = extras['webdavFilePath'] as String? ?? '';
    var position = player.position.inMilliseconds / 1000.0;
    if (good != null && good.index >= 0 && good.index < _files.length) {
      relPath = _files[good.index].relPathUnder(bookPath);
      position = good.position;
    }
    if (relPath.isEmpty) return false;
    final rel = relPath;
    final scopeKey = WebDavApi(config).scopeKey;
    final List<WebDavEntry> cachedList;
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return false;
      var onDisk = await WebDavCacheManager.cachedFilesIn(dir);
      final stale = await WebDavCacheManager.stalePathsFor(bookPath, _files, scopeKey: scopeKey);
      if (stale.isNotEmpty) {
        await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: scopeKey);
        onDisk = {
          for (final item in onDisk.entries)
            if (!stale.contains(item.key)) item.key: item.value,
        };
      }
      cachedList = [
        for (final entry in _files)
          if (onDisk.containsKey(entry.relPathUnder(bookPath))) entry,
      ];
    } catch (e) {
      LogUtils.loge('WEBDAV', 'downgrade to cache failed: $e');
      return false;
    }
    if (generation != _generation || _loading || cachedList.isEmpty) return false;
    var index = cachedList.indexWhere((entry) => entry.relPathUnder(bookPath) == rel);
    var skippedUncached = false;
    if (index < 0) {
      // 当前集没有缓存：断网/服务器挂了它本来就播不下去，与其干等网络，
      // 不如从业务顺序里「当前集之后第一个有缓存的集」继续（cachedList 保持
      // _files 顺序，indexOf 就是业务下标）。跳集必须让用户知道，不能无声。
      final currentIdx = _currentQueueIndex();
      if (currentIdx < 0) return false;
      for (var i = 0; i < cachedList.length; i++) {
        if (_files.indexOf(cachedList[i]) >= currentIdx) {
          index = i;
          skippedUncached = true;
          break;
        }
      }
      if (index < 0) return false; // 当前集之后没有任何缓存：维持原状等网络
      position = 0;
      LogUtils.log('WEBDAV', 'offline skip uncached episode, resume at ${cachedList[index].name}');
      eventBus.fire(PlayErrorEvent('webdav.offline_skip_cached'.tr()));
    }
    if (_partial && _files.length == cachedList.length) return true;
    LogUtils.log('WEBDAV', 'switch to ${cachedList.length} cached files at ${cachedList[index].name}');
    await flush();
    if (generation != _generation) return false;
    final result = await play(
      config: config,
      bookPath: bookPath,
      bookName: extraPath.isNotEmpty ? (extras['webdavBookName'] as String? ?? '') : _loadedBookName,
      audioFiles: cachedList,
      startIndex: index,
      seekSeconds: skippedUncached ? 0 : position,
      autoPlay: autoPlay ?? _wantPlaying,
      partialList: true,
      // 这是错误/断网降级路径：缓存文件就是用户此刻唯一能听的内容，
      // 不能因为 connectivity 还显示在线就重新回到必然失败的网络流。
      preferLocalCache: true,
    );
    return result == WebDavPlayResult.ok;
  }

  /// 降级到部分缓存后，隔一会儿把完整播放列表换回来；只重试有限次数，
  /// 避免服务器长期不可达时一直探测。
  /// 凭据/服务器配置更新后调用：解除 401/403 降级时的升级挂起，
  /// 让用户不必重新选书也能把缓存子集换回完整队列。
  static void releasePartialUpgradeHold() {
    if (!_holdPartialUpgrade) return;
    _holdPartialUpgrade = false;
    _partialUpgradeTries = 0;
    if (_partial && !WebDavNetwork.isOffline) _schedulePartialUpgrade(delay: Duration.zero);
  }

  static void _schedulePartialUpgrade({Duration delay = const Duration(seconds: 3)}) {
    if (_partialUpgradeTries >= 3) return;
    _partialUpgradeTimer?.cancel();
    _partialUpgradeTimer = Timer(delay, () {
      _partialUpgradeTimer = null;
      final upgrade = _startPartialUpgrade();
      if (upgrade == null) return;
      _partialUpgradeTries++;
      unawaited(upgrade.catchError((Object _) {}).whenComplete(() {
        if (_partial && !_loading && !WebDavNetwork.isOffline) {
          _schedulePartialUpgrade(delay: const Duration(seconds: 60));
        }
      }));
    });
  }

  /// 网络恢复时把部分队列换成完整队列，但要避开两个会毁掉连播的时机：
  ///
  /// * 本集已经播完：用 [advanceAfterCompleted]，从完整清单的下一集起播；
  /// * 本集只剩最后十几秒：不能重载当前集，否则正好打断结尾、也不会进
  ///   completed 自动连播。等下一集起播后再由定时器升级。
  ///
  /// 返回 null 表示这次不升级（条件不满足或时机不佳）。
  static Future<void>? _startPartialUpgrade() {
    if (_holdPartialUpgrade || !_partial || _loading || _files.isEmpty || WebDavNetwork.isOffline) {
      return null;
    }
    // completed 瞬间自动连播正在推进时不得并发升级：advance 先把队列切到
    // N+1，upgrade 随后按「当前集=N+1 播完」从 N+2 重载 → N+1 只响两三秒
    // 就被顶掉（跳一集）。与 completed→advance 的入口检查对称。
    if (_advancingAfterCompleted) {
      return null;
    }
    if (player.processingState == ProcessingState.completed) {
      return _upgradePartial(advanceAfterCompleted: true);
    }
    // 锁屏/后台正在播时不要主动 stop()+setAudioSources() 重建队列，
    // 避免 iOS 后台挂起或打断音频输出；等播完或回到前台再升级。
    if (AppLifecycle.backgrounded && player.playing) {
      return null;
    }
    final duration = player.duration;
    if (duration != null && duration > Duration.zero) {
      final remaining = duration - player.position;
      if (remaining <= const Duration(seconds: 15)) return null;
    }
    return _upgradePartial();
  }

  /// 队列里这一集的音源是不是本地文件（装载时写进 tag 的标记）。
  static bool _queueSourceIsLocal(int index) {
    final sequence = player.sequence;
    if (index < 0 || index >= sequence.length) return false;
    final tag = sequence[index].tag;
    return tag is MediaItem && tag.extras?['webdavIsLocal'] == true;
  }

  /// 这一集现在能不能用磁盘缓存播。
  ///
  /// 队列音源是装载时决定的：装载后才缓存好的下一集仍挂着网络流。切集/跳集
  /// 前用它判断要不要按当前缓存快照重新装载，别让「明明有缓存」的下一集
  /// 继续去撞已经不可用的网络。
  static Future<bool> _shouldReloadForLocal(int index) async {
    if (_loading) return false;
    final config = _config;
    if (config == null || index < 0 || index >= _files.length) return false;
    final extras = _currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : _loadedBookPath;
    if (bookPath.isEmpty) return false;
    // 队列已经换书但 extras 还是旧书：不要把旧书的下标套到新队列上。
    if (_loadedBookPath.isNotEmpty && bookPath != _loadedBookPath) return false;
    if (_queueSourceIsLocal(index)) return false;
    try {
      final local = await WebDavCacheManager.localCacheSnapshot(
        bookPath,
        _files,
        scopeKey: WebDavApi(config).scopeKey,
      );
      final state = local.states[_files[index].relPathUnder(bookPath)];
      if (state == CacheFileVersionState.valid) return true;
      // 离线时 unknown/invalid 也能播（_load 的 same 规则）。
      return WebDavNetwork.isOffline &&
          (state == CacheFileVersionState.unknown || state == CacheFileVersionState.invalid);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'check local source for $index failed: $e');
      return false;
    }
  }

  /// 部分队列播到末尾：把后来才缓存好的集从磁盘补进队列，不依赖服务器。
  ///
  /// 错误降级后 [_files] 只是一份冻结的缓存子集；预取/手动缓存之后继续落盘的
  /// 新集不在里面，播到子集末尾就会「明明有缓存却停住」。这里用磁盘实际文件
  /// 重组一份 partial 队列，从当前集的下一集起播。返回是否真的补进并起播。
  static Future<bool> _extendPartialFromCache({required bool advanceAfterCompleted}) async {
    // completed 可能连续发多个事件：补队列本身会重载播放器，不能重入。
    if (_extendingPartial) return false;
    _extendingPartial = true;
    try {
      return await _extendPartialFromCacheImpl(advanceAfterCompleted: advanceAfterCompleted);
    } finally {
      _extendingPartial = false;
    }
  }

  static Future<bool> _extendPartialFromCacheImpl({required bool advanceAfterCompleted}) async {
    if (!_partial || _loading) return false;
    final config = _config;
    if (config == null || _files.isEmpty) return false;
    final extras = _currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : _loadedBookPath;
    if (bookPath.isEmpty || (_loadedBookPath.isNotEmpty && bookPath != _loadedBookPath)) return false;
    final generation = _generation;
    final scopeKey = WebDavApi(config).scopeKey;
    final Map<String, int> onDisk;
    final List<WebDavEntry> merged;
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return false;
      onDisk = await WebDavCacheManager.cachedFilesIn(dir);
      if (onDisk.isEmpty) return false;
      // 已知集会查清单，服务器已原地换过的文件不能补进来；后来才缓存的新集
      // 没有当前服务器清单可比，按磁盘实际文件使用（离线队列同一规则）。
      final stale = await WebDavCacheManager.stalePathsFor(bookPath, _files, scopeKey: scopeKey);
      merged = [
        for (final relPath in book_files.orderRelPaths(onDisk.keys))
          if (!stale.contains(relPath)) WebDavEntry.under(bookPath, relPath, size: onDisk[relPath]),
      ];
    } catch (e) {
      LogUtils.loge('WEBDAV', 'extend partial queue from cache failed: $e');
      return false;
    }
    if (generation != _generation || !_partial || _loading) return false;
    final known = {for (final entry in _files) entry.relPathUnder(bookPath)};
    var added = false;
    for (final entry in merged) {
      if (!known.contains(entry.relPathUnder(bookPath))) {
        added = true;
        break;
      }
    }
    if (!added) return false;
    final currentPath = _currentRelPath(bookPath, extras);
    if (currentPath.isEmpty) return false;
    final currentIndex = merged.indexWhere((entry) => entry.relPathUnder(bookPath) == currentPath);
    if (currentIndex < 0) return false;
    final target = advanceAfterCompleted ? currentIndex + 1 : currentIndex;
    if (target < 0 || target >= merged.length) return false;
    await flush();
    if (generation != _generation || !_partial || _loading) return false;
    LogUtils.log('WEBDAV', 'extend partial queue: ${_files.length} -> ${merged.length} files');
    final result = await play(
      config: config,
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? _loadedBookName,
      audioFiles: merged,
      startIndex: target,
      seekSeconds: 0,
      autoPlay: true,
      partialList: true,
      preferLocalCache: true,
    );
    if (result == WebDavPlayResult.ok) {
      // 能补进新集说明缓存最近还在增长（服务器可能已经恢复）：给完整清单
      // 升级一次机会，别让此前失败的 3 次上限把 partial 永久钉死。
      _partialUpgradeTries = 0;
      return true;
    }
    return false;
  }

  /// completed 时把这一集末尾位置落盘（含队列 extras 被平台清空的回退）。
  static void _persistOnCompleted() {
    final duration = player.duration;
    if (duration == null) return;
    final extras = _currentExtras();
    if (extras['sourceType'] == sourceType) {
      _persist(extras, duration.inMilliseconds / 1000.0, DateTime.now());
    } else {
      _persistCompletedFallback(duration.inMilliseconds / 1000.0, DateTime.now());
    }
  }

  /// completed 后主动切下一集：不依赖平台在 initialIndex>0 时的自动连播。
  ///
  /// 不能只看 [player.hasNext]：真机上没有缓存、随机起播时，平台偶尔不把
  /// 完整队列的“下一个”算出来（completed 时 hasNext=false），但 WebDAV
  /// 自己的 [_files] + 当前集下标仍然知道下一集是谁。优先按队列下标直接
  /// seek；队列本身只剩一集（平台没接全）时用 [_files] 重新载入完整队列。
  ///
  /// [wrapToFirst] 用于列表循环播到末集、平台停在 completed 没自己回绕时回到第 1 集。
  ///
  /// completed 后 playing 是残留的 true，而 just_audio 的 play() 会在
  /// `if (playing) return` 本地短路、发不到平台——所以不能只调 play()，必须走
  /// [PlayerUtils.ensureAudibleAfterSkip]（先 pause 翻标志再 play）才能出声。
  static Future<void> _advanceAfterCompleted({bool wrapToFirst = false}) async {
    if (_advancingAfterCompleted || _loading) return;
    _advancingAfterCompleted = true;
    _pendingAdvanceIndex = null;
    _pendingAdvanceBookPath = null;
    final generation = _generation;
    var advanced = false;
    try {
      final current = _currentQueueIndex();
      final next = wrapToFirst ? 0 : current + 1;
      if (current >= 0 && next < _files.length && next != current) {
        // 先把恢复基准对齐到下一集：seek/重载期间网络流失败时，错误恢复
        // 也必须从下一集接着来，不能回退到上一集末尾重放。
        _wantPlaying = true;
        _advanceFromIndex = current;
        _lastGood = (index: next, position: 0.0);
        // 下一集在装载后才缓存好：前台优先按最新缓存快照重载；
        // 锁屏/后台下若下一集已在现有队列里，不主动 stop()+setAudioSources()
        // 重建队列（iOS 锁屏下停播等重载容易被挂起），直接切过去，真失败再降级缓存。
        final canDirectAdvanceInQueue = player.sequence.length > next;
        final shouldReloadLocal =
            (!AppLifecycle.backgrounded || !canDirectAdvanceInQueue) && await _shouldReloadForLocal(next);
        if (shouldReloadLocal) {
          final reloaded = await _reload(autoPlay: true, startIndex: next);
          if (reloaded) {
            advanced = true;
          } else {
            LogUtils.loge('WEBDAV', 'reload next episode from cache failed: $next');
            // 本地缓存装不上（文件被锁/损坏/刚好被清理）：别无声停住，
            // 交给既有恢复链重新选源/提示；稍后再补一次切集。
            if (!_loading) unawaited(_recoverNow());
            _scheduleAdvanceRetry();
          }
          return;
        }
        if (canDirectAdvanceInQueue) {
          // completed 时 playing 常为 true：只 pause 一次把播放态清零，避免双重 pause。
          if (player.processingState == ProcessingState.completed && player.playing) {
            await _pauseWithDeadline();
            if (generation != _generation) return;
          }
          final ok = await PlayerUtils.seekWithResult(Duration.zero, index: next);
          if (generation != _generation) return;
          if (!ok) {
            // 队列下标不可用时退回平台的下一个；completed 态 hasNext 常为 false，
            // 这时绝不能带着旧下标直接 startPlayback()（会把刚播完的这一集重播
            // 一遍）：交给错误恢复 + 定时重试切到下一集。
            if (player.hasNext) {
              await PlayerUtils.next();
            } else {
              if (!_loading) unawaited(_recoverNow());
              _scheduleAdvanceRetry();
              return;
            }
          }
        } else {
          // 平台只接了部分/一集：用 WebDAV 的完整清单重载，从下一集起播。
          final reloaded = await _reload(autoPlay: true, startIndex: next);
          if (reloaded) {
            advanced = true;
          } else {
            _scheduleAdvanceRetry();
          }
          return;
        }
      } else if (player.hasNext) {
        if (player.processingState == ProcessingState.completed && player.playing) {
          await _pauseWithDeadline();
          if (generation != _generation) return;
        }
        await PlayerUtils.next();
        if (generation != _generation) return;
      } else {
        return;
      }
      if (generation != _generation) return;
      // 避免双重 pause：前面已清零 playing=false 时直接发起播放，
      // 否则（残留 true）仍走 pause+play 破除 just_audio 本地短路。
      if (player.playing) {
        await PlayerUtils.ensureAudibleAfterSkip();
      } else {
        PlayerUtils.startPlayback();
      }
      advanced = true;
      // 锁屏/后台下 startPlayback 是 fire-and-forget：若 just_audio 的
      // audioSession.setActive(true) 返回 false，它会把 playing 翻回 false 且
      // 根本不发平台 play，表现为「已切到下一集却不出声」。挂一次性校验兜底。
      _scheduleAdvanceAudibleCheck(next, _loadedBookPath);
      LogUtils.log('WEBDAV', 'completed -> auto play next episode');
    } catch (e) {
      advanced = false;
      LogUtils.loge('WEBDAV', 'auto advance after completed failed: $e');
      _scheduleAdvanceRetry();
    } finally {
      _advancingAfterCompleted = false;
      if (advanced) {
        _advanceRetryTimer?.cancel();
        _advanceRetryTimer = null;
        _advanceRetryTries = 0;
        _advanceFromIndex = null;
      }
    }
  }

  /// 切到下一集后确认真的出声，兜住锁屏/后台下 just_audio 的静默 play 失败。
  ///
  /// 用户主动暂停（[noteUserPause]）或睡眠定时收尾（[WebDavSleepTimer.fires]
  /// 增加）会撤销/中止校验，不会把用户刚按停的播放错误拉起来。
  ///
  /// 不再绑定 generation：连播后的缓存升级/网络重载也会递增 generation，
  /// 旧版校验会在这种时序下直接取消，表现为「偶发」不补播。这里改用书路径 +
  /// 集下标确认仍是同一集；加载/连播正在推进时只顺延，不丢校验。
  static void _scheduleAdvanceAudibleCheck(int expectedIndex, String expectedBookPath) {
    _advanceAudibleCheckTimer?.cancel();
    _advanceAudibleCheckTries = 0;
    final firesAtStart = WebDavSleepTimer.fires;
    var transientWaits = 0;
    void check() {
      _advanceAudibleCheckTimer = null;
      if (!isCurrentSource) return;
      final currentBook = _currentExtras()['webdavBookPath'];
      if (expectedBookPath.isNotEmpty &&
          currentBook is String &&
          currentBook.isNotEmpty &&
          currentBook != expectedBookPath) {
        return;
      }
      if (_currentQueueIndex() != expectedIndex) return;
      if (player.playing) return;
      // 用户主动暂停、睡眠定时收尾、系统中断（来电/别的 App 抢占）：
      // 不要擅自把播放拉起来。
      if (!_wantPlaying || WebDavSleepTimer.fires != firesAtStart || AudioRouteGuard.isInterrupted) return;
      // 载入/连播还在推进：等它收尾，别把一次正常的时序当成静默失败。
      if (_loading || _advancingAfterCompleted) {
        if (transientWaits < 5) {
          transientWaits++;
          _advanceAudibleCheckTimer = Timer(const Duration(seconds: 1), check);
        }
        return;
      }
      if (player.processingState == ProcessingState.completed) {
        _scheduleAdvanceRetry();
        return;
      }
      if (_advanceAudibleCheckTries >= 2) {
        _scheduleAdvanceRetry();
        return;
      }
      _advanceAudibleCheckTries++;
      LogUtils.log('WEBDAV', 'advance play not audible, retry pause+play at $expectedIndex');
      PlayerUtils.ensureAudibleAfterSkip();
      _advanceAudibleCheckTimer = Timer(const Duration(seconds: 2), check);
    }
    _advanceAudibleCheckTimer = Timer(const Duration(seconds: 1), check);
  }

  /// 自动连播失败（断网切集/缓存装不上/平台 seek 失败）时，等几秒再试。
  ///
  /// 电梯里断网 → 出电梯网络恢复的场景：completed 时那一次切集可能正好撞上
  /// 网络不可用，失败后只能停在末尾；不补重试就永远不会再连播。
  static void _scheduleAdvanceRetry() {
    if (_advanceRetryTries >= 12) return;
    if (_advanceRetryTimer != null) return;
    _advanceRetryTries++;
    _advanceRetryTimer = Timer(const Duration(seconds: 5), () {
      _advanceRetryTimer = null;
      if (!isCurrentSource || _loading || _advancingAfterCompleted) return;
      if (player.processingState != ProcessingState.completed) return;
      final current = _currentQueueIndex();
      final queueHasNext = current >= 0 && current + 1 < _files.length;
      if (!queueHasNext && !player.hasNext) return;
      unawaited(_advanceAfterCompleted());
    });
  }

  static Future<void> _upgradePartial({bool advanceAfterCompleted = false}) async {
    final config = _config;
    final extras = _currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : _loadedBookPath;
    if (config == null || bookPath.isEmpty) return;
    final generation = _generation;
    final book_files.WebDavBookPlaylist playlist;
    try {
      playlist = await listBookPlaylist(config, bookPath).timeout(_listTimeout);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'upgrade partial queue failed: $e');
      // 服务器暂时连不上：过一会儿再试，别让部分缓存成为永久队列。
      if (_partial && !_loading && !WebDavNetwork.isOffline) {
        _schedulePartialUpgrade(delay: const Duration(seconds: 60));
      }
      return;
    }
    if (generation != _generation || !_partial || _loading) return;
    // 服务器清单本身不完整（截断/失败/重复）：不能拿来升级。
    if (!playlist.complete) return;
    final decision = book_files.decidePartialUpgrade(
      current: _files,
      next: playlist.files,
      bookPath: bookPath,
      playingPath: _currentRelPath(bookPath, extras),
    );
    if (decision == book_files.PartialUpgrade.none) return;
    // 等进度落盘。这里会 await：flush 期间用户可能切书、暂停、切集，所以
    // flush 之后必须重新检查 generation/partial/loading，并重新读取当前
    // 文件和位置——不能沿用 flush 前的 extras / playlist 决策。
    final capturedGeneration = generation;
    await flush();
    if (capturedGeneration != _generation || !_partial || _loading) return;
    final nowExtras = _currentExtras();
    final nowExtraPath = nowExtras['webdavBookPath'] as String? ?? '';
    // 队列被平台清空后 extras 是空的：不能因此放弃升级，也不能把空路径
    // 当成「换书」；有值且不是本书才作废。
    if (nowExtraPath.isNotEmpty && nowExtraPath != bookPath) return;
    final extrasMissing = nowExtraPath.isEmpty;
    // markComplete 与完整升级都使用最新 playlist.files（含最新 ETag/大小），
    // 不再用可能过期的 _files。
    final currentPath = _currentRelPath(bookPath, nowExtras);
    var nextIndex = _indexOfRelPath(playlist.files, bookPath, currentPath);
    if (nextIndex < 0 && currentPath.isEmpty) {
      final currentIndex = _currentQueueIndex();
      if (currentIndex >= 0 && currentIndex < playlist.files.length) nextIndex = currentIndex;
    }
    if (nextIndex < 0) {
      // 正在播的集在新清单里不存在了（服务器删集/改名）：升级会跳到别的集，
      // 不能覆盖用户正在听的内容。
      return;
    }
    var position = player.position.inMilliseconds / 1000.0;
    if (extrasMissing && position <= 0) {
      position = _lastGood?.position ?? position;
    }
    var autoPlay = _wantPlaying || player.playing;
    // 网络恢复触发的升级可能正好赶在这集播完的瞬间：completed 时不能把
    // 同一集按“当前集”重载到末尾，必须从完整清单的下一集起播。
    final shouldAdvance = advanceAfterCompleted || player.processingState == ProcessingState.completed;
    if (shouldAdvance) {
      // 当前集已经播完：从完整清单里取它的下一集，0 秒起播。
      // 完整清单也没有下一集（真到全书末尾）就保持停止。
      final following = nextIndex + 1;
      if (following >= playlist.files.length) return;
      nextIndex = following;
      position = 0;
      autoPlay = true;
    }
    await play(
      config: config,
      bookPath: bookPath,
      bookName: nowExtras['webdavBookName'] as String? ?? _loadedBookName,
      audioFiles: playlist.files,
      startIndex: nextIndex,
      seekSeconds: position,
      autoPlay: autoPlay,
      // 完整升级后队列就是完整书：路径集合来自权威清单。
      partialList: false,
    );
  }

  /// 当前集相对书目录的路径：优先用队列 tag 的 extras；平台清空队列时
  /// （iOS 出错 removeAll）退回最近一次确认过的播放位置。
  static String _currentRelPath(String bookPath, Map<String, dynamic> extras) {
    final path = extras['webdavFilePath'] as String? ?? '';
    if (path.isNotEmpty) return path;
    // completed 时平台可能已清空 currentSource tag；先认「正在推进的那一集」，
    // 不能直接用 _lastGood：_advanceAfterCompleted 会提前把它对齐到「下一集」，
    // 拿它当 current 再 +1 会跳过一集。
    final from = _advanceFromIndex;
    if (player.processingState == ProcessingState.completed &&
        from != null &&
        from >= 0 &&
        from < _files.length) {
      return _files[from].relPathUnder(bookPath);
    }
    final index = currentItem != null ? _currentQueueIndex() : -1;
    if (index >= 0 && index < _files.length) {
      return _files[index].relPathUnder(bookPath);
    }
    final good = _lastGood;
    if (good != null && good.index >= 0 && good.index < _files.length) {
      return _files[good.index].relPathUnder(bookPath);
    }
    return '';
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

  static WebDavSkipSettings? _skipSettingsFor(String bookKey, Map<String, dynamic> extras) {
    final rawScope = extras['webdavScopeKey'];
    final scope = rawScope is String && rawScope.isNotEmpty ? rawScope : null;
    final cacheKey = '${scope ?? WebDavStore.currentScopeKey}|$bookKey';
    if (_skipCacheKey == cacheKey && _skipCacheRevision == WebDavStore.skipSettingsRevision) {
      return _skipCacheValue;
    }
    _skipCacheKey = cacheKey;
    _skipCacheRevision = WebDavStore.skipSettingsRevision;
    _skipCacheValue = WebDavStore.loadSkip(bookKey, scopeKey: scope);
    return _skipCacheValue;
  }

  /// positionStream 每个节拍都会进来：按这本书的设置自动跳过片头、片尾切下一集。
  /// 只在真的在播时生效；同一集各只跳一次。
  static void maybeAutoSkip(Map<String, dynamic> extras, Duration position) {
    if (!player.playing) return;
    final bookKey = skipBookKey(extras);
    if (bookKey == null) return;
    final settings = _skipSettingsFor(bookKey, extras);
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
    // outroArmed：本集见过的最小位置已落在片尾窗口内（留 1.5s
    // 保护）→ 本次禁用片尾跳过。从片尾附近恢复收听时，不被立刻踢去下一集。
    if (_outroArmKey != key) {
      _outroArmKey = key;
      _outroArmMinPos = position;
    } else if (position < _outroArmMinPos) {
      _outroArmMinPos = position;
    }
    final outroDur = Duration(seconds: settings.outroSeconds);
    // 判定规则在 PlaybackPolicy.outroArmed（纯函数，审计结论固化处）。
    final outroArmed = PlaybackPolicy.outroArmed(
      startPos: _outroArmMinPos,
      duration: duration,
      outro: outroDur,
    );
    // ❗不信 player.hasNext：completed/出错边界上平台偶尔给 hasNext=false，
    // 与 _advanceAfterCompleted 同口径用 _files + _currentQueueIndex 判定。
    final index = _currentQueueIndex();
    final hasNext = index >= 0 && index + 1 < _files.length;
    if (!shouldSkipOutro(
      settings: settings,
      position: position,
      duration: duration ?? Duration.zero,
      hasNext: hasNext,
      armed: outroArmed,
    )) {
      return;
    }
    if (index < 0 || !hasNext) return;
    _skipOutroDone = key;
    LogUtils.log('WEBDAV', 'skip outro ${settings.outroSeconds}s -> next');
    unawaited(next());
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
    // 已经真正播到别的集：completed 切集目标作废。
    if (_advanceFromIndex != null && fileIndex != _advanceFromIndex) {
      _advanceFromIndex = null;
    }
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

  /// 中断/耳机路由恢复已抽到与音源无关的 [AudioRouteGuard]：百度网盘播放
  /// 接完电话、蓝牙重连同样会自动续播（旧实现只认 WebDAV 源）。
  static void noteUserPause() {
    // 用户主动按停：撤销连播出声校验、清掉播放意图，避免 1 秒后校验把
    // 刚按停的下一集又拉起来。
    _advanceAudibleCheckTimer?.cancel();
    _advanceAudibleCheckTimer = null;
    // 用户明确暂停优先于内部 pause 的豁免窗口。
    _advancePauseAt = null;
    _wantPlaying = false;
    AudioRouteGuard.noteUserPause();
    WebDavSleepTimer.noteInteraction();
  }

  /// 用户主动发起播放：恢复「中断结束后可自动续播」的资格。
  static void noteUserPlay() {
    AudioRouteGuard.noteUserPlay();
    WebDavSleepTimer.noteInteraction();
  }

  /// App 启动时调一次（幂等）。
  static void watchInterruptions() {
    AudioRouteGuard.init();
  }

  // ---------------------------------------------------------------- 蓝牙重连

  /// 蓝牙断开重连的「继续听？」询问同样由 [AudioRouteGuard] 统一处理，
  /// 不再是 WebDAV 专属。
  static void watchBtResume() {
    AudioRouteGuard.init();
  }

  /// 生产退订入口：App 热重启/上层显式卸载时调用。
  static void disposeBtWatch() {
    AudioRouteGuard.dispose();
  }

  /// 全局 playerStateStream 的 WebDAV 分支：暂停即落盘，恢复播放时按需要回退。
  /// 播放历史和收听时长：不是 WebDAV 的内容也要过一遍（在里面把计时结束掉）。
  static void trackState(PlayerState state) {
    // 播放器在载入/缓冲：后台缓存/预取让路，先把首帧声音放出来。所有音源
    // （WebDAV/百度/本地）共用同一个播放器，这里不按来源过滤。
    PlaybackIoGate.setAwaitingPlayback(
      state.processingState == ProcessingState.loading ||
          state.processingState == ProcessingState.buffering,
    );
    WebDavListenLog.onPlayerState(state.playing, currentItem);
    if (!isCurrentSource) return;
    // 用户手动恢复/任何方式重新出声：不再需要「网络恢复自动续播」。
    if (state.playing) {
      _resumeAfterNetworkGiveUp = false;
      _resumeAfterNetworkDeadline = null;
      _resumeRetryTimer?.cancel();
      _resumeRetryTimer = null;
      _resumeRetryTries = 0;
    }
    if (state.processingState == ProcessingState.completed) {
      // 睡眠定时「章节结束」模式：这一集播完就该停（一集一个文件、没有内嵌
      // 章节的书，章末=集末）。不能先 seek 切到下一集再靠 currentIndex 事件
      // 去暂停——advance 末尾的 startPlayback 可能落在 pause 之后，把定时刚
      // 停下的播放又拉起来（通宵播放）。百度 trackState 已有同款守卫。
      if (WebDavSleepTimer.chapterEndArmed.value) {
        _persistOnCompleted();
        unawaited(WebDavSleepTimer.notifyEpisodeCompleted());
        return;
      }
      // just_audio 播完时 playing 仍为 true：completed 必须放在 playing 分支之前，
      // 否则永远进不来，平台在 initialIndex>0 / 部分队列上不自动连播时就停在原地。
      // 不是最后一集就主动 seekToNext 兜底；最后一集 hasNext=false，不抢。
      // 没缓存随机起播时平台可能没算出 hasNext，但 WebDAV 自己的队列下标知道
      // 下一集，所以 canAdvance 要把 [_files]+当前集下标也算进去。
      // ❗先清「想要在播」的标记再安排连播：_advanceAfterCompleted 一进来就会
      // 同步把它置回 true（它在第一个 await 之前就设好）。若放在下面连播之后，
      // 会把刚置上的 true 又抹回 false——随后连播失败走 _recoverNow 时
      // wasPlaying=false，恢复出来的下一集就停在暂停态不自动出声。
      _wantPlaying = false;
      _pausedAt = null;
      _pausedItemId = null;
      final currentIndex = _currentQueueIndex();
      final queueHasNext = currentIndex >= 0 && currentIndex + 1 < _files.length;
      final canAdvance = (player.hasNext || queueHasNext) && player.loopMode != LoopMode.one;
      // 列表循环播到末集且平台停在 completed（没自己回绕）时，主动回到第 1 集；
      // 与 PlaybackPolicy.nextIndexAfterComplete（百度用）口径一致。
      final loopAllWrap = !canAdvance &&
          player.loopMode == LoopMode.all &&
          currentIndex >= 0 &&
          (player.sequence.length > 1 || _files.length > 1);
      if (canAdvance && !_advancingAfterCompleted) {
        if (_loading) {
          // 载入/升级正好在跑：先记下「这集播完了」，载入结束再补切集。
          _pendingAdvanceIndex = currentIndex;
          _pendingAdvanceBookPath = _currentExtras()['webdavBookPath'] as String? ?? _loadedBookPath;
        } else {
          unawaited(_advanceAfterCompleted());
        }
      } else if (loopAllWrap && !_advancingAfterCompleted && !_loading) {
        unawaited(_advanceAfterCompleted(wrapToFirst: true));
      }
      // 服务器故障降级到缓存后，connectivity 一直没变就不会触发升级——
      // 借每集播完的时机检查一次：在线且 partial → 升级回完整队列。
      // 能自动切下一集时不能立刻重载：_upgradePartial 会按“当前集”重载并把
      // 刚起播的下一集掐掉；等下一集播起来后再在后台换队列。
      if (_partial && _files.isNotEmpty && player.loopMode != LoopMode.one) {
        if (canAdvance) {
          if (!WebDavNetwork.isOffline) {
            _schedulePartialUpgrade(delay: const Duration(seconds: 5));
          }
        } else {
          // 先把后来才缓存好的集从磁盘补进 partial 队列（不需要服务器）；
          // 补不进去且在线时，再尝试换成完整清单。
          if (_loading) {
            // partial 队列的载入/升级正在跑：等它结束后再补切集。
            _pendingPartialAdvanceIndex = currentIndex;
            _pendingPartialAdvanceBookPath = _currentExtras()['webdavBookPath'] as String? ?? _loadedBookPath;
          } else {
            unawaited(_extendPartialFromCache(advanceAfterCompleted: true).then((extended) {
              // 另一个补队列正在进行时它返回 false（重入保护），它的 .then 会
              // 负责失败后的升级；这里不能抢着再开一个 upgrade 任务。
              if (!extended && !_extendingPartial && _partial && !_loading && !WebDavNetwork.isOffline) {
                unawaited(_upgradePartial(advanceAfterCompleted: true));
              }
            }));
          }
        }
      }
      _persistOnCompleted();
      return;
    }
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
      // 连播推进途中的 pause 是内部动作（先 pause 清 completed 残留的
      // playing=true，再 seek+play 破 just_audio 短路），不是用户暂停：
      // 绝不能把 _wantPlaying 抹掉，也不能记 _pausedAt / 覆盖 _lastGood，
      // 否则锁屏下切到下一集后一旦 play 未立刻生效、走 _recoverNow 时会按
      // autoPlay=false 恢复出「切过去了却停在暂停态」的下一集。
      // 内部 pause 的状态事件可能晚到（锁屏/原生异步），用 _advancePauseAt
      // 留一个短窗口，避免 _advancingAfterCompleted 已清后才到达的事件穿透。
      final internalAdvancePause = _advancePauseAt != null &&
          DateTime.now().difference(_advancePauseAt!) < const Duration(seconds: 10);
      if (!_advancingAfterCompleted && _advanceAudibleCheckTimer == null && !internalAdvancePause) {
        _wantPlaying = false;
        if (_dirty) {
          _persist(_currentExtras(), player.position.inMilliseconds / 1000.0, DateTime.now());
        }
        _lastGood = (index: _asInt(_currentExtras()['webdavFileIndex']), position: player.position.inMilliseconds / 1000.0);
        _pausedAt ??= DateTime.now();
        _pausedItemId = currentItem?.id;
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
}