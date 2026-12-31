import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/background/background_task_scheduler.dart';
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
import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:echoread/business/utils/page_jump_throttle.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

part 'webdav_book_detail_loading.dart';
part 'webdav_book_detail_playback.dart';
part 'webdav_book_detail_cache.dart';
part 'webdav_book_detail_meta.dart';
part 'webdav_book_detail_ui.dart';
part 'webdav_book_detail_slivers.dart';
part 'webdav_book_detail_notice.dart';
part 'webdav_book_detail_diagnostics.dart';
part 'webdav_book_detail_chapters.dart';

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

  /// 章节/集数达到这个数量才显示本地搜索框：小列表不增加视觉噪音，也不影响小书布局。
  static const int chapterSearchMinCount = 20;

  /// 超过 300 行（过滤后）才分页，避免千集大书一次性建几百上千行组件。
  static const int chapterPageSize = 300;

  static bool showChapterSearch(int itemCount) => itemCount >= chapterSearchMinCount;

  static int pageCountFor(int itemCount, {int pageSize = chapterPageSize}) =>
      itemCount <= 0 ? 1 : ((itemCount + pageSize - 1) ~/ pageSize);

  static int pageForRowIndex(int rowIndex, {int pageSize = chapterPageSize}) =>
      rowIndex <= 0 ? 0 : rowIndex ~/ pageSize;

  /// 本地过滤普通集列表：空查询原样返回；有查询时只保留文件行（分组标题在
  /// 搜索结果里不占行，避免只剩空文件夹标题）。[nameOf] 返回第 index 集可搜索文本。
  static List<({String title, int index})> filterChapterRows(
    List<({String title, int index})> rows,
    String query,
    String Function(int index) nameOf,
  ) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return rows;
    return [
      for (final row in rows)
        if (row.index >= 0 && nameOf(row.index).toLowerCase().contains(q)) row,
    ];
  }

  static List<({String title, int index})> chapterPageSlice(
    List<({String title, int index})> rows,
    int page, {
    int pageSize = chapterPageSize,
  }) {
    if (rows.isEmpty || pageSize <= 0) return const [];
    final pageCount = pageCountFor(rows.length, pageSize: pageSize);
    final safePage = page.clamp(0, pageCount - 1);
    final start = safePage * pageSize;
    final end = math.min(start + pageSize, rows.length);
    return rows.sublist(start, end);
  }

  /// 内嵌章节按章节名过滤，返回原始下标列表（点击时仍用原章节下标跳转）。
  static List<int> filterEmbeddedIndices(List<WebDavChapter> chapters, String query) {
    final q = query.trim().toLowerCase();
    return [
      for (var i = 0; i < chapters.length; i++)
        if (q.isEmpty || chapters[i].title.toLowerCase().contains(q)) i,
    ];
  }

  @override
  State<WebDavBookDetailPage> createState() => _WebDavBookDetailPageState();
}

class _WebDavBookDetailPageState extends State<WebDavBookDetailPage> {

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

  /// 章节本地搜索与分页状态；搜索或翻页时立即重置到第一页。
  String _chapterQuery = '';
  int _chapterPage = 0;
  final TextEditingController _chapterSearchController = TextEditingController();

  /// 当前已缓存文件的相对路径集合（驱动每集行尾的「已缓存/缓存本集」按钮）。
  Set<String> _cachedRelPaths = <String>{};

  /// 两段定位第二阶段使用的行 GlobalKey：按行稳定身份取，翻页后仍能拿到新页的 context。
  final Map<String, GlobalKey> _rowGlobalKeys = <String, GlobalKey>{};
  final GlobalKey _chapterSectionTopKey = GlobalKey();
  final ScrollController _chapterScrollController = ScrollController();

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
    _chapterSearchController.dispose();
    _chapterScrollController.dispose();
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
        // 手点播放：起播 + 出声验收 + 失败重试（见 PlayerUtils.playWithVerify）。
        unawaited(PlayerUtils.playWithVerify());
        started = true;
      }
    } else {
      started = await _play(resume: true);
    }
    // 点了播放就进播放页，和章节列表的行为保持一致。
    if (started && mounted) await _openPlayer();
  }

  Future<void> _openPlayer() async {
    await openPlayerPage();
    if (!mounted) return;
    _syncPlayingIndex();
    _reloadProgress();
  }

  /// 手动缓存：填写要缓存的集数，从已缓存到的位置之后按顺序往后缓存。
  Future<void> _chooseCacheRange() async {
    final files = _audioFiles;
    if (files.isEmpty) return;
    final blocked = WebDavBookDetailPage.cacheWholeBookBlocked(offline: _offline, truncated: _truncated);
    if (blocked != null) {
      ToastUtils.showError(context, blocked.tr());
      return;
    }
    Set<String> cachedPaths = const <String>{};
    try {
      final cached = await WebDavCacheManager.cacheSnapshot(widget.bookPath, scopeKey: _scopeKey);
      cachedPaths = {for (final e in cached?.entries ?? const <WebDavEntry>[]) e.relPathUnder(widget.bookPath)};
    } catch (_) {}
    if (!mounted) return;
    var lastCachedIndex = -1;
    var cachedCount = 0;
    for (var i = 0; i < files.length; i++) {
      if (cachedPaths.contains(files[i].relPathUnder(widget.bookPath))) {
        cachedCount++;
        lastCachedIndex = i;
      }
    }
    final startIndex = lastCachedIndex >= 0
        ? lastCachedIndex + 1
        : WebDavPlayback.cacheStartIndex(widget.config, widget.bookPath, files);
    if (startIndex >= files.length) {
      ToastUtils.showSuccess(context, 'webdav.cache_done'.tr());
      return;
    }
    final count = await showCacheCountSheet(
      context,
      startIndex: startIndex,
      total: files.length,
      cachedCount: cachedCount,
    );
    if (count == null || count <= 0 || !mounted) return;
    await _cacheWholeBook(limit: count, startOverride: startIndex);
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
    final scanned = {for (final file in files) file.hrefPath};
    setState(() {
      _healthScanning = true;
      _healthDone = 0;
      _healthTotal = files.length;
    });
    // 手动触发的体检：不受节能/网络策略限制，但登记为全局后台活动——期间
    // 自动缓存/扫描/备份自动让路，避免同时压网络和磁盘。
    final report = await BackgroundTaskScheduler.instance.runManual<WebDavAudioHealthReport>(
      key: 'health:$generation',
      kind: BackgroundTaskKind.healthCheck,
      task: () => WebDavAudioHealth.scan(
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
      ),
    );
    if (!mounted || generation != _healthGeneration) return;
    if (report == null) {
      // 扫描异常已被调度器记录：别让界面一直停在「体检中」。
      setState(() => _healthScanning = false);
      return;
    }
    // 深度扫描要几十秒，期间清单可能刷新过（下拉刷新/服务器添了新集）：旧报告说的
    // 是另一份清单，指向的文件可能已经不在了。清单变了就不要它，留着 _load 重置的
    // 零字节快查结果；没变才采纳。
    final live = {for (final file in _audioFiles) file.hrefPath};
    final sameList = live.length == scanned.length && scanned.containsAll(live);
    setState(() {
      _healthScanning = false;
      if (sameList) {
        _healthIssues = report.issues;
        _healthTruncated = report.truncated;
        _healthServerIgnoredRange = report.serverIgnoredRange;
      }
    });
    if (sameList && report.isEmpty && mounted) ToastUtils.showInfo(context, 'webdav.health_none'.tr());
  }

  /// 多大的单文件才值得主动去翻章节。
  static const int _bigFileBytes = 50 * 1024 * 1024;

  /// 文件多的书一次最多主动读几个文件的章节（其余长按再读）。
  static const int _autoProbeLimit = 8;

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
  /// 供同 library 各 extension 触发重建：extension 不属于 State 子类实例成员，
  /// 直调受保护的 setState 会触发 invalid_use_of_protected_member。
  void _applyState(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  // ---- 转发到 webdav_book_detail_loading.dart（_BookDetailLoading）
  String get _scopeKey => _BookDetailLoading(this)._scopeKey;
  BookIdentity get _identity => _BookDetailLoading(this)._identity;
  bool _isSameIdentity(BookIdentity other, {String? currentScopeKey}) => _BookDetailLoading(this)._isSameIdentity(other, currentScopeKey: currentScopeKey);
  bool get _isThisBookLoaded => _BookDetailLoading(this)._isThisBookLoaded;
  List<String> get _tags => _BookDetailLoading(this)._tags;
  void _syncPlayingIndex() => _BookDetailLoading(this)._syncPlayingIndex();
  void _reloadProgress() => _BookDetailLoading(this)._reloadProgress();
  Future<void> _load({bool force = false}) => _BookDetailLoading(this)._load(force: force);
  Future<void> _refreshCacheCount() => _BookDetailLoading(this)._refreshCacheCount();

  // ---- 转发到 webdav_book_detail_playback.dart（_BookDetailPlayback）
  Future<bool> _play({
    int? fromIndex,
    bool fromStart = false,
    bool resume = false,
    double position = 0,
  }) => _BookDetailPlayback(this)._play(fromIndex: fromIndex, fromStart: fromStart, resume: resume, position: position);
  Future<void> _playEpisode(int index) => _BookDetailPlayback(this)._playEpisode(index);
  (String, IconData) _mainAction(PlayButtonState state, WebDavProgress? progress) => _BookDetailPlayback(this)._mainAction(state, progress);
  Future<void> _resetProgress() => _BookDetailPlayback(this)._resetProgress();

  // ---- 转发到 webdav_book_detail_cache.dart（_BookDetailCache）
  Future<void> _cacheWholeBook({int? limit, int? startOverride}) => _BookDetailCache(this)._cacheWholeBook(limit: limit, startOverride: startOverride);
  Future<void> _showPlayingBookWarning() => _BookDetailCache(this)._showPlayingBookWarning();

  // ---- 转发到 webdav_book_detail_meta.dart（_BookDetailMeta）
  bool get _hasSavedMeta => _BookDetailMeta(this)._hasSavedMeta;
  Future<void> _autoMatch() => _BookDetailMeta(this)._autoMatch();

  // ---- 转发到 webdav_book_detail_ui.dart（_BookDetailUi）
  String get _displayTitle => _BookDetailUi(this)._displayTitle;
  Widget _buildBody(BuildContext context) => _BookDetailUi(this)._buildBody(context);
  Widget _buildBottomBar(BuildContext context) => _BookDetailUi(this)._buildBottomBar(context);

  // ---- 转发到 webdav_book_detail_slivers.dart（_BookDetailSlivers）
  List<Widget> _buildChapterSlivers(BuildContext context) => _BookDetailSlivers(this)._buildChapterSlivers(context);
  List<Widget> _buildSubfolderSlivers(BuildContext context) => _BookDetailSlivers(this)._buildSubfolderSlivers(context);

  // ---- 转发到 webdav_book_detail_notice.dart（_BookDetailNotice）
  Future<void> _watchServerChanges(
    int generation, {
    required List<WebDavEntry> top,
    required List<WebDavEntry> files,
    required bool force,
  }) => _BookDetailNotice(this)._watchServerChanges(generation, top: top, files: files, force: force);
  void _applyPendingChange() => _BookDetailNotice(this)._applyPendingChange();
  Widget _buildChangeNotice(BuildContext context) => _BookDetailNotice(this)._buildChangeNotice(context);

  // ---- 转发到 webdav_book_detail_diagnostics.dart（_BookDetailDiagnostics）
  Widget _buildHealthWarning(BuildContext context) => _BookDetailDiagnostics(this)._buildHealthWarning(context);
  String _rowNumber(int index, WebDavEntry file) => _BookDetailDiagnostics(this)._rowNumber(index, file);
  Widget _buildEpisodeWarning(BuildContext context) => _BookDetailDiagnostics(this)._buildEpisodeWarning(context);

  // ---- 转发到 webdav_book_detail_chapters.dart（_BookDetailChapters）
  List<WebDavChapter>? get _bookChapters => _BookDetailChapters(this)._bookChapters;
  String _chapterCountLabel() => _BookDetailChapters(this)._chapterCountLabel();
  Future<void> _loadChapters({required bool hasDirCover}) => _BookDetailChapters(this)._loadChapters(hasDirCover: hasDirCover);
  void _syncChapter({double? position}) => _BookDetailChapters(this)._syncChapter(position: position);
  Widget _buildEmbeddedFileHeader(BuildContext context, WebDavEntry file) => _BookDetailChapters(this)._buildEmbeddedFileHeader(context, file);
  Widget _buildEmbeddedChapterRow(BuildContext context, List<WebDavChapter> chapters, int index) => _BookDetailChapters(this)._buildEmbeddedChapterRow(context, chapters, index);
  Widget _buildBookProgressBlock(BuildContext context, WebDavProgress progress, List<WebDavChapter> chapters) => _BookDetailChapters(this)._buildBookProgressBlock(context, progress, chapters);
  Widget _buildChapterRow(BuildContext context, int index) => _BookDetailChapters(this)._buildChapterRow(context, index);

}
