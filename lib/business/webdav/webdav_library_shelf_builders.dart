part of 'webdav_library_page.dart';

/// 书架骨架/网格/分组 Sliver 构建方法分组（同一 library 的 extension）。
extension _WebDavLibraryShelfBuilders on _WebDavLibraryPageState {
  Widget _buildStaleBanner(BuildContext context) {
    final color = AppUi.warning(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(AppUi.gutter, 8, AppUi.gutter, 0),
      decoration: BoxDecoration(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: BorderRadius.circular(12),
      ),
      padding: const EdgeInsets.only(left: 14),
      child: Row(
        children: [
          Icon(Icons.cloud_off_outlined, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'webdav.offline_stale'.tr(),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: color,
              ),
            ),
          ),
          TextButton(
            onPressed: () => _scanBooks(force: true),
            child: Text(
              'webdav.retry'.tr(),
              style: TextStyle(fontWeight: FontWeight.w600, color: color),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildShelf(BuildContext context) {
    if (_books.isEmpty) {
      if (_loading) return _buildShelfSkeleton(context);
      return AppStateView(
        icon: Icons.cloud_off_outlined,
        message: _error ?? 'webdav.empty_books'.tr(),
        actionLabel: 'webdav.retry'.tr(),
        onAction: () => _scanBooks(force: true),
      );
    }
    return EasyRefresh(
      onRefresh: () => _scanBooks(force: true),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: _isSearching
            ? _buildResultSlivers(context)
            : _buildShelfSlivers(context),
      ),
    );
  }

  /// 首屏扫描：先摆一排封面骨架，别让用户对着空白等。
  Widget _buildShelfSkeleton(BuildContext context) {
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 0),
          sliver: SliverGrid(
            gridDelegate: _gridDelegate(context),
            delegate: SliverChildBuilderDelegate(
              (context, index) => const RepaintBoundary(child: _SkeletonTile()),
              childCount: 6,
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppUi.gutter,
              18,
              AppUi.gutter,
              32,
            ),
            child: Column(
              children: [
                const SizedBox(
                  width: 120,
                  child: ClipRRect(
                    borderRadius: BorderRadius.all(Radius.circular(3)),
                    child: LinearProgressIndicator(minHeight: 4),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  _scanTotal > 0
                      ? '${'webdav.scanning'.tr()} $_scanDone/$_scanTotal'
                      : 'webdav.scanning'.tr(),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: AppUi.textSecondary(context),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 3 列书格（置顶/分节/搜索/平铺全部共用）。书格高度按封面宽度 + 两行书名 +
  /// 作者/状态行计算；系统字号放大时文字区一起变高，避免 1.3 倍字号溢出。
  SliverGridDelegate _gridDelegate(BuildContext context) {
    const spacing = 12.0;
    final width = MediaQuery.sizeOf(context).width;
    // 手机 3 列；平板/横屏多给一列，避免 3 列把封面拉得过大。
    final columns = width >= 1200 ? 5 : (width >= 840 ? 4 : 3);
    final available = width - AppUi.gutter * 2;
    final tileWidth = math.max(
      72.0,
      (available - spacing * (columns - 1)) / columns,
    );
    final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.5);
    const textBase = 82.0;
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns,
      crossAxisSpacing: spacing,
      mainAxisSpacing: 16,
      mainAxisExtent: tileWidth * 4 / 3 + 8 + textBase * scale,
    );
  }

  Widget _gridOf(BuildContext context, List<ShelfBook> books) {
    return SliverGrid.builder(
      gridDelegate: _gridDelegate(context),
      itemCount: books.length,
      // 每卡一层重绘边界：在听角标/缓存角标变化时只重绘那一格，不把整屏
      // 书卡拖着重刷；大量封面滚动时滚动层也稳定得多。
      itemBuilder: (context, index) =>
          RepaintBoundary(child: _buildTile(context, books[index])),
    );
  }

  List<Widget> _buildShelfSlivers(BuildContext context) {
    final favSet = _favorites.toSet();
    final state = _shelfFilterState;
    final filterActive = state.isActive;
    // 筛选同样作用于置顶分区（与旧版平铺结果一致），空了就不渲染这个分区。
    var pinned = [
      for (final book in _books)
        if (favSet.contains(book.path) &&
            (!filterActive || _shelfMatches(book)))
          book,
    ];
    var unpinned = [
      for (final book in _books)
        if (!favSet.contains(book.path)) book,
    ];
    if (state.sortByRecent) {
      // 「按最近收听」在分节书架里重排节内书的顺序（节顺序不变）。
      pinned = [...pinned]..sort((a, b) => _lastPlayedTs(b) - _lastPlayedTs(a));
      unpinned = [...unpinned]
        ..sort((a, b) => _lastPlayedTs(b) - _lastPlayedTs(a));
    }
    // 「一节一本」的大书架（一级目录 > 12 个）下面不走分节、直接铺一个书格：筛选
    // 得在这里同样生效，否则「在听/听完/离线/分类」在这个布局下整体失灵。
    final visibleUnpinned = [
      for (final book in unpinned)
        if (!filterActive || _shelfMatches(book)) book,
    ];
    // T020/T021：分节交给 T002 纯函数——筛选在节内生效，空节自动剔除。
    final sections = groupShelfBySection(
      unpinned,
      filter: filterActive ? state : null,
      progressOf: (path) => _progressCache[path],
      offlineOf: (path) => _cacheComplete.contains(path),
      categoryOf: WebDavStore.categoryOf,
    );
    final slivers = <Widget>[
      SliverToBoxAdapter(child: _buildContinueRow(context)),
      SliverToBoxAdapter(child: _buildSleepStopStrip(context)),
    ];
    if (pinned.isNotEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppUi.gutter,
              20,
              AppUi.gutter,
              10,
            ),
            child: AppSectionTitle(
              'webdav.fav_section'.tr(),
              trailing: '${pinned.length}',
            ),
          ),
        ),
      );
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
          sliver: _gridOf(context, pinned),
        ),
      );
    }
    if (sections.length > 12) {
      // 每本书自成一级目录的书源（几百本书）：分节标题会把书架拆成
      // 「一节一本」的长列表——合并成一个 3 列书格列表，书名与状态照常显示。
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
          sliver: _gridOf(context, visibleUnpinned),
        ),
      );
    } else {
      for (final section in sections) {
        // 一级目录本身就是一本书时，这个「分类」只有它自己：标题跟着书名走，
        // 不然上面是文件夹原名、下面是认出来的书名，对不上。
        final title =
            section.books.length == 1 &&
                section.books.first.section == section.books.first.name
            ? _titleOf(section.books.first)
            : section.section;
        slivers.add(
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppUi.gutter,
                20,
                AppUi.gutter,
                10,
              ),
              child: AppSectionTitle(
                title,
                trailing: '${section.books.length}',
              ),
            ),
          ),
        );
        slivers.add(
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
            sliver: _gridOf(context, section.books),
          ),
        );
      }
    }
    // 筛选把所有节都筛空了：别只剩空白，给一句「没有匹配」。
    if (filterActive && sections.isEmpty && pinned.isEmpty) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 56),
            child: AppStateView(
              icon: Icons.search_off_rounded,
              message: 'webdav.search_empty'.tr(),
            ),
          ),
        ),
      );
    }
    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: 24)));
    return slivers;
  }
}
