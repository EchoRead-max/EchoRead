import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_info.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_match_sheet.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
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
  final ValueNotifier<bool> _downloading = ValueNotifier<bool>(false);

  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<PlayPositionEvent>? _positionSub;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  int _loadGeneration = 0;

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
      if (!_isSameIdentity(eventIdentity)) return;
      _playingKey.value =
          extras?['webdavFilePath'] as String? ?? extras?['webdavFileName'] as String? ?? '';
      _playingTime.value =
          '${AppUi.formatSeconds(event.currentSyncDuration ?? 0)} / ${AppUi.formatSeconds(player.duration?.inMilliseconds.toDouble() ?? 0)}';
      // 头部的「已听到」不用跟着进度流走，每 5 秒对齐一次落盘的进度即可。
      final now = DateTime.now();
      if (now.difference(_lastProgressRefresh).inSeconds >= 5) {
        _lastProgressRefresh = now;
        _reloadProgress();
      }
    });
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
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
  }

  void _reloadProgress() {
    _progress.value = WebDavStore.loadProgress(widget.bookPath, scopeKey: _scopeKey);
  }

  // ---------------------------------------------------------------- 加载

  Future<void> _load({bool force = false}) async {
    final generation = ++_loadGeneration;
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
      if (cover != null) WebDavStore.saveCoverHref(widget.bookPath, cover.hrefPath);
      final subfolders = top.where((entry) => entry.isCollection).toList(growable: false);
      setState(() {
        _audioFiles = playlist.files;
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
      await _refreshCacheCount();
      // 列完目录再刮：刮削要走网络，别耽误书先出来。
      unawaited(_autoMatch());
    } catch (e) {
      // 列不出目录（多半是断网）：退回本地已缓存的文件，能听多少听多少。
      final offlineEntries = await WebDavCacheManager.loadCachedEntries(widget.bookPath, scopeKey: _scopeKey);
      if (!mounted || generation != _loadGeneration) return;
      final audio = offlineEntries;
      if (audio.isNotEmpty) {
        final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath, scopeKey: _scopeKey);
        if (!mounted || generation != _loadGeneration) return;
        setState(() {
          _audioFiles = audio;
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
    final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted) return;
    setState(() {
      _cacheDone = summary?.cached ?? 0;
      // 清单里记的总数比当前列表大（文件夹视图只缓存了一部分的那类）时以列表为准。
      if (_audioFiles.isNotEmpty) _cacheTotal = math.max(_audioFiles.length, summary?.total ?? 0);
    });
  }

  // ---------------------------------------------------------------- 播放

  Future<bool> _play({int? fromIndex, bool fromStart = false, bool resume = false}) async {
    final files = _audioFiles;
    if (files.isEmpty) return false;
    final index = fromIndex ?? 0;
    final now = WebDavPlayback.nowPlaying();
    // 同一本书、同一份清单已经在播放器里：直接跳到那一集。重新载入会黑一下，还丢掉已缓冲的数据。
    // 出错后的队列是空的（空闲态），seek 不起作用，要走下面重新载入。
    if (fromIndex != null &&
        now != null &&
        _isSameIdentity(now.identity) &&
        now.fileCount == files.length &&
        player.processingState != ProcessingState.idle) {
      // seekTo 在队列失效时会内部重载：失败不能静默，否则用户点了某一集
      // 既没跳过去也没提示。
      final seeked = await WebDavPlayback.seekTo(index);
      if (!seeked) {
        if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
        return false;
      }
      PlayerUtils.startPlayback();
      _syncPlayingIndex();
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
    if (!quiet) ToastUtils.showSuccess(context, 'webdav.match_saved'.tr());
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
  /// 那条直接用上（封面、出版年、简介）。对不上就不动，留给用户自己挑，下次打开也不再搜。
  Future<void> _autoMatch() async {
    if (_hasSavedMeta || WebDavMetadata.autoChecked(widget.bookPath)) return;
    final generation = _loadGeneration;
    try {
      final hit = await WebDavMetadata.autoMatch(widget.bookName);
      if (!mounted || generation != _loadGeneration) return;
      if (hit == null) {
        WebDavMetadata.markAutoChecked(widget.bookPath);
        return;
      }
      // 这期间用户自己挑过了就以用户的为准。
      if (_hasSavedMeta) return;
      await _applyMeta(
        WebDavMetadata.fromDouban(hit, fallback: WebDavMetadata.guessFromName(widget.bookName)),
        hit.subjectId,
        quiet: true,
      );
    } catch (_) {
      // 断网、豆瓣没正常响应：不记，下次打开再试。
    }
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
    if (_loading) return const Center(child: CircularProgressIndicator());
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
                            bookPath: widget.bookPath,
                            config: widget.config,
                            scopeKey: _scopeKey,
                            metaCoverUrl: meta?.coverUrl ?? '',
                            label: _displayTitle,
                            radius: 16,
                            iconSize: 40,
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
                                'webdav.chapter_count'.tr(namedArgs: {'n': '${_audioFiles.length}'}),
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
                          ValueListenableBuilder<WebDavProgress?>(
                            valueListenable: _progress,
                            builder: (context, progress, _) => _buildProgressBlock(context, progress),
                          ),
                          // 珊瑚色主操作：继续收听 / 开始播放（与底部续播栏同一动作）。
                          if (_audioFiles.isNotEmpty) ...[
                            const SizedBox(height: 14),
                            ValueListenableBuilder<WebDavProgress?>(
                              valueListenable: _progress,
                              builder: (context, progress, _) => ValueListenableBuilder<PlayButtonState>(
                                valueListenable: _playState,
                                builder: (context, state, _) {
                                  final (label, icon) = _mainAction(state, progress);
                                  return AppGradientButton(
                                    key: const ValueKey<String>('detail_header_action'),
                                    label: label,
                                    icon: icon,
                                    onTap: state == PlayButtonState.loading ? null : _onMainAction,
                                  );
                                },
                              ),
                            ),
                          ],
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
    if (progress == null || progress.fileCount == 0) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text('webdav.not_started'.tr(), style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
      );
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
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(fullyCached ? Icons.check_circle_rounded : Icons.download_rounded, size: 18),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        );
      },
    );
  }

  List<Widget> _buildChapterSlivers(BuildContext context) {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 8),
          child: AppSectionTitle('webdav.chapter_list'.tr(), trailing: '${_audioFiles.length}'),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        sliver: SliverList.builder(
          itemCount: _rows.length,
          itemBuilder: (context, index) {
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

  /// 这一集的音频信息：已缓存就从本地文件头解析，没缓存提示先缓存。
  Future<void> _showAudioInfo(WebDavEntry file) async {
    final key = file.relPathUnder(widget.bookPath);
    final dir = await WebDavCacheManager.existingBookDir(widget.bookPath, scopeKey: _scopeKey);
    File? local;
    if (dir != null) {
      final path = WebDavCacheManager.localFilePath(dir, key);
      final file2 = File(path);
      if (await file2.exists()) local = file2;
    }
    if (!mounted) return;
    final info = local == null ? null : WebDavAudioInfo.parseFile(local.path);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          WebDavPlayback.displayName(file.name),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16),
        ),
        contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        content: info == null
            ? Text(
                'webdav.audio_info_unavailable'.tr(),
                style: TextStyle(fontSize: 13, height: 1.5, color: AppUi.textSecondary(dialogContext)),
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (label, value) in [
                    ('webdav.audio_codec', info.codec),
                    ('webdav.audio_sample_rate', '${info.sampleRate} Hz'),
                    ('webdav.audio_bitrate', info.bitrateKbps > 0 ? '${info.bitrateKbps} kbps' : '—'),
                    ('webdav.audio_channels', info.channels == 1 ? 'webdav.audio_mono'.tr() : 'webdav.audio_stereo'.tr()),
                    if (file.contentLength != null) ('webdav.audio_size', AppUi.formatBytes(file.contentLength!)),
                  ])
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 88,
                            child: Text(
                              label.tr(),
                              style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(dialogContext)),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              value,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: AppUi.textPrimary(dialogContext),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
        ],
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
                // 长按看这一集的音频信息（采样率/码率/声道/编码，需已缓存）。
                onLongPress: () => unawaited(_showAudioInfo(file)),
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
                            else if (size != null)
                              Text(
                                AppUi.formatBytes(size),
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
                    return AppGradientButton(
                      key: const ValueKey<String>('detail_bottom_action'),
                      label: label,
                      icon: icon,
                      onTap: state == PlayButtonState.loading ? null : _onMainAction,
                    );
                  },
                ),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton(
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
