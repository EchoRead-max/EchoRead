part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailSlivers on _WebDavBookDetailPageState {


  GlobalKey _rowKeyFor(String identity) {
    final existing = _rowGlobalKeys[identity];
    if (existing != null) return existing;
    final created = GlobalKey(debugLabel: identity);
    _rowGlobalKeys[identity] = created;
    return created;
  }

  void _resetChapterSearch(String value) {
    _applyState(() {
      _chapterQuery = value;
      _chapterPage = 0;
    });
  }

  /// 两段式定位到正在播（或上次听到）的那一行：
  /// 第一段先把搜索词里滤掉目标的情况清掉搜索、把目标所在页翻出来并等一帧落位；
  /// 第二段再用该行的 GlobalKey.currentContext 做 Scrollable.ensureVisible 精确滚动。
  Future<void> _locateCurrent() async {
    final embedded = _bookChapters;
    var rowKeyIdentity = '';
    var targetPos = -1;
    if (embedded != null) {
      var ch = _chapterIndex.value;
      if (ch < 0 && embedded.isNotEmpty) ch = chapterIndexAt(embedded, _playPosition.value);
      if (ch < 0 || ch >= embedded.length) return;
      var indices = WebDavBookDetailPage.filterEmbeddedIndices(embedded, _chapterQuery);
      var posInFiltered = indices.indexOf(ch);
      if (posInFiltered < 0) {
        _applyState(() {
          _chapterQuery = '';
          _chapterSearchController.clear();
          _chapterPage = 0;
        });
        indices = WebDavBookDetailPage.filterEmbeddedIndices(embedded, '');
        posInFiltered = indices.indexOf(ch);
      }
      targetPos = posInFiltered;
      rowKeyIdentity = 'emb_$ch';
    } else {
      final rel = _playingKey.value.isNotEmpty ? _playingKey.value : (_progress.value?.filePath ?? '');
      if (rel.isEmpty) return;
      final fileIdx = _audioFiles.indexWhere((f) => f.relPathUnder(widget.bookPath) == rel);
      if (fileIdx < 0) return;
      var filtered = WebDavBookDetailPage.filterChapterRows(
        _rows,
        _chapterQuery,
        (i) => '${_audioFiles[i].name} ${WebDavPlayback.displayName(_audioFiles[i].name)}',
      );
      var posInFiltered = filtered.indexWhere((r) => r.index == fileIdx);
      if (posInFiltered < 0) {
        _applyState(() {
          _chapterQuery = '';
          _chapterSearchController.clear();
          _chapterPage = 0;
        });
        filtered = WebDavBookDetailPage.filterChapterRows(_rows, '', (i) => _audioFiles[i].name);
        posInFiltered = filtered.indexWhere((r) => r.index == fileIdx);
      }
      if (posInFiltered < 0) return;
      targetPos = posInFiltered;
      rowKeyIdentity = 'file_$fileIdx';
    }
    if (targetPos < 0) return;

    // 第一段：切到目标所在页（必要时先清掉搜索条件），等这一帧真正渲染完成。
    final targetPage = WebDavBookDetailPage.pageForRowIndex(targetPos);
    if (_chapterPage != targetPage) {
      _applyState(() => _chapterPage = targetPage);
    }
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    // 第二段：先检查目标行是否已被懒加载建出来；若还没建出来（比如刚翻页目标在
    // 列表向下 1300px 处，超出 SliverList 预建窗口），先把列表粗滚到估算偏移促使
    // 它建出来，等下一帧再用该行 GlobalKey 的 context 做像素级 ensureVisible。
    var ctx = _rowGlobalKeys[rowKeyIdentity]?.currentContext;
    if (ctx == null && _chapterScrollController.hasClients) {
      final pos = _chapterScrollController.position;
      final sectionCtx = _chapterSectionTopKey.currentContext;
      if (sectionCtx != null && sectionCtx.mounted) {
        await Scrollable.ensureVisible(sectionCtx, alignment: 0, duration: Duration.zero);
        if (!mounted || !_chapterScrollController.hasClients) return;
      }
      final posInPage = targetPos % WebDavBookDetailPage.chapterPageSize;
      // 章节标题下方依次是搜索框/分页栏/分组头（估 ~120px），每行约 70px；
      // 粗滚误差一两百像素远小于预建缓存窗口，下一帧目标行必被建出。
      final roughDelta = 120 + posInPage * 70.0;
      final targetOffset = (_chapterScrollController.offset + roughDelta).clamp(0.0, pos.maxScrollExtent);
      _chapterScrollController.jumpTo(targetOffset);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      ctx = _rowGlobalKeys[rowKeyIdentity]?.currentContext;
    }
    if (ctx == null || !ctx.mounted) return;
    await Scrollable.ensureVisible(
      ctx,
      alignment: 0.3,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  void _goChapterPage(int page) {
    _applyState(() => _chapterPage = page);
    // 翻页后把章节标题滚回视口顶部，避免停留在上一页滚到的中段位置看不到本页开头。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _chapterSectionTopKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      unawaited(Scrollable.ensureVisible(
        ctx,
        alignment: 0,
        duration: const Duration(milliseconds: 150),
      ));
    });
  }

  List<Widget> _buildChapterSlivers(BuildContext context) {
    final embedded = _bookChapters;
    final totalItems = embedded?.length ?? _audioFiles.length;
    final showSearch = WebDavBookDetailPage.showChapterSearch(totalItems);

    final pageSize = WebDavBookDetailPage.chapterPageSize;
    int itemCount;
    List<int>? embeddedPageIndices;
    List<({String title, int index})>? normalPageRows;
    int filteredCount;
    if (embedded != null) {
      final allIndices = WebDavBookDetailPage.filterEmbeddedIndices(embedded, _chapterQuery);
      filteredCount = allIndices.length;
      final pages = WebDavBookDetailPage.pageCountFor(filteredCount, pageSize: pageSize);
      final safePage = _chapterPage.clamp(0, pages - 1);
      _chapterPage = safePage;
      final start = safePage * pageSize;
      final end = math.min(start + pageSize, filteredCount);
      embeddedPageIndices = allIndices.sublist(start, end);
      itemCount = embeddedPageIndices.length;
    } else {
      final filtered = WebDavBookDetailPage.filterChapterRows(
        _rows,
        _chapterQuery,
        (i) => '${_audioFiles[i].name} ${WebDavPlayback.displayName(_audioFiles[i].name)}',
      );
      filteredCount = filtered.length;
      final pages = WebDavBookDetailPage.pageCountFor(filteredCount, pageSize: pageSize);
      final safePage = _chapterPage.clamp(0, pages - 1);
      _chapterPage = safePage;
      normalPageRows = WebDavBookDetailPage.chapterPageSlice(filtered, safePage, pageSize: pageSize);
      itemCount = normalPageRows.length;
    }
    final pageCount = WebDavBookDetailPage.pageCountFor(filteredCount, pageSize: pageSize);

    return [
      SliverToBoxAdapter(
        key: _chapterSectionTopKey,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 8),
          child: AppSectionTitle(
            'webdav.chapter_list'.tr(),
            trailing: '$totalItems',
            action: totalItems > 0 &&
                    (_playingKey.value.isNotEmpty || (_progress.value?.filePath ?? '').isNotEmpty)
                ? IconButton(
                    key: const ValueKey<String>('detail_locate_playing'),
                    tooltip: 'webdav.locate_playing'.tr(),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    iconSize: 20,
                    onPressed: () => unawaited(_locateCurrent()),
                    icon: Icon(Icons.my_location_rounded, color: Theme.of(context).colorScheme.primary),
                  )
                : null,
          ),
        ),
      ),
      if (showSearch)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
            child: TextField(
              key: const ValueKey<String>('detail_chapter_search'),
              controller: _chapterSearchController,
              onChanged: _resetChapterSearch,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: AppUi.cardColor(context),
                hintText: 'webdav.chapter_search_hint'.tr(),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                suffixIcon: _chapterQuery.isEmpty
                    ? null
                    : IconButton(
                        key: const ValueKey<String>('detail_chapter_search_clear'),
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          _chapterSearchController.clear();
                          _resetChapterSearch('');
                        },
                      ),
              ),
            ),
          ),
        ),
      if (filteredCount > pageSize)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 8),
            child: Row(
              children: [
                Expanded(
                  child: TextButton.icon(
                    key: const ValueKey<String>('detail_chapter_prev_page'),
                    onPressed: _chapterPage > 0
                        ? () => _goChapterPage(_chapterPage - 1)
                        : null,
                    icon: const Icon(Icons.chevron_left_rounded, size: 20),
                    label: Text('webdav.chapter_page_prev'.tr()),
                  ),
                ),
                Text(
                  'webdav.chapter_page_of'.tr(namedArgs: {
                    'page': '${_chapterPage + 1}',
                    'pages': '$pageCount',
                  }),
                  key: const ValueKey<String>('detail_chapter_page_label'),
                  style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                ),
                Expanded(
                  child: TextButton.icon(
                    key: const ValueKey<String>('detail_chapter_next_page'),
                    onPressed: _chapterPage < pageCount - 1
                        ? () => _goChapterPage(_chapterPage + 1)
                        : null,
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(Icons.chevron_right_rounded, size: 20),
                    label: Text('webdav.chapter_page_next'.tr()),
                  ),
                ),
              ],
            ),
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
      if (filteredCount == 0 && _chapterQuery.trim().isNotEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Center(
              child: Text(
                'webdav.chapter_search_empty'.tr(),
                key: const ValueKey<String>('detail_chapter_search_empty'),
                style: TextStyle(color: AppUi.textSecondary(context)),
              ),
            ),
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
          sliver: SliverList.builder(
            itemCount: itemCount,
            itemBuilder: (context, index) {
              if (embedded != null && embeddedPageIndices != null) {
                final origIndex = embeddedPageIndices[index];
                return KeyedSubtree(
                  key: _rowKeyFor('emb_$origIndex'),
                  child: _buildEmbeddedChapterRow(context, embedded, origIndex),
                );
              }
              final row = normalPageRows![index];
              final identity = row.index >= 0 ? 'file_${row.index}' : 'grp_${row.title}_$index';
              return KeyedSubtree(
                key: _rowKeyFor(identity),
                child: row.index < 0
                    ? _buildGroupHeader(context, row.title)
                    : _buildChapterRow(context, row.index),
              );
            },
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
                    onTap: () {
                      if (!PageJumpThrottle.shared.allow('detail:${sub.hrefPath}')) return;
                      Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => WebDavBookDetailPage(
                          config: widget.config,
                          bookPath: sub.hrefPath,
                          bookName: sub.name,
                        ),
                      ));
                    },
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
}
