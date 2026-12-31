part of 'webdav_library_page.dart';

/// 搜索结果与书目卡片/横幅构建方法分组（同一 library 的 extension）。
extension _WebDavLibraryResultBuilders on _WebDavLibraryPageState {
  /// 置顶分区共用的筛选判断：与分节（groupShelfBySection）同一口径。
  bool _shelfMatches(ShelfBook book) => shelfFilterMatches(
    book,
    _shelfFilterState,
    progressOf: (path) => _progressCache[path],
    offlineOf: (path) => _cacheComplete.contains(path),
    categoryOf: WebDavStore.categoryOf,
  );

  /// 结果区标题：搜索给条数，筛选片给筛选名，分类筛选给分类名，按最近收听给原来的标题。
  String _resultTitle(BuildContext context, int count) {
    if (_filter.trim().isNotEmpty) {
      return 'webdav.search_result_count'.tr(namedArgs: {'n': '$count'});
    }
    final state = _shelfFilterState;
    if (state.uncategorizedOnly || state.category != null) {
      final label = state.uncategorizedOnly
          ? 'webdav.category_uncategorized'.tr()
          : WebDavStore.categoryLabel(state.category!, context);
      return '$label · $count';
    }
    final label = switch (state.status) {
      ShelfFilterStatus.listening => 'webdav.filter_listening'.tr(),
      ShelfFilterStatus.finished => 'webdav.filter_finished'.tr(),
      ShelfFilterStatus.offline => 'webdav.filter_offline'.tr(),
      ShelfFilterStatus.all =>
        state.sortByRecent ? 'webdav.sort_recent'.tr() : '',
    };
    return label.isEmpty ? 'webdav.sort_recent'.tr() : '$label · $count';
  }

  /// 搜索时：所有结果排成纵向书行列表（筛选条件与搜索 AND 叠加；不分节）。
  List<Widget> _buildResultSlivers(BuildContext context) {
    final results = _filtered();
    return [
      SliverToBoxAdapter(child: _buildContinueRow(context)),
      SliverToBoxAdapter(child: _buildSleepStopStrip(context)),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppUi.gutter,
            20,
            AppUi.gutter,
            12,
          ),
          child: AppSectionTitle(_resultTitle(context, results.length)),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        sliver: _gridOf(context, results),
      ),
      if (results.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 56),
            child: AppStateView(
              icon: Icons.search_off_rounded,
              message: 'webdav.search_empty'.tr(),
            ),
          ),
        ),
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ];
  }

  Widget _buildTile(BuildContext context, ShelfBook book) {
    final config = _config;
    final meta = _metaCache[book.path];
    final progress = _progressCache[book.path];
    final cachedCount = _cacheCountMap[book.path] ?? 0;
    final pending = _pendingDownloads.contains(book.path);
    final downloading =
        pending ||
        WebDavCacheManager.isDownloading(
          book.path,
          scopeKey: config == null ? null : WebDavApi(config).scopeKey,
        );
    final author = meta?.author ?? '';
    final narrator = meta?.narrator ?? '';

    // 3 列书格放不下大号缓存 chip：改成封面角上的小状态图标。
    final _CacheBadge badge;
    if (downloading) {
      badge = _CacheBadge.downloading;
    } else if (cachedCount > 0) {
      badge = _cacheComplete.contains(book.path)
          ? _CacheBadge.complete
          : _CacheBadge.partial;
    } else {
      badge = _CacheBadge.none;
    }

    // 作者/演播：参考书行的灰色副标题。来源（目录名）由 status 行进阶层级表达。
    final subtitle = [
      if (author.isNotEmpty) author,
      if (narrator.isNotEmpty) '${'webdav.narrator'.tr()} $narrator',
    ].join(' · ');
    final String statusLine;
    if (progress == null) {
      statusLine = 'webdav.not_listened'.tr();
    } else if (progress.isFinished) {
      // 「x月x日听完 · n 集」：听完时间和当时的整本进度。
      final finishedAt = DateTime.tryParse(progress.updatedAt);
      statusLine = [
        'webdav.finished_at'.tr(
          namedArgs: {
            'date': finishedAt == null
                ? 'webdav.finished'.tr()
                : monthDayText(finishedAt),
          },
        ),
        'webdav.chapter_count'.tr(namedArgs: {'n': '${progress.fileCount}'}),
      ].join(' · ');
    } else {
      statusLine =
          '${'webdav.file_short'.tr()} ${_currentIndex(progress) + 1}/${progress.fileCount} · ${AppUi.formatSeconds(progress.positionInFile)}';
    }
    final fraction = progress == null
        ? null
        : (progress.isFinished ? 1.0 : progress.fraction);

    final playingBook =
        _isCurrentBook(book.path) &&
        player.playing &&
        player.processingState != ProcessingState.completed;
    return _BookGridTile(
      title: _titleOf(book),
      subtitle: subtitle,
      statusLine: statusLine,
      badge: badge,
      favorite: _favorites.contains(book.path),
      playing: playingBook,
      cover: BookCover(
        bookPath: book.path,
        config: config,
        metaCoverUrl: meta?.coverUrl ?? '',
        label: _titleOf(book),
        radius: AppUi.rowCoverRadius,
        // T017：未听不传（无角标），在听传 fraction（百分比角标），听完传 1（「完」角标）。
        progressFraction: fraction,
        cacheWidth: 360,
      ),
      onTap: () => _openBook(book),
      onLongPress: () => _showBookActions(book),
    );
  }

  /// 进度里的下标是当时播放列表的下标；离线子集列表会越界，显示时夹一下。
  int _currentIndex(WebDavProgress progress) {
    final index = progress.fileIndex;
    if (index < 0) return 0;
    return index >= progress.fileCount
        ? math.max(0, progress.fileCount - 1)
        : index;
  }

  /// 书架顶部「继续收听」横向卡片行（T016）：在听的书按最近收听排序，
  /// 最多 10 张；无在听书时整行不占位。数据组装走 T002 纯函数。
  Widget _buildContinueRow(BuildContext context) {
    final config = _config;
    if (config == null) return const SizedBox.shrink();
    // 进度直接取行缓存（_refreshRowCaches 维护的那份）：这一行在 build 里，播放中
    // 每 5 秒、搜索框每敲一键都会重建，不能每次都把全部进度键读出来重新解 JSON。
    final progress = <WebDavProgress>[];
    for (final book in _books) {
      final cached = _progressCache[book.path];
      if (cached != null) progress.add(cached);
    }
    final entries = buildContinueListening(progress, _books);
    return ContinueListeningRow(
      config: config,
      entries: entries,
      titleOf: _titleOf,
      onPlay: (entry) =>
          unawaited(_continueBook(entry.book.path, _titleOf(entry.book))),
      onOpen: (entry) => unawaited(_openBook(entry.book)),
    );
  }

  /// 睡眠定时停在半夜里、还没接着听过：继续收听行下方细条说明停在了几点，
  /// 并给一个「回到定时开始处」。旧版继续收听大卡上的功能，大卡拆成卡片行
  /// 后挪到这里，功能不丢。
  Widget _buildSleepStopStrip(BuildContext context) {
    final bookPath = _lastPlaying?['bookPath'];
    if (bookPath == null || bookPath.isEmpty) return const SizedBox.shrink();
    final progress = _lastProgress;
    if (progress == null || progress.isFinished) return const SizedBox.shrink();
    final sleepStop = WebDavPlayback.sleepStopOf(_identityOf(bookPath));
    if (sleepStop == null) return const SizedBox.shrink();
    final stoppedAt = sleepStop.stoppedTime;
    final now = DateTime.now();
    final stoppedToday =
        stoppedAt != null &&
        stoppedAt.year == now.year &&
        stoppedAt.month == now.month &&
        stoppedAt.day == now.day;
    final sleepLine = stoppedAt == null
        ? 'webdav.sleep_stopped_at'.tr(namedArgs: {'time': ''})
        : stoppedToday
        ? 'webdav.sleep_stopped_at'.tr(
            namedArgs: {
              'time':
                  '${stoppedAt.hour.toString().padLeft(2, '0')}:${stoppedAt.minute.toString().padLeft(2, '0')}',
            },
          )
        : 'webdav.sleep_stopped_on'.tr(
            namedArgs: {
              'time':
                  '${stoppedAt.month.toString().padLeft(2, '0')}-${stoppedAt.day.toString().padLeft(2, '0')} '
                  '${stoppedAt.hour.toString().padLeft(2, '0')}:${stoppedAt.minute.toString().padLeft(2, '0')}',
            },
          );
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 8, AppUi.gutter, 0),
      child: AppCard(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.nights_stay_rounded,
              size: 16,
              color: AppUi.textSecondary(context),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                sleepLine,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: AppUi.textSecondary(context),
                ),
              ),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _backToSleepStart,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Text(
                  'webdav.back_to_sleep_start'.tr(),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶栏「书架 / 文件夹」文字切换：选中项珊瑚色，未选中灰色；
  /// 每侧保持 44pt 命中高度，替代旧版大 segmented 卡片。
  Widget _buildViewToggle(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    Widget label(String key, bool selected, VoidCallback onTap) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            key.tr(),
            style: TextStyle(
              fontSize: 15,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? primary : AppUi.textSecondary(context),
            ),
          ),
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        label(
          'webdav.view_books_short',
          !_folderView,
          () => _setFolderView(false),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            '/',
            style: TextStyle(fontSize: 14, color: AppUi.textTertiary(context)),
          ),
        ),
        label(
          'webdav.view_folders_short',
          _folderView,
          () => _setFolderView(true),
        ),
      ],
    );
  }
}
