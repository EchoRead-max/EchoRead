part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailUi on _WebDavBookDetailPageState {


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
        controller: _chapterScrollController,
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
              Expanded(flex: 2, child: _buildCacheButton(context)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton(
                          style: AppUi.secondaryButton(context),
                          onPressed: _audioFiles.isEmpty ? null : _openPlayer,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(Icons.queue_music_rounded, size: 18),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text('player.playlist'.tr(), maxLines: 1, overflow: TextOverflow.ellipsis),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  AppSectionTitle('webdav.description'.tr()),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _applyState(() => _descExpanded = !_descExpanded),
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
    final total = embedded == null ? 0.0 : _WebDavBookDetailPageState._totalDurationOf(embedded);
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
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              foregroundColor: color,
              side: BorderSide(color: color.withValues(alpha: 0.45)),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onPressed: onPressed,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                downloading
                    ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                    : Icon(fullyCached ? Icons.check_circle_rounded : Icons.download_rounded, size: 18),
                const SizedBox(width: 6),
                Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
              ],
            ),
          ),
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
              flex: 3,
              child: ValueListenableBuilder<WebDavProgress?>(
                valueListenable: _progress,
                builder: (context, progress, _) => ValueListenableBuilder<PlayButtonState>(
                  valueListenable: _playState,
                  builder: (context, state, _) {
                    final (label, icon) = _mainAction(state, progress);
                    // 内部 Row 用 Flexible 给 Text 传递有界宽度：否则 OutlinedButton.icon
                    // 的 Row(min) 给 Text 无限宽度，maxLines/ellipsis 失效直接撑破小屏。
                    return OutlinedButton(
                      key: const ValueKey<String>('detail_bottom_action'),
                      style: AppUi.secondaryButton(context),
                      onPressed: state == PlayButtonState.loading ? null : _onMainAction,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(icon, size: 18),
                          const SizedBox(width: 6),
                          Flexible(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: OutlinedButton(
                key: const ValueKey<String>('detail_bottom_replay'),
                style: AppUi.secondaryButton(context),
                onPressed: () => _play(fromStart: true),
                child: Text('webdav.replay'.tr(), maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
