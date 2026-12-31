part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailChapters on _WebDavBookDetailPageState {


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
    if (!hasDirCover && await _restoreEmbeddedCover() && mounted) _applyState(() {});
    if (!mounted || generation != _chapterGeneration) return;
    final now = WebDavPlayback.nowPlaying();
    final playingKey = now != null && _isSameIdentity(now.identity)
        ? now.filePath
        : _progress.value?.filePath ?? '';
    var probed = 0;
    for (final file in files) {
      if (probed >= _WebDavBookDetailPageState._autoProbeLimit) break;
      final key = _keyOf(file);
      if (_chaptersTried.contains(key)) continue;
      final wanted = files.length == 1 || key == playingKey || (file.contentLength ?? 0) >= _WebDavBookDetailPageState._bigFileBytes;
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
      if (result.chapters.length >= 2) _applyState(() => _chapters[key] = result.chapters);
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
          _applyState(() {});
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
          _applyState(() => _chapters[key] = chapters);
          _syncChapter();
        },
        onChapter: (chapter) async {
          if (!mounted) return;
          // sheet 开着的时候服务器变化可能触发重载、_audioFiles 已换血：打开时
          // 捕获的下标不再对应当前这一集，点击时按文件身份重新定位。
          // WebDavEntry 不重写 ==，重列后旧实例 indexOf 恒为 -1，必须按路径匹配。
          final idx = _audioFiles.indexWhere((entry) => entry.hrefPath == file.hrefPath);
          if (idx < 0 || !mounted) return;
          await _play(fromIndex: idx, position: chapter.startMs / 1000);
          // 装载要走网络：期间用户可能已经退出详情页，_playPosition/_chapterIndex 已释放。
          if (mounted) _syncChapter();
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
                      _buildEpisodeCacheButton(context, file, key, index),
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

  Widget _buildEpisodeCacheButton(BuildContext context, WebDavEntry file, String relPath, int index) {
    final cached = _cachedRelPaths.contains(relPath);
    return IconButton(
      key: ValueKey<String>('detail_episode_cache_$index'),
      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      padding: EdgeInsets.zero,
      iconSize: 20,
      tooltip: cached ? 'webdav.episode_cached'.tr() : 'webdav.episode_uncached'.tr(),
      icon: Icon(
        cached ? Icons.offline_pin_rounded : Icons.download_for_offline_outlined,
        size: 20,
        color: cached ? Theme.of(context).colorScheme.primary : AppUi.textTertiary(context),
      ),
      onPressed: () => unawaited(
        cached ? _deleteEpisodeCache(file) : _cacheSingleEpisode(index),
      ),
    );
  }
}
