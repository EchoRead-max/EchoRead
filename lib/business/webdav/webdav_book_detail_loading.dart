part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailLoading on _WebDavBookDetailPageState {

  /// 这份配置对应的书库隔离键：缓存读写都按它定位，双服务器同路径互不串扰。
  String get _scopeKey => WebDavApi(widget.config).scopeKey;

  /// 这本书的完整身份：书库 + 路径。所有「这是不是当前播放的书」都必须用它。
  BookIdentity get _identity => BookIdentity(scopeKey: _scopeKey, bookPath: widget.bookPath);

  bool _isSameIdentity(BookIdentity other, {String? currentScopeKey}) =>
      other.matches(_identity, currentScopeKey: currentScopeKey ?? _scopeKey);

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
    // 调用方常在 await 之后才调到这里（落盘、切排序）：页面可能已经关了。
    if (!mounted) return;
    final generation = ++_loadGeneration;
    // 还在飞的章节读取作废（重新列目录后文件清单可能变了）。
    _chapterGeneration++;
    if (force) {
      // 服务器上的文件可能换过内容：旧章节列表（按相对路径缓存）不能继续用。
      _chapters.clear();
      _chaptersTried.clear();
    }
    _applyState(() {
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
      _applyState(() {
        _episodeSorted = sortOn;
        _audioFiles = sorted;
        _episodeOrder = analyzeEpisodes(sorted, widget.bookPath);
        _healthIssues = WebDavAudioHealth.zeroByteOf(sorted);
        _healthTruncated = false;
        _healthServerIgnoredRange = false;
        _rows = _WebDavBookDetailPageState._buildRows(playlist.groups);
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
        _applyState(() {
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
          _cachedRelPaths = {for (final f in audio) f.relPathUnder(widget.bookPath)};
          _loading = false;
        });
        _reloadProgress();
        // 离线：只认缓存里已有的章节目录和缓存过的整份文件。
        unawaited(_loadChapters(hasDirCover: false));
        return;
      }
      final message = e is WebDavException ? e.message : e.toString();
      _applyState(() {
        // 带上具体路径：个别书源掉了(404)时能一眼看出是哪本书。
        _error = '$message\n${widget.bookPath}';
        _loading = false;
      });
    }
  }

  Future<void> _refreshCacheCount() async {
    final generation = ++_cacheCountGeneration;
    final snapshot = await WebDavCacheManager.cacheSnapshot(widget.bookPath, scopeKey: _scopeKey);
    if (!mounted || generation != _cacheCountGeneration) return;
    final summary = snapshot?.summary;
    _applyState(() {
      _cacheDone = summary?.cached ?? 0;
      // 清单里记的总数比当前列表大（文件夹视图只缓存了一部分的那类）时以列表为准。
      if (_audioFiles.isNotEmpty) _cacheTotal = math.max(_audioFiles.length, summary?.total ?? 0);
      _cachedRelPaths = {
        for (final e in snapshot?.entries ?? const <WebDavEntry>[]) e.relPathUnder(widget.bookPath),
      };
    });
  }
}
