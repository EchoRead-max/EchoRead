import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_audio_health.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_cover_sync.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_change_notice_bar.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_episode_order.dart';
import 'package:echoread/business/webdav/webdav_file_sheet.dart';
import 'package:echoread/business/webdav/webdav_match_sheet.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_vector_cover.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/widgets/animated_play_button.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// WebDAV 书详情页：封面、简介、章节列表、继续/从头播放、缓存全书、刮削元数据。
///
/// 多碟、上下册的书（音频放在子文件夹里）在这里连成一张列表，按文件夹分段显示，
/// 播放时从头连着听到尾，顺序和文件夹名字的先后一致。
///
/// 整本书只有一个 M4B / MP3、章节写在文件里面的，章节目录替掉文件列表：点一章
/// 直接跳过去，正在播的那一章高亮、显示章内进度。文件多的书不逐个翻章节，
/// 长按某一集才看它里面的。
///
/// 播放复用全局 [player]。播放中会变的东西（当前集、时间、进度、缓存数）各挂在
/// 一个 ValueNotifier 上，只重绘对应的小块——章节多的书整页跟着进度流重建会明显卡。
class WebDavBookDetailPage extends StatefulWidget {
  const WebDavBookDetailPage({
    super.key,
    required this.config,
    required this.bookPath,
    required this.bookName,
  });

  final WebDavConfig config;

  /// 规范路径（已解码、以 / 开头、不带末尾斜杠）。
  final String bookPath;
  final String bookName;

  /// 整本缓存被禁止的原因（i18n key）；null 表示可以提交。
  ///
  /// 离线兜底列表/截断列表都不是权威完整目录：在它们上面提交整本缓存会把
  /// 缺角清单写成整本。UI 和下载层双重守卫。
  @visibleForTesting
  static String? cacheWholeBookBlocked({required bool offline, required bool truncated}) {
    if (offline) return 'webdav.cache_needs_online';
    if (truncated) return 'webdav.folders_truncated';
    return null;
  }

  /// 测试用：换掉「开播」这一步，只记从哪一集的哪个位置开始播。
  @visibleForTesting
  static Future<bool> Function(int? fromIndex, double position)? playOverrideForTesting;

  @override
  State<WebDavBookDetailPage> createState() => _WebDavBookDetailPageState();
}

class _WebDavBookDetailPageState extends State<WebDavBookDetailPage> {
  /// 这份配置对应的书库隔离键：缓存读写都按它定位，双服务器同路径互不串扰。
  String get _scopeKey => WebDavApi(widget.config).scopeKey;

  /// 这本书的完整身份：书库 + 路径。所有「这是不是当前播放的书」都必须用它。
  BookIdentity get _identity => BookIdentity(scopeKey: _scopeKey, bookPath: widget.bookPath);

  bool _isSameIdentity(BookIdentity other, {String? currentScopeKey}) =>
      other.matches(_identity, currentScopeKey: currentScopeKey ?? _scopeKey);

  /// 整本书的播放列表（多文件夹的书已经按顺序连起来）。
  List<WebDavEntry> _audioFiles = const [];

  /// 列表里的每一行：文件夹标题（[index] < 0）或一个文件。
  List<({String title, int index})> _rows = const [];
  List<WebDavEntry> _subfolders = const [];
  bool _loading = true;

  /// 断网兜底：只拿到了已缓存的那部分文件。
  bool _offline = false;

  /// 子文件夹太多，没有全部展开。
  bool _truncated = false;
  String? _error;
  WebDavMeta? _meta;
  bool _descExpanded = false;
  int _cacheDone = 0;
  int _cacheTotal = 0;

  final ValueNotifier<WebDavProgress?> _progress = ValueNotifier<WebDavProgress?>(null);

  /// 正在播的文件（相对书目录的路径）。按下标认不行：离线时播放器里只有一部分文件，
  /// 下标和这里的完整列表对不上。
  final ValueNotifier<String> _playingKey = ValueNotifier<String>('');
  final ValueNotifier<PlayButtonState> _playState = ValueNotifier<PlayButtonState>(PlayButtonState.none);
  final ValueNotifier<String> _playingTime = ValueNotifier<String>('');

  /// 进度所在的文件内位置（秒）：这本书在播就是实时位置，没在播是上次保存的进度。
  /// 内嵌章节的章内进度跟着它走。
  final ValueNotifier<double> _playPosition = ValueNotifier<double>(0);

  /// 正在播的位置落在内嵌章节的第几章；当前文件没有内嵌章节时是 -1。
  final ValueNotifier<int> _chapterIndex = ValueNotifier<int>(-1);

  /// 内嵌章节：文件相对书目录的路径 → 章节表。只装读出过章节的文件。
  final Map<String, List<WebDavChapter>> _chapters = {};

  /// 试过读内嵌章节的文件（没有章节的也在里面），不为同一个文件读两次。
  final Set<String> _chaptersTried = {};
  int _chapterGeneration = 0;

  /// 集号体检（缺集 / 重号 / 乱序）。文件名里认不出集号的书，它什么都不报。
  EpisodeOrder? _episodeOrder;

  /// 本书开了「按集号重排」：列表按集号排，条变成主色信息条（点开可关掉）。
  bool _episodeSorted = false;

  /// 服务器上的更新（比上回多了一集、换了文件）：列表上方挂一条提示。
  WebDavChangeNotice? _changeNotice;

  /// 新出现的那几集在 [_audioFiles] 里的下标（按播放顺序），第一个就是「新一集」。
  List<int> _newIndices = const [];

  /// 等重列完清单再挂出来的更新。
  WebDavChangeNotice? _pendingChange;

  /// 音频体检：清单上直接看出来的（0 字节）+ 手动「检查一遍」查出来的。
  List<WebDavAudioIssue> _healthIssues = const [];
  bool _healthScanning = false;
  int _healthDone = 0;
  int _healthTotal = 0;
  bool _healthTruncated = false;
  bool _healthServerIgnoredRange = false;
  int _healthGeneration = 0;

  final ValueNotifier<bool> _downloading = ValueNotifier<bool>(false);

  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<PlayPositionEvent>? _positionSub;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  int _loadGeneration = 0;

  /// 缓存统计代次：下载事件会连续触发，旧统计晚回来不能盖掉新结果。
  int _cacheCountGeneration = 0;

  /// 元数据保存的代次：简介是异步补的，晚到的旧书简介不能盖到新选择上。
  int _metaApplyGeneration = 0;
  DateTime _lastProgressRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _playState.value = playStatus;
    _downloading.value = WebDavCacheManager.isDownloading(widget.bookPath, scopeKey: _scopeKey);
    _syncPlayingIndex();
    _statusSub = eventBus.on<PlayStatusEvent>().listen((event) {
      _playState.value = event.state;
      // 播放器里载入的可能已经是别的书了。
      _syncPlayingIndex();
    });
    _positionSub = eventBus.on<PlayPositionEvent>().listen((event) {
      if (event.playItemLibraryID != WebDavPlayback.sourceType) return;
      final extras = event.mediaItem?.extras;
      final eventScope = extras?['webdavScopeKey'] as String? ?? '';
      final eventIdentity = BookIdentity(
        scopeKey: eventScope,
        bookPath: event.playItemID ?? extras?['webdavBookPath'] as String? ?? '',
      );
      if (!_isSameIdentity(eventIdentity)) {
        // 别的书在播：这里退回按保存的进度显示。
        _syncChapter();
        return;
      }
      _playingKey.value =
          extras?['webdavFilePath'] as String? ?? extras?['webdavFileName'] as String? ?? '';
      _playingTime.value =
          '${AppUi.formatSeconds(event.currentSyncDuration ?? 0)} / ${AppUi.formatSeconds(player.duration?.inMilliseconds.toDouble() ?? 0)}';
      _syncChapter(position: event.currentSyncDuration);
      // 头部的「已听到」不用跟着进度流走，每 5 秒对齐一次落盘的进度即可。
      final now = DateTime.now();
      if (now.difference(_lastProgressRefresh).inSeconds >= 5) {
        _lastProgressRefresh = now;
        _reloadProgress();
      }
    });
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (!mounted) return;
      // 缓存事件带 scope：另一台服务器同路径书的下载进度不能点亮这本书。
      if (event.bookPath != widget.bookPath) return;
      if (event.scopeKey.isNotEmpty && event.scopeKey != _scopeKey) return;
      if (event.finished) {
        _downloading.value = WebDavCacheManager.isDownloading(widget.bookPath, scopeKey: _scopeKey);
        unawaited(_refreshCacheCount());
      } else {
        _downloading.value = true;
        setState(() {
          _cacheDone = event.done;
          _cacheTotal = event.total;
        });
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _positionSub?.cancel();
    _cacheSub?.cancel();
    _progress.dispose();
    _playingKey.dispose();
    _playState.dispose();
    _playingTime.dispose();
    _playPosition.dispose();
    _chapterIndex.dispose();
    _downloading.dispose();
    super.dispose();
  }

  bool get _isThisBookLoaded => WebDavPlayback.isPlaying(_identity);

  /// 用户给这本书设的标签（书架长按「设标签」写入）。每次 build 现读：
  /// 标签只能从书架侧改，进详情页时一定是最新的。
  List<String> get _tags => WebDavStore.tagsOf(widget.bookPath);

  void _syncPlayingIndex() {
    final now = WebDavPlayback.nowPlaying();
    _playingKey.value =
        now == null || !_isSameIdentity(now.identity) ? '' : now.filePath;
    _syncChapter();
  }

  void _reloadProgress() {
    _progress.value = WebDavStore.loadProgress(widget.bookPath, scopeKey: _scopeKey);
    _syncChapter();
  }

  // ---------------------------------------------------------------- 加载

  Future<void> _load({bool force = false}) async {
    final generation = ++_loadGeneration;
    // 还在飞的章节读取作废（重新列目录后文件清单可能变了）。
    _chapterGeneration++;
    if (force) {
      // 服务器上的文件可能换过内容：旧章节列表（按相对路径缓存）不能继续用。
      _chapters.clear();
      _chaptersTried.clear();
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final playlist = await WebDavPlayback.listBookPlaylist(widget.config, widget.bookPath, force: force);
      if (!mounted || generation != _loadGeneration) return;
      final top = await WebDavDirCache.list(WebDavApi(widget.config), widget.bookPath);
      if (!mounted || generation != _loadGeneration) return;
      final cover = WebDavPlayback.pickCoverEntry(top);
      if (cover != null) WebDavStore.saveCoverHref(widget.bookPath, cover.hrefPath, scopeKey: _scopeKey);
      final subfolders = top.where((entry) => entry.isCollection).toList(growable: false);
      final sortOn = WebDavPrefs.episodeSortOf(widget.bookPath, scopeKey: _scopeKey);
      final sorted = sortOn ? resortFilesByEpisode(playlist.files, playlist.groups) : playlist.files;
      setState(() {
        _episodeSorted = sortOn;
        _audioFiles = sorted;
        _episodeOrder = analyzeEpisodes(sorted, widget.bookPath);
        _healthIssues = WebDavAudioHealth.zeroByteOf(sorted);
        _healthTruncated = false;
        _healthServerIgnoredRange = false;
        _rows = _buildRows(playlist.groups);
        _truncated = !playlist.complete;
        _subfolders = subfolders;
        _meta = WebDavMetadata.display(widget.bookPath, widget.bookName);
        _cacheTotal = playlist.files.length;
        _offline = false;
        _loading = false;
        // 目录里全是 iOS 播不了的格式（ogg 等）和「里面没有音频」是两回事，分开提示。
            _error = playlist.isEmpty && subfolders.isEmpty
            ? (top.any(WebDavPlayback.isAudioEntry) ? 'webdav.unsupported_audio'.tr() : 'webdav.no_audio'.tr())
            : null;
      });
      _reloadProgress();
      _applyPendingChange();
      await _refreshCacheCount();
      // 章节和刮削都要走网络，都不耽误书先出来。
      unawaited(_loadChapters(hasDirCover: cover != null));
      unawaited(_autoMatch());
      // 服务器上是不是添了新的一集：只问目录的标识，没变就不列。
      unawaited(_watchServerChanges(generation, top: top, files: playlist.files, force: force));
    } catch (e) {
      // 列不出目录（多半是断网）：退回本地已缓存的文件，能听多少听多少。
      final offlineEntries = await WebDavCacheManager.loadCachedEntries(widget.bookPath, scopeKey: _scopeKey);
      if (!mounted || generation != _loadGeneration) return;
      final audio = offlineEntries;
      if (audio.isNotEmpty) {
        final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath, scopeKey: _scopeKey);
        if (!mounted || generation != _loadGeneration) return;
        final sorted = WebDavPrefs.episodeSortOf(widget.bookPath, scopeKey: _scopeKey)
            ? resortFilesByEpisode(audio, null)
            : audio;
        setState(() {
          _episodeSorted = WebDavPrefs.episodeSortOf(widget.bookPath, scopeKey: _scopeKey);
          _audioFiles = sorted;
          _episodeOrder = analyzeEpisodes(sorted, widget.bookPath);
          _healthIssues = WebDavAudioHealth.zeroByteOf(sorted);
          _rows = [for (var i = 0; i < audio.length; i++) (title: '', index: i)];
          _truncated = false;
          _subfolders = const [];
          _cacheDone = summary?.cached ?? audio.length;
          // 清单里记过整本多少集的话，离线时也按它算「缓存到第几个」。
          _cacheTotal = summary?.total ?? audio.length;
          _meta = WebDavMetadata.display(widget.bookPath, widget.bookName);
          _offline = true;
          _loading = false;
        });
        _reloadProgress();
        // 离线：只认缓存里已有的章节目录和缓存过的整份文件。
        unawaited(_loadChapters(hasDirCover: false));
        return;
      }
      final message = e is WebDavException ? e.message : e.toString();
      setState(() {
        // 带上具体路径：个别书源掉了(404)时能一眼看出是哪本书。
        _error = '$message\n${widget.bookPath}';
        _loading = false;
      });
    }
  }

  /// 只有一个分组（音频直接放在书目录里）时不插文件夹标题。
  static List<({String title, int index})> _buildRows(List<WebDavBookGroup> groups) {
    final multi = groups.length > 1 || groups.any((group) => group.title.isNotEmpty);
    final rows = <({String title, int index})>[];
    for (final group in groups) {
      // 根目录直接放的音频没有文件夹名：多碟书里它排在最前，但不该出现空标题行。
      if (multi && group.title.isNotEmpty) rows.add((title: group.title, index: -1));
      for (var i = 0; i < group.count; i++) {
        rows.add((title: '', index: group.startIndex + i));
      }
    }
    return rows;
  }

  Future<void> _refreshCacheCount() async {
    final generation = ++_cacheCountGeneration;
    final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted || generation != _cacheCountGeneration) return;
    setState(() {
      _cacheDone = summary?.cached ?? 0;
      // 清单里记的总数比当前列表大（文件夹视图只缓存了一部分的那类）时以列表为准。
      if (_audioFiles.isNotEmpty) _cacheTotal = math.max(_audioFiles.length, summary?.total ?? 0);
    });
  }

  // ---------------------------------------------------------------- 播放

  Future<bool> _play({
    int? fromIndex,
    bool fromStart = false,
    bool resume = false,
    double position = 0,
  }) async {
    final override = WebDavBookDetailPage.playOverrideForTesting;
    if (override != null) return override(fromIndex, position);
    final files = _audioFiles;
    if (files.isEmpty) return false;
    final index = fromIndex ?? 0;
    final now = WebDavPlayback.nowPlaying();
    // 同一本书、同一份清单已经在播放器里：直接跳到那一集。重新载入会黑一下，还丢掉已缓冲的数据。
    // 出错后的队列是空的（空闲态），seek 不起作用，要走下面重新载入。
    if (fromIndex != null &&
        now != null &&
        _isSameIdentity(now.identity) &&
        WebDavPlayback.canReuseQueue(widget.bookPath, files) &&
        player.processingState != ProcessingState.idle) {
      // seekTo 在队列失效时会内部重载：失败不能静默，否则用户点了某一集
      // 既没跳过去也没提示。
      final seeked = await WebDavPlayback.seekTo(index, position: position);
      if (!seeked) {
        if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
        return false;
      }
      // completed 时 playing 是残留 true：直接 play() 会被 just_audio 短路。
      await PlayerUtils.ensureAudibleAfterSkip();
      // seekTo 可能内部重载（网络耗时），期间页面可能已退出。
      if (mounted) _syncPlayingIndex();
      return true;
    }
    if (!_offline && !await _confirmCellularForPlayback() || !mounted) return false;
    // 截断的书（子文件夹太多没全展开）照常可播，但先明确提示列表不完整。
    if (_truncated) ToastUtils.showError(context, 'webdav.folders_truncated'.tr());
    final result = await WebDavPlayback.play(
      config: widget.config,
      bookPath: widget.bookPath,
      bookName: widget.bookName,
      audioFiles: files,
      startIndex: index,
      seekSeconds: position,
      autoPlay: true,
      resume: resume && fromIndex == null && !fromStart,
      // 部分列表的两种来源：离线兜底子集、目录截断——都不能当完整书，
      // 否则自动缓存/听完判定会失真。
      partialList: _offline || _truncated,
    );
    if (!mounted) return result == WebDavPlayResult.ok;
    if (result == WebDavPlayResult.failed) {
      ToastUtils.showError(context, 'errors.play_failed'.tr());
      return false;
    }
    _syncPlayingIndex();
    _reloadProgress();
    return result == WebDavPlayResult.ok;
  }

  /// 移动网络下、这本书还有没缓存的集：播放之前问一句。
  Future<bool> _confirmCellularForPlayback() async {
    final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted) return false;
    final uncached = summary == null ? _audioFiles.length : math.max(0, _audioFiles.length - summary.cached);
    return confirmCellularPlayback(context, uncached: uncached);
  }

  /// 点某一集：开播后直接进播放界面（原来的多一屏点击是多余的）。
  Future<void> _playEpisode(int index) async {
    final ok = await _play(fromIndex: index);
    if (!ok || !mounted) return;
    await _openPlayer();
  }

  Future<void> _onMainAction() async {
    final state = _playState.value;
    if (state == PlayButtonState.loading) return;
    final finished = WebDavStore.loadProgress(widget.bookPath, scopeKey: _scopeKey)?.isFinished == true;
    var started = false;
    if (_isThisBookLoaded) {
      if (state == PlayButtonState.playing) {
        await _openPlayer();
        return;
      } else if (finished || player.processingState == ProcessingState.completed) {
        // 听完的书点「继续」是从头再来，不能停在末尾不动；
        // 播放器停在末尾（completed）时 play() 也是空操作，同样走重新开始。
        started = await _play(fromStart: true);
      } else {
        PlayerUtils.startPlayback();
        started = true;
      }
    } else {
      started = await _play(resume: true);
    }
    // 点了播放就进播放页，和章节列表的行为保持一致。
    if (started && mounted) await _openPlayer();
  }

  Future<void> _openPlayer() async {
    await Get.to<void>(() => const Player());
    if (!mounted) return;
    _syncPlayingIndex();
    _reloadProgress();
  }

  (String, IconData) _mainAction(PlayButtonState state, WebDavProgress? progress) {
    if (_isThisBookLoaded) {
      if (progress?.isFinished == true) return ('webdav.replay'.tr(), Icons.replay_rounded);
      if (state == PlayButtonState.playing) return ('webdav.now_playing'.tr(), Icons.graphic_eq_rounded);
      return ('webdav.continue_play'.tr(), Icons.play_arrow_rounded);
    }
    final hasProgress = progress != null &&
        !progress.isFinished &&
        (progress.positionInFile > 1 || progress.fileIndex > 0);
    return hasProgress
        ? ('webdav.continue_play'.tr(), Icons.play_arrow_rounded)
        : ('webdav.play_from_start'.tr(), Icons.play_arrow_rounded);
  }

  Future<void> _resetProgress() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.reset_progress_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
    );
    if (confirmed != true || !mounted) return;
    // 走播放器端的重置：书正在播时把播放器拉回第 1 集 0 秒，只删存储的话
    // 进度流几秒内就会把进度「写回来」；没在播时退化为仅清存储。
    await WebDavPlayback.resetProgress(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted) return;
    _reloadProgress();
    ToastUtils.showSuccess(context, 'webdav.reset_progress_done'.tr());
  }

  // ---------------------------------------------------------------- 缓存

  /// 指定区间内的字节数；服务器没报大小时返回 null。
  int? _bytesBetween(List<WebDavEntry> files, int start, int end) {
    if (end <= start) return null;
    var bytes = 0;
    for (var i = start; i < end; i++) {
      final length = files[i].contentLength;
      if (length == null || length <= 0) return null;
      bytes += length;
    }
    return bytes;
  }

  /// 手动缓存：先问范围（接下来 50/100 集或到最后一集），再从当前/上次
  /// 听到的集往后下；已经听过和已经缓存过的集直接跳过。
  Future<void> _chooseCacheRange() async {
    final limit = await showCacheRangeSheet(context);
    if (limit == null || !mounted) return;
    await _cacheWholeBook(limit: limit == 0 ? null : limit);
  }

  Future<void> _cacheWholeBook({int? limit}) async {
    final files = _audioFiles;
    if (files.isEmpty) return;
    // 离线兜底列表只是已缓存的那几集，不知道整本还有多少；截断列表同样缺角。
    // 都不能在它们上面提交「整本缓存」任务，要求先联网取完整目录。
    final blocked = WebDavBookDetailPage.cacheWholeBookBlocked(offline: _offline, truncated: _truncated);
    if (blocked != null) {
      ToastUtils.showError(context, blocked.tr());
      return;
    }
    final startIndex = WebDavPlayback.cacheStartIndex(widget.config, widget.bookPath, files);
    final end = limit == null ? files.length : math.min(startIndex + limit, files.length);
    // 移动网络下手动缓存：问一句要用多少流量。
    if (!await confirmCellularDownload(context, bytes: _bytesBetween(files, startIndex, end)) || !mounted) return;
    WebDavCacheManager.downloadBook(
      config: widget.config,
      bookPath: widget.bookPath,
      bookName: widget.bookName,
      files: files,
      manual: true,
      priorityStartIndex: startIndex,
      limit: limit,
      // 走到这里说明列表是联网取到的完整目录。
      authoritativeList: true,
    );
    _downloading.value = true;
    if (!mounted) return;
    setState(() => _cacheTotal = files.length);
    ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
  }

  /// 下载中再点一下 = 停止缓存。已经下好的那几集留着，下次接着下。
  Future<void> _cancelCaching() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.cancel_download_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.cancel_download'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    WebDavCacheManager.cancelDownload(widget.bookPath, scopeKey: _scopeKey);
    _downloading.value = false;
    await _refreshCacheCount();
  }

  /// 整本都缓存好了，再点一下 = 清掉这本书的缓存。
  Future<void> _clearCache() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.clear_book_cache_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    if (WebDavPlayback.isPlaying(_identity)) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    final ok = await WebDavCacheManager.deleteBook(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted) return;
    if (ok) {
      ToastUtils.showSuccess(context, 'webdav.deleted'.tr());
    } else {
      ToastUtils.showError(context, 'webdav.delete_failed'.tr());
    }
    _downloading.value = false;
    await _refreshCacheCount();
  }

  /// 正在播放的书清了缓存，之后切到没缓存的集会失败，先说一声。
  Future<void> _showPlayingBookWarning() => showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: Text('webdav.delete_playing_warning'.tr()),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
          ],
        ),
      );

  // ---------------------------------------------------------------- 刮削

  bool get _hasSavedMeta => WebDavMetadata.load(widget.bookPath) != null;

  void _openMatchSheet() {
    unawaited(showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => WebDavMatchSheet(
        bookPath: widget.bookPath,
        bookName: widget.bookName,
        hasSaved: _hasSavedMeta,
        onSaved: _applyMeta,
        onCoverChanged: () {
          // 封面换成了用户选的本地图：刷新一下显示（存储在 BookCover 内部按版本号感知）。
          if (mounted) setState(() {});
        },
        onCleared: () {
          // 清掉后，之前还在飞的简介补写要作废，不能把元数据又「补」回来。
          _metaApplyGeneration++;
          WebDavMetadata.clear(widget.bookPath);
          if (mounted) setState(() => _meta = WebDavMetadata.display(widget.bookPath, widget.bookName));
        },
      ),
    ));
  }

  /// 用户挑好了（或手动填好了、或自动对上了）：先存下来让封面和作者立刻生效，简介另外去取。
  Future<void> _applyMeta(WebDavMeta meta, String? subjectId, {bool quiet = false}) async {
    final generation = ++_metaApplyGeneration;
    WebDavMetadata.save(widget.bookPath, meta);
    if (mounted) setState(() => _meta = meta);
    // 用户在匹配面板主动应用了刮削结果：顺手把封面同步回书目录。
    if (!quiet && meta.coverUrl.isNotEmpty) {
      final coverConfig = WebDavStore.loadConfig();
      if (coverConfig != null) {
        unawaited(WebDavCoverSync.syncFromUrl(
          config: coverConfig,
          bookPath: widget.bookPath,
          coverUrl: meta.coverUrl,
        ));
      }
    }
    if (!quiet && mounted) ToastUtils.showSuccess(context, 'webdav.match_saved'.tr());
    if (subjectId == null || subjectId.isEmpty) return;
    // 简介取不到也不影响封面和作者，静默放弃就行。
    final description = await WebDavMetadata.fetchDescription(subjectId);
    // 等简介期间用户又挑了另一本：这份旧简介直接作废。
    if (description.isEmpty || !mounted || generation != _metaApplyGeneration) return;
    final latest = WebDavMetadata.load(widget.bookPath);
    if (latest == null) return; // 这期间被清掉了
    final updated = latest.copyWith(description: description);
    WebDavMetadata.save(widget.bookPath, updated);
    if (mounted) setState(() => _meta = updated);
  }

  /// 打开书时自动刮一次：还没匹配过的书，按认出来的书名去豆瓣找，书名和作者都对得上的
  /// 那条直接用上（封面、出版年、简介）。书名带着「第一部」这类卷号、整名搜不到的，
  /// 去掉卷号再搜一次；豆瓣没有（多半是有声书才有的名字）就去喜马拉雅找同名专辑，
  /// 只补封面和简介。都对不上就不动，留给用户自己挑，下次打开也不再搜。
  Future<void> _autoMatch() async {
    if (_hasSavedMeta || WebDavMetadata.autoChecked(widget.bookPath)) return;
    // 隐私模式下不把书名自动发给第三方检索（服务端日志会记下查询词）；
    // 用户在匹配面板里手动搜=明确同意，不受此门限制。
    if (WebDavPrefs.privacyMode) return;
    final generation = _loadGeneration;
    final folderMeta = WebDavMetadata.display(widget.bookPath, widget.bookName);
    try {
      final result = await WebDavMetadata.autoMatchAny(widget.bookName);
      if (!mounted || generation != _loadGeneration) return;
      final hit = result.hit;
      if (hit != null) {
        // 这期间用户自己挑过了就以用户的为准。
        if (_hasSavedMeta) return;
        var meta = WebDavMetadata.fromDouban(hit, fallback: folderMeta);
        // 书名写法不一样的（放宽一级才对上：目录叫「第二部」，豆瓣那条是整部书的条目）：
        // 封面、作者、简介用豆瓣的，书名仍叫目录里的名字——不然「第二部」「第三部」
        // 在书架上会变成同一个名字。
        if (!WebDavMetadata.sameTitle(hit.title, folderMeta.title)) meta = meta.copyWith(title: folderMeta.title);
        await _applyMeta(meta, hit.subjectId, quiet: true);
        return;
      }
      final album = result.album;
      // 喜马拉雅命中：换封面补简介（百科词条同时命中时补简介——专辑常缺完整简介）。
      if (album != null) {
        // 这期间用户自己挑过了就以用户的为准。
        if (_hasSavedMeta) return;
        var meta = await WebDavMetadata.fromXimalaya(album, fallback: folderMeta);
        final baike = result.baike;
        // 百科词条：专辑缺完整简介/封面时用词条补。
        if (baike != null) {
          if (meta.description.trim().isEmpty && baike.abstract.isNotEmpty) {
            meta = meta.copyWith(description: baike.abstract);
          }
          if (meta.coverUrl.trim().isEmpty && baike.photoUrl.isNotEmpty) {
            meta = meta.copyWith(coverUrl: baike.photoUrl);
          }
        }
        if (!mounted || generation != _loadGeneration || _hasSavedMeta) return;
        WebDavMetadata.save(widget.bookPath, meta);
        setState(() => _meta = meta);
        return;
      }
      // 苹果播客命中（有声书常以播客上架）：封面/简介/作者。
      final podcast = result.podcast;
      if (podcast != null) {
        if (_hasSavedMeta) return;
        final meta = folderMeta.copyWith(
          description: folderMeta.description.trim().isEmpty ? 'Apple 播客：${podcast.title}' : folderMeta.description,
          coverUrl: podcast.bigArtworkUrl,
        );
        if (!mounted || generation != _loadGeneration || _hasSavedMeta) return;
        WebDavMetadata.save(widget.bookPath, meta);
        setState(() => _meta = meta);
        return;
      }
      // 全部源都没命中：矢量书封兜底（本地生成，无网络，用户可自定义覆盖）。
      if (!result.failed) {
        WebDavMetadata.markAutoChecked(widget.bookPath);
        await _applyVectorCover();
      }
      return;
    } catch (_) {
      // 兜底：断网、解析异常等。不记 autoChecked，下次打开再试。
    }
  }

  /// 全链未命中时的矢量书封兜底：按书名生成一张本地封面（标记为自动矢量图）。
  ///
  /// 书目录里本来就有封面图（cover.jpg / 内嵌封面）或用户已自选封面时不生成：
  /// 自动矢量图只是美化的占位，绝不能把服务器上真正的封面或用户自选封面盖掉。
  Future<void> _applyVectorCover() async {
    try {
      if (_hasSavedMeta) return;
      // 用户自己挑过封面（非自动矢量图）绝不覆盖。
      final userCustom = await WebDavStore.loadCustomCover(widget.bookPath, scopeKey: _scopeKey);
      if (userCustom != null &&
          !WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey)) {
        return;
      }
      if (_hasSavedMeta || !mounted) return;
      // 先再核一遍书目录有没有封面文件：之前缓存的 noCover 可能是旧的或格式没认出来。
      try {
        final top = await WebDavDirCache.list(WebDavApi(widget.config), widget.bookPath);
        if (!mounted) return;
        final dirCover = WebDavPlayback.pickCoverEntry(top);
        if (dirCover != null) {
          WebDavStore.saveCoverHref(widget.bookPath, dirCover.hrefPath, scopeKey: _scopeKey);
          if (mounted) setState(() {});
          return;
        }
      } catch (_) {
        // 列目录失败不挡兜底；下面还有 coverHref 检查。
      }
      final href = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
      if (href != null && href.isNotEmpty && href != WebDavStore.noCover) return;
      final file = await WebDavVectorCover.generate(widget.bookName);
      if (file == null) return;
      try {
        // 生成期间用户可能已经自己挑了封面/元数据：以用户的为准。
        if (_hasSavedMeta || !mounted) return;
        if (WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey) == false) {
          final latestCustom = await WebDavStore.loadCustomCover(widget.bookPath, scopeKey: _scopeKey);
          if (latestCustom != null) return;
        }
        final latestHref = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
        if (latestHref != null && latestHref.isNotEmpty && latestHref != WebDavStore.noCover) return;
        await WebDavStore.saveCustomCover(
          widget.bookPath,
          file.path,
          scopeKey: _scopeKey,
          autoGenerated: true,
        );
        if (mounted) setState(() {});
      } finally {
        // 生成器建的是临时目录：saveCustomCover 已复制走，原件要清掉。
        try {
          await file.parent.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final ready = !_loading && _error == null;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(_displayTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'webdav.match_title'.tr(),
            onPressed: ready ? _openMatchSheet : null,
            icon: const Icon(Icons.auto_awesome_outlined),
          ),
          PopupMenuButton<String>(
            tooltip: 'webdav.more'.tr(),
            onSelected: (value) {
              if (value == 'reset_progress') _resetProgress();
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'reset_progress',
                child: Row(
                  children: [
                    const Icon(Icons.restart_alt_rounded, size: 20),
                    const SizedBox(width: 10),
                    Text('webdav.reset_progress'.tr()),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: _buildBody(context),
      bottomNavigationBar: ready && _audioFiles.isNotEmpty ? _buildBottomBar(context) : null,
    );
  }

  String get _displayTitle {
    final title = _meta?.title ?? '';
    return title.isNotEmpty ? title : widget.bookName;
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) return const Center(child: AppLoadingIndicator());
    final error = _error;
    if (error != null) {
      return AppStateView(
        icon: Icons.folder_off_outlined,
        message: error,
        actionLabel: 'webdav.retry'.tr(),
        onAction: () => _load(force: true),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(force: true),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_offline) _buildOfflineBanner(context),
                _buildHeader(context),
              ],
            ),
          ),
          if (_audioFiles.isNotEmpty) ..._buildChapterSlivers(context),
          if (_audioFiles.isEmpty && _subfolders.isNotEmpty) ..._buildSubfolderSlivers(context),
          const SliverToBoxAdapter(child: SizedBox(height: 32)),
        ],
      ),
    );
  }

  Widget _buildOfflineBanner(BuildContext context) {
    final color = AppUi.warning(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(AppUi.gutter, 8, AppUi.gutter, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_off_outlined, size: 15, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'webdav.offline_mode'.tr(),
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: color),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final meta = _meta;
    final description = meta?.description ?? '';
    final author = meta?.author ?? '';
    final narrator = meta?.narrator ?? '';
    final year = meta?.year ?? '';
    final genres = meta?.genres ?? const <String>[];
    // 作者、演播各占一行太占地方，写成「作者 · 演播 XXX」。
    final byline = [
      if (author.isNotEmpty) author,
      if (narrator.isNotEmpty) '${'webdav.narrator'.tr()} $narrator',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: SizedBox(
                          // 3:4 封面头图（约 120×160）。
                          width: 120,
                          height: 160,
                          child: BookCover(
                            // 封面地址变了（取到了内嵌封面）要整个重来，它自己只在换书时重载。
                            key: ValueKey<String>('detail_cover_${WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey)}'),
                            bookPath: widget.bookPath,
                            config: widget.config,
                            scopeKey: _scopeKey,
                            metaCoverUrl: meta?.coverUrl ?? '',
                            label: _displayTitle,
                            radius: 16,
                            iconSize: 40,
                            cacheWidth: 360,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _displayTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 20, height: 1.3, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                          ),
                          if (byline.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              byline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              AppChip(
                                _chapterCountLabel(),
                                color: Theme.of(context).colorScheme.primary,
                                icon: Icons.headphones_rounded,
                              ),
                              if (genres.isNotEmpty)
                                if (year.isNotEmpty) AppChip(year, color: AppUi.textSecondary(context)),
                                for (final genre in genres.take(3)) AppChip(genre, color: AppUi.textSecondary(context)),
                            ],
                          ),
                          // 用户自己设的标签（书架长按「设标签」）：有才渲染，主题色 chips。
                          if (_tags.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final tag in _tags)
                                  AppChip(tag, color: Theme.of(context).colorScheme.primary),
                              ],
                            ),
                          ],
                          // 头图不放播放按钮：底部续播栏一直挂着同一个动作，头图这块留给简介。
                          ValueListenableBuilder<WebDavProgress?>(
                            valueListenable: _progress,
                            builder: (context, progress, _) => _buildProgressBlock(context, progress),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (_audioFiles.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(child: _buildCacheButton(context)),
                      const SizedBox(width: 10),
                      OutlinedButton.icon(
                        style: AppUi.secondaryButton(context),
                        onPressed: _audioFiles.isEmpty ? null : _openPlayer,
                        icon: const Icon(Icons.queue_music_rounded, size: 18),
                        label: Text('player.playlist'.tr()),
                      ),
                    ],
                  ),
                ],
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  AppSectionTitle('webdav.description'.tr()),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _descExpanded = !_descExpanded),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          description,
                          maxLines: _descExpanded ? 200 : 4,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13.5, height: 1.6, color: AppUi.textSecondary(context)),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _descExpanded ? 'webdav.desc_collapse'.tr() : 'webdav.desc_expand'.tr(),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProgressBlock(BuildContext context, WebDavProgress? progress) {
    final primary = Theme.of(context).colorScheme.primary;
    final embedded = _bookChapters;
    final total = embedded == null ? 0.0 : _totalDurationOf(embedded);
    if (progress == null || progress.fileCount == 0) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(
          // 整本是一份带章节的音频：没开始听时先把「多少章、多长」报出来。
          total > 0
              ? 'webdav.chapter_total'.tr(namedArgs: {'n': '${embedded!.length}', 't': AppUi.formatSeconds(total)})
              : 'webdav.not_started'.tr(),
          style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
        ),
      );
    }
    // 整本是一份音频：按章节报位置比「1/1 · 03:12:45」有用得多。
    if (embedded != null && embedded.isNotEmpty && !progress.isFinished) {
      return _buildBookProgressBlock(context, progress, embedded);
    }
    final finished = progress.isFinished;
    final index = _displayIndex(progress);
    final line = finished
        ? 'webdav.finished'.tr()
        : '${'webdav.listening_progress'.tr()} ${index + 1}/${progress.fileCount} · ${AppUi.formatSeconds(progress.positionInFile)}';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: finished ? 1 : progress.fraction,
              minHeight: 6,
              color: primary,
              backgroundColor: AppUi.seekTrack(context),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            line,
            maxLines: 2,
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: finished ? AppUi.success(context) : primary),
          ),
        ],
      ),
    );
  }

  /// 进度里的下标是当时那个播放列表的；离线只拿到部分文件时可能越界。
  int _displayIndex(WebDavProgress progress) {
    final index = progress.fileIndex;
    if (index < 0) return 0;
    return index >= progress.fileCount ? progress.fileCount - 1 : index;
  }

  Widget _buildCacheButton(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: _downloading,
      builder: (context, downloading, _) {
        final fullyCached = !downloading && _cacheTotal > 0 && _cacheDone >= _cacheTotal;
        final String label;
        final String tooltip;
        if (fullyCached) {
          label = 'webdav.cache_done'.tr();
          tooltip = 'webdav.action_clear_cache'.tr();
        } else if (downloading) {
          label = '${'webdav.downloading'.tr()} $_cacheDone/$_cacheTotal';
          tooltip = 'webdav.cancel_download'.tr();
        } else {
          label = _cacheDone > 0
              ? '${'webdav.cache_options'.tr()} $_cacheDone/$_cacheTotal'
              : 'webdav.cache_options'.tr();
          tooltip = 'webdav.cache_options'.tr();
        }
        final color = fullyCached
            ? AppUi.success(context)
            : downloading
                ? AppUi.warning(context)
                : Theme.of(context).colorScheme.primary;
        // 离线兜底时文件列表不全，没法缓存；其余状态下按一下分别对应 开始 / 取消 / 清除。
        final VoidCallback? onPressed = _offline
            ? null
            : fullyCached
                ? _clearCache
                : downloading
                    ? _cancelCaching
                    : _chooseCacheRange;
        return Tooltip(
          message: tooltip,
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: color,
              side: BorderSide(color: color.withValues(alpha: 0.45)),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onPressed: onPressed,
            icon: downloading
                ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                : Icon(fullyCached ? Icons.check_circle_rounded : Icons.download_rounded, size: 18),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        );
      },
    );
  }

  List<Widget> _buildChapterSlivers(BuildContext context) {
    final embedded = _bookChapters;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 8),
          child: AppSectionTitle(
            'webdav.chapter_list'.tr(),
            trailing: '${embedded?.length ?? _audioFiles.length}',
          ),
        ),
      ),
      if (embedded != null)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 4),
            child: _buildEmbeddedFileHeader(context, _audioFiles.first),
          ),
        ),
      if (embedded == null && (_episodeOrder?.hasAnomaly == true || _episodeSorted))
        SliverToBoxAdapter(child: _buildEpisodeWarning(context)),
      if (_healthIssues.isNotEmpty || _healthScanning)
        SliverToBoxAdapter(child: _buildHealthWarning(context)),
      if (_changeNotice != null)
        SliverToBoxAdapter(child: _buildChangeNotice(context)),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        sliver: SliverList.builder(
          itemCount: embedded?.length ?? _rows.length,
          itemBuilder: (context, index) {
            if (embedded != null) return _buildEmbeddedChapterRow(context, embedded, index);
            final row = _rows[index];
            return row.index < 0 ? _buildGroupHeader(context, row.title) : _buildChapterRow(context, row.index);
          },
        ),
      ),
      if (_truncated)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 0),
            child: Text(
              'webdav.folders_truncated'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: AppUi.textSecondary(context)),
            ),
          ),
        ),
    ];
  }

  /// 子文件夹的标题行（多碟、上下册的书才有）。
  Widget _buildGroupHeader(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 16, 10, 6),
      child: Row(
        children: [
          Icon(Icons.folder_rounded, size: 17, color: AppUi.textSecondary(context)),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: AppUi.textSecondary(context)),
            ),
          ),
        ],
      ),
    );
  }

  /// 这个「书」其实是个分类：里面没有音频，只有下一层的文件夹。直接列出来让用户点进去，
  /// 不用退回去翻文件夹视图。
  List<Widget> _buildSubfolderSlivers(BuildContext context) {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 10),
          child: AppSectionTitle('webdav.subfolders'.tr(), trailing: '${_subfolders.length}'),
        ),
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
          child: AppCard(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              children: [
                for (final sub in _subfolders)
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => WebDavBookDetailPage(
                        config: widget.config,
                        bookPath: sub.hrefPath,
                        bookName: sub.name,
                      ),
                    )),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      child: Row(
                        children: [
                          AppIconBox(icon: Icons.folder_rounded, color: AppUi.folderAccent(context)),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              sub.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: AppUi.textPrimary(context)),
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ];
  }

  // ---------------------------------------------------------------- 更新提示

  /// 服务器上的更新：先看后台有没有查到过（书架横幅那条），再自己增量查一次。
  /// 查出变化时监控已经把新清单放进目录缓存，重列一遍列表就是新的。
  Future<void> _watchServerChanges(
    int generation, {
    required List<WebDavEntry> top,
    required List<WebDavEntry> files,
    required bool force,
  }) async {
    final monitor = WebDavChangeMonitor.instance;
    final seen = monitor.takeNotice(widget.config, widget.bookPath);
    if (seen != null && mounted) _showChangeNotice(seen);
    await monitor.observeBook(widget.config, widget.bookPath, top: top, files: files);
    if (!mounted || generation != _loadGeneration) return;
    final change = await monitor.checkBook(widget.config, widget.bookPath, minGap: force ? Duration.zero : null);
    if (!mounted || generation != _loadGeneration || change == null || !change.hasChanges) return;
    final notice = monitor.takeNotice(widget.config, widget.bookPath);
    if (notice == null) return;
    setState(() => _pendingChange = notice);
    await _load();
  }

  /// 把等着的更新挂出来：新出现的集在重列后的清单里找得到才给「从新一集听」。
  void _applyPendingChange() {
    final notice = _pendingChange;
    if (notice == null) return;
    _pendingChange = null;
    _showChangeNotice(notice);
  }

  void _showChangeNotice(WebDavChangeNotice notice) {
    final wanted = notice.added.toSet();
    final indices = <int>[
      for (var i = 0; i < _audioFiles.length; i++)
        if (wanted.contains(_audioFiles[i].hrefPath)) i,
    ];
    setState(() {
      _changeNotice = notice;
      _newIndices = indices;
    });
  }

  Widget _buildChangeNotice(BuildContext context) {
    final first = _newIndices.isEmpty ? null : _newIndices.first;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: WebDavChangeNoticeBar(
        notice: _changeNotice!,
        showTitle: false,
        actionLabel: first == null ? null : 'webdav.change_play_new',
        onAction: first == null ? null : () => _play(fromIndex: first),
        onDismiss: () => setState(() {
          _changeNotice = null;
          _newIndices = const [];
        }),
      ),
    );
  }

  // ---------------------------------------------------------------- 音频体检

  /// 「检查一遍」：读每个文件的开头认一认是不是音频。逐个发请求，不并发打
  /// 服务器；最多查前 100 个。离线时不查。
  Future<void> _startHealthScan({bool deep = false}) async {
    if (_healthScanning) return;
    // 决策点先刷新一次电量/热状态：详情页可能开了很久，init 时的值早过时了。
    WebDavEnergySaver.ensureFresh();
    if (WebDavEnergySaver.blocking) {
      ToastUtils.showInfo(context, 'webdav.energy_low_power'.tr());
      return;
    }
    if (WebDavNetwork.isOffline) {
      ToastUtils.showInfo(context, 'webdav.health_offline'.tr());
      return;
    }
    final generation = ++_healthGeneration;
    final files = _audioFiles;
    setState(() {
      _healthScanning = true;
      _healthDone = 0;
      _healthTotal = files.length;
    });
    final report = await WebDavAudioHealth.scan(
      WebDavApi(widget.config),
      files,
      onProgress: (done, total) {
        if (!mounted || generation != _healthGeneration) return;
        setState(() {
          _healthDone = done;
          _healthTotal = total;
        });
      },
      deep: deep,
    );
    if (!mounted || generation != _healthGeneration) return;
    setState(() {
      _healthScanning = false;
      _healthIssues = report.issues;
      _healthTruncated = report.truncated;
      _healthServerIgnoredRange = report.serverIgnoredRange;
    });
    if (report.isEmpty && mounted) ToastUtils.showInfo(context, 'webdav.health_none'.tr());
  }

  Widget _buildHealthWarning(BuildContext context) {
    final color = AppUi.warning(context);
    final radius = BorderRadius.circular(12);
    final title = _healthScanning
        ? 'webdav.health_scanning'.tr(namedArgs: {'done': '$_healthDone', 'total': '$_healthTotal'})
        : 'webdav.health_suspicious'.tr(namedArgs: {'n': '${_healthIssues.length}'});
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: Material(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: radius,
        child: InkWell(
          key: const ValueKey<String>('detail_health_warning'),
          borderRadius: radius,
          onTap: _healthScanning ? null : () => _showHealthIssues(context),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            // 标题一行、按钮一行：文案再长也只会折行，不会把条挤爆。
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _healthScanning
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: color),
                          )
                        : Icon(Icons.bug_report_rounded, size: 18, color: color),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color),
                      ),
                    ),
                    if (!_healthScanning) Icon(Icons.chevron_right_rounded, size: 20, color: color),
                  ],
                ),
                if (!_healthScanning)
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 4,
                    runSpacing: 2,
                    children: [
                      TextButton(
                        key: const ValueKey<String>('detail_health_scan'),
                        onPressed: _startHealthScan,
                        child: Text('webdav.health_scan'.tr()),
                      ),
                      TextButton(
                        key: const ValueKey<String>('detail_health_deep'),
                        onPressed: () => _startHealthScan(deep: true),
                        child: Text('webdav.health_deep'.tr()),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 哪几个文件、什么毛病。
  Future<void> _showHealthIssues(BuildContext context) async {
    final issues = _healthIssues;
    final secondary = AppUi.textSecondary(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.health_suspicious'.tr(namedArgs: {'n': '${issues.length}'}),
            style: const TextStyle(fontSize: 16)),
        contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final issue in issues)
                      Padding(
                        key: ValueKey<String>('detail_health_issue_${issue.hrefPath}'),
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(
                                text: WebDavPlayback.displayName(issue.name),
                                style: TextStyle(
                                    fontSize: 14, fontWeight: FontWeight.w600, color: AppUi.textPrimary(dialogContext)),
                              ),
                              TextSpan(
                                text: ' · ${issue.reasonKey.tr()}',
                                style: TextStyle(fontSize: 13, color: secondary),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (_healthTruncated)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'webdav.health_truncated'.tr(namedArgs: {'n': '${WebDavAudioHealth.maxFilesPerScan}'}),
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
                ),
              ),
            if (_healthServerIgnoredRange)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'webdav.health_no_range'.tr(),
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              'webdav.health_hint'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 集号体检

  /// 行首的号：文件名里认出集号的用集号（缺了一集时，后面的集不会都往前挪一位）；
  /// 文件名本身就只是这个号的，标题里已经有了，行首留空；没认出集号的书按顺序编；
  /// 认出集号的书里偏偏没写集号的那个，写一横。
  String _rowNumber(int index, WebDavEntry file) {
    final order = _episodeOrder;
    final number = order?.numbers[index];
    if (number == null) return order?.numbered == true ? '—' : '${index + 1}';
    return WebDavPlayback.displayName(file.name) == number.text ? '' : number.text;
  }

  /// 缺集 / 重号 / 乱序：列表上方一条提示，点开看是哪几集。只提醒，不改排序。
  Widget _buildEpisodeWarning(BuildContext context) {
    final order = _episodeOrder!;
    final sortedOnly = _episodeSorted;
    final color = sortedOnly ? Theme.of(context).colorScheme.primary : AppUi.warning(context);
    final parts = [
      if (order.missing.isNotEmpty) 'webdav.episode_missing'.tr(namedArgs: {'n': '${order.missing.length}'}),
      if (order.duplicates.isNotEmpty) 'webdav.episode_duplicates'.tr(namedArgs: {'n': '${order.duplicates.length}'}),
      if (order.outOfOrder.isNotEmpty) 'webdav.episode_out_of_order'.tr(namedArgs: {'n': '${order.outOfOrder.length}'}),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: Material(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: const ValueKey<String>('detail_episode_warning'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => _showEpisodeIssues(context, order),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                sortedOnly ? Icon(Icons.swap_vert_rounded, size: 18, color: color) : Icon(Icons.warning_amber_rounded, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    sortedOnly
                        ? 'webdav.episode_sort_applied'.tr()
                        : '${'webdav.episode_anomaly'.tr()} · ${parts.join(' · ')}',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color),
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 20, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 异常详情：缺哪几集、哪几集重号、哪几集排错了位置。
  Future<void> _showEpisodeIssues(BuildContext context, EpisodeOrder order) async {
    final secondary = AppUi.textSecondary(context);
    final sorted = WebDavPrefs.episodeSortOf(widget.bookPath, scopeKey: _scopeKey);
    final rows = <(String, String)>[
      if (order.missing.isNotEmpty)
        ('webdav.episode_missing_list', formatEpisodeNumbers(order.missing)),
      if (order.duplicates.isNotEmpty)
        ('webdav.episode_duplicate_list', formatEpisodeNumbers(order.duplicates)),
      if (order.outOfOrder.isNotEmpty)
        ('webdav.episode_out_of_order_list', formatEpisodeNumbers(order.outOfOrder)),
    ];
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.episode_anomaly'.tr(), style: const TextStyle(fontSize: 16)),
        contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (key, list) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  key.tr(namedArgs: {'list': list}),
                  key: ValueKey<String>('detail_episode_issue_$key'),
                  style: TextStyle(fontSize: 14, height: 1.5, color: AppUi.textPrimary(dialogContext)),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              sorted ? 'webdav.episode_sort_applied'.tr() : 'webdav.episode_anomaly_hint'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey<String>('episode_sort_toggle'),
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              // 写完再刷新：开关落盘是异步的，立刻 _load 会读到旧值。
              await WebDavPrefs.setEpisodeSort(widget.bookPath, !sorted, scopeKey: _scopeKey);
              _load();
            },
            child: Text((sorted ? 'webdav.episode_sort_remove' : 'webdav.episode_sort_apply').tr()),
          ),
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 内嵌章节

  String _keyOf(WebDavEntry file) => file.relPathUnder(widget.bookPath);

  /// 整本书只有一个音频文件、它里面带章节：章节目录替掉文件列表。
  List<WebDavChapter>? get _bookChapters {
    if (_audioFiles.length != 1) return null;
    return _chapters[_keyOf(_audioFiles.first)];
  }

  /// 头图上的小标签：几集，或者（整本一份带章节的音频）几章。
  String _chapterCountLabel() {
    final embedded = _bookChapters;
    return embedded == null
        ? 'webdav.chapter_count'.tr(namedArgs: {'n': '${_audioFiles.length}'})
        : 'webdav.embedded_count'.tr(namedArgs: {'n': '${embedded.length}'});
  }

  /// 多大的单文件才值得主动去翻章节。
  static const int _bigFileBytes = 50 * 1024 * 1024;

  /// 文件多的书一次最多主动读几个文件的章节（其余长按再读）。
  static const int _autoProbeLimit = 8;

  /// 读内嵌章节。只有一个文件的书（整本一个 M4B / MP3）一定读；文件多的书只看
  /// 个头大的（几十 MB 的单文件多半带章节）和正在播的那个，其余长按时现读。
  /// 目录里没有封面图的，顺手看文件里有没有内嵌封面。
  Future<void> _loadChapters({required bool hasDirCover}) async {
    final generation = ++_chapterGeneration;
    // 上次读不了的（断网、超时）这次再试；读出章节了的留着。
    _chaptersTried.removeWhere((key) => !_chapters.containsKey(key));
    final files = _audioFiles;
    if (files.isEmpty) return;
    // 之前取过的内嵌封面（系统缓存清掉后本地那份没了）：再放回去。
    if (!hasDirCover && await _restoreEmbeddedCover() && mounted) setState(() {});
    if (!mounted || generation != _chapterGeneration) return;
    final now = WebDavPlayback.nowPlaying();
    final playingKey = now != null && _isSameIdentity(now.identity)
        ? now.filePath
        : _progress.value?.filePath ?? '';
    var probed = 0;
    for (final file in files) {
      if (probed >= _autoProbeLimit) break;
      final key = _keyOf(file);
      if (_chaptersTried.contains(key)) continue;
      final wanted = files.length == 1 || key == playingKey || (file.contentLength ?? 0) >= _bigFileBytes;
      if (!wanted) continue;
      _chaptersTried.add(key);
      probed++;
      final result = await WebDavChapters.loadFile(
        config: widget.config,
        bookPath: widget.bookPath,
        entry: file,
        allowNetwork: !_offline,
        withCover: !hasDirCover,
      );
      if (!mounted || generation != _chapterGeneration) return;
      // 读不了：这次不再试，下次打开详情页再读。
      if (result == null) continue;
      if (result.chapters.length >= 2) setState(() => _chapters[key] = result.chapters);
      _syncChapter();
      if (!hasDirCover && result.cover != null) {
        hasDirCover = true; // 一本有一张就够
        final adopted = await WebDavChapters.registerEmbeddedCover(
          config: widget.config,
          bookPath: widget.bookPath,
          entry: file,
          cover: result.cover!,
        );
        if (adopted != null && mounted) {
          // 这本书之前取封面失败过（那会儿还没图）：清掉记录，书架下次重建会重新取。
          BookCover.resetFailures(scopeKey: _scopeKey);
          setState(() {});
        }
      }
    }
  }

  /// 这本书的封面地址记的是内嵌封面、本地那份却没了（系统缓存清掉了）：从章节
  /// 缓存里再把封面放回去。放回去了返回 true。
  Future<bool> _restoreEmbeddedCover() async {
    final saved = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
    if (saved == null || !saved.startsWith(WebDavChapters.embeddedCoverPrefix)) return false;
    if (await WebDavCacheManager.cachedCoverFile(saved, scopeKey: _scopeKey) != null) return false;
    for (final file in _audioFiles) {
      if (WebDavChapters.embeddedCoverHref(_scopeKey, file.hrefPath) != saved) continue;
      final restored = await WebDavChapters.adoptEmbeddedCover(
        config: widget.config,
        bookPath: widget.bookPath,
        entry: file,
      );
      if (restored != null) return true;
    }
    return false;
  }

  /// 正在播的位置落在内嵌章节的第几章；没在播时按保存的进度算。
  void _syncChapter({double? position}) {
    final now = WebDavPlayback.nowPlaying();
    final playing =
        now != null && _isSameIdentity(now.identity) && player.processingState != ProcessingState.idle;
    final progress = _progress.value;
    final key = playing ? now.filePath : progress?.filePath ?? '';
    final seconds = playing ? (position ?? player.position.inMilliseconds / 1000) : progress?.positionInFile ?? 0;
    final chapters = _chapters[key];
    _playPosition.value = seconds;
    _chapterIndex.value = chapters == null ? -1 : chapterIndexAt(chapters, seconds);
  }

  /// 点内嵌章节：跳到这一章的开头播，留在详情页看高亮。
  Future<void> _playChapter(List<WebDavChapter> chapters, int chapter) async {
    if (chapter < 0 || chapter >= chapters.length) return;
    await _play(fromIndex: 0, position: chapters[chapter].startMs / 1000);
    if (mounted) _syncChapter();
  }

  /// 长按某一集：这个文件里的内嵌章节（点一章直接跳过去）和音频信息。
  Future<void> _showFileSheet(WebDavEntry file) async {
    final index = _audioFiles.indexOf(file);
    final key = _keyOf(file);
    final isPlayingFile = WebDavPlayback.nowPlaying()?.filePath == key && _isThisBookLoaded;
    await showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => WebDavFileSheet(
        config: widget.config,
        bookPath: widget.bookPath,
        file: file,
        allowNetwork: !_offline,
        chapters: _chapters[key],
        current: isPlayingFile ? _chapterIndex.value : -1,
        onLoaded: (chapters) {
          if (!mounted || chapters == null || chapters.length < 2) return;
          setState(() => _chapters[key] = chapters);
          _syncChapter();
        },
        onChapter: (chapter) async {
          if (index < 0 || !mounted) return;
          await _play(fromIndex: index, position: chapter.startMs / 1000);
          _syncChapter();
        },
      ),
    );
  }

  /// 章节目录上面的一行：这份音频文件自己（名字、大小）。点一下看音频信息。
  Widget _buildEmbeddedFileHeader(BuildContext context, WebDavEntry file) {
    final size = file.contentLength;
    return InkWell(
      key: const ValueKey<String>('detail_embedded_file'),
      borderRadius: BorderRadius.circular(12),
      onTap: () => _showFileSheet(file),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        child: Row(
          children: [
            Icon(Icons.graphic_eq_rounded, size: 17, color: AppUi.textSecondary(context)),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                WebDavPlayback.displayName(file.name),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: AppUi.textSecondary(context)),
              ),
            ),
            if (size != null) ...[
              const SizedBox(width: 8),
              Text(AppUi.formatBytes(size), style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context))),
            ],
            Icon(Icons.info_outline_rounded, size: 16, color: AppUi.textTertiary(context)),
          ],
        ),
      ),
    );
  }

  /// 内嵌章节的一行：序号、章名、时长；正在播的那章高亮，显示章内进度。
  Widget _buildEmbeddedChapterRow(BuildContext context, List<WebDavChapter> chapters, int index) {
    final chapter = chapters[index];
    final primary = Theme.of(context).colorScheme.primary;
    return ValueListenableBuilder<int>(
      valueListenable: _chapterIndex,
      builder: (context, current, _) {
        final isCurrent = current == index;
        return InkWell(
          key: ValueKey<String>('detail_embedded_chapter_$index'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => _playChapter(chapters, index),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 11, 10, 11),
            decoration: BoxDecoration(
              color: isCurrent ? AppUi.primaryContainer(context) : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 34,
                  child: Center(
                    child: isCurrent
                        // 这本书正在播才是「在播」；只是停在上次听到的位置时给个续播的箭头。
                        ? ValueListenableBuilder<PlayButtonState>(
                            valueListenable: _playState,
                            builder: (context, state, _) => _isThisBookLoaded
                                ? PlayingIndicator(playing: state == PlayButtonState.playing, color: primary)
                                : Icon(Icons.play_arrow_rounded, size: 18, color: primary),
                          )
                        : Text(
                            '${index + 1}',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: AppUi.textTertiary(context)),
                          ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        webdavChapterLabel(chapter, index),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          height: 1.35,
                          fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                          color: isCurrent ? primary : AppUi.textPrimary(context),
                        ),
                      ),
                      const SizedBox(height: 3),
                      if (isCurrent)
                        _buildChapterProgress(context, chapter, primary)
                      else
                        Text(
                          webdavChapterSubtitle(chapter),
                          style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context)),
                        ),
                    ],
                  ),
                ),
                if (isCurrent) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.volume_up_rounded, size: 18, color: primary),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  /// 正在播的这一章：章内「已播 / 总长」和一根细进度条。
  Widget _buildChapterProgress(BuildContext context, WebDavChapter chapter, Color primary) {
    return ValueListenableBuilder<double>(
      valueListenable: _playPosition,
      builder: (context, seconds, _) {
        final duration = chapter.durationSeconds;
        final inChapter = chapter.positionOf(seconds) ?? 0.0;
        final timed = chapter.endMs > chapter.startMs;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              timed
                  ? 'webdav.chapter_position'.tr(namedArgs: {
                      'a': AppUi.formatSeconds(inChapter),
                      'b': AppUi.formatSeconds(duration),
                    })
                  : AppUi.formatSeconds(inChapter),
              key: const ValueKey<String>('detail_chapter_time'),
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: primary),
            ),
            if (timed) ...[
              const SizedBox(height: 5),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: duration > 0 ? (inChapter / duration).clamp(0.0, 1.0) : 0,
                  minHeight: 3,
                  color: primary,
                  backgroundColor: AppUi.seekTrack(context),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  /// 整本各章加起来多长；有一章终点不明就当不知道（0）。
  static double _totalDurationOf(List<WebDavChapter> chapters) {
    var total = 0.0;
    for (final chapter in chapters) {
      final duration = chapter.durationSeconds;
      if (duration <= 0) return 0;
      total += duration;
    }
    return total;
  }

  /// 整本是一份音频、带章节：进度按章报（「听到第 12/120 章」+ 章名）。
  Widget _buildBookProgressBlock(BuildContext context, WebDavProgress progress, List<WebDavChapter> chapters) {
    final primary = Theme.of(context).colorScheme.primary;
    return ValueListenableBuilder<int>(
      valueListenable: _chapterIndex,
      builder: (context, current, _) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: progress.fraction,
                minHeight: 6,
                color: primary,
                backgroundColor: AppUi.seekTrack(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              current < 0
                  ? '${'webdav.listening_progress'.tr()} ${AppUi.formatSeconds(progress.positionInFile)}'
                  : '${'webdav.listening_chapter'.tr(namedArgs: {'n': '${current + 1}', 'total': '${chapters.length}'})}'
                        ' · ${AppUi.formatSeconds(progress.positionInFile)}',
              key: const ValueKey<String>('detail_chapter_line'),
              maxLines: 2,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: primary),
            ),
            if (current >= 0) ...[
              const SizedBox(height: 2),
              Text(
                webdavChapterLabel(chapters[current], current),
                key: const ValueKey<String>('detail_chapter_name'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildChapterRow(BuildContext context, int index) {
    final file = _audioFiles[index];
    final size = file.contentLength;
    final key = file.relPathUnder(widget.bookPath);
    return ValueListenableBuilder<String>(
      valueListenable: _playingKey,
      builder: (context, playingKey, _) {
        final isCurrent = playingKey == key;
        final primary = Theme.of(context).colorScheme.primary;
        return ValueListenableBuilder<PlayButtonState>(
          valueListenable: _playState,
          builder: (context, state, _) {
            final playing = state == PlayButtonState.playing;
            return ValueListenableBuilder<String>(
              valueListenable: _playingTime,
              builder: (context, timeText, _) => InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => _playEpisode(index),
                // 长按看这一集里面的内嵌章节和音频信息（采样率/码率/声道/编码）。
                onLongPress: () => _showFileSheet(file),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 11, 10, 11),
                  decoration: BoxDecoration(
                    color: isCurrent ? AppUi.primaryContainer(context) : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 34,
                        child: Center(
                          child: isCurrent
                              ? PlayingIndicator(playing: playing, color: primary)
                              : Text(
                                  _rowNumber(index, file),
                                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: AppUi.textTertiary(context)),
                                ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              WebDavPlayback.displayName(file.name),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                                color: isCurrent ? primary : AppUi.textPrimary(context),
                              ),
                            ),
                            if (isCurrent && timeText.isNotEmpty)
                              Text(timeText, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: primary))
                            else if (size != null || _chapters[key] != null)
                              Text(
                                [
                                  // 这个文件里带章节的，标出几章（长按可以看）。
                                  if (_chapters[key] case final embedded?)
                                    'webdav.embedded_count'.tr(namedArgs: {'n': '${embedded.length}'}),
                                  if (size != null) AppUi.formatBytes(size),
                                ].join(' · '),
                                key: ValueKey<String>('detail_file_subtitle_$index'),
                                style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context)),
                              ),
                          ],
                        ),
                      ),
                      if (isCurrent) Icon(Icons.volume_up_rounded, size: 18, color: primary),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// 底部续播栏：主操作（继续 / 从头 / 播放中）和「从头」。两个都是描边按钮，
  /// 和页面其它次级按钮同一套样式。
  Widget _buildBottomBar(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppUi.cardColor(context),
        border: Border(top: BorderSide(color: AppUi.divider(context))),
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(AppUi.gutter, 10, AppUi.gutter, 10),
        child: Row(
          children: [
            Expanded(
              child: ValueListenableBuilder<WebDavProgress?>(
                valueListenable: _progress,
                builder: (context, progress, _) => ValueListenableBuilder<PlayButtonState>(
                  valueListenable: _playState,
                  builder: (context, state, _) {
                    final (label, icon) = _mainAction(state, progress);
                    return OutlinedButton.icon(
                      key: const ValueKey<String>('detail_bottom_action'),
                      style: AppUi.secondaryButton(context),
                      onPressed: state == PlayButtonState.loading ? null : _onMainAction,
                      icon: Icon(icon, size: 18),
                      label: Text(label),
                    );
                  },
                ),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton(
              key: const ValueKey<String>('detail_bottom_replay'),
              style: AppUi.secondaryButton(context),
              onPressed: () => _play(fromStart: true),
              child: Text('webdav.replay'.tr()),
            ),
          ],
        ),
      ),
    );
  }
}
