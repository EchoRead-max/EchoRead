part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailCache on _WebDavBookDetailPageState {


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

  Future<void> _cacheWholeBook({int? limit, int? startOverride}) async {
    final files = _audioFiles;
    if (files.isEmpty) return;
    // 离线兜底列表只是已缓存的那几集，不知道整本还有多少；截断列表同样缺角。
    // 都不能在它们上面提交「整本缓存」任务，要求先联网取完整目录。
    final blocked = WebDavBookDetailPage.cacheWholeBookBlocked(offline: _offline, truncated: _truncated);
    if (blocked != null) {
      ToastUtils.showError(context, blocked.tr());
      return;
    }
    final startIndex = startOverride != null && startOverride >= 0 && startOverride < files.length
        ? startOverride
        : WebDavPlayback.cacheStartIndex(widget.config, widget.bookPath, files);
    final end = limit == null ? files.length : math.min(startIndex + limit, files.length);
    final bytes = _bytesBetween(files, startIndex, end);
    // 移动网络下手动缓存：问一句要用多少流量。
    if (!await confirmCellularDownload(context, bytes: bytes) || !mounted) return;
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
    _applyState(() => _cacheTotal = files.length);
    ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
  }

  /// 单集缓存：复用下载队列的 manualSelection 选集机制（断点续传、空间预检、
  /// manifest 合并写全部沿用整本任务的成熟链路），只把目标集放进选集集合。
  Future<void> _cacheSingleEpisode(int index) async {
    final files = _audioFiles;
    if (index < 0 || index >= files.length) return;
    if (_offline) {
      ToastUtils.showError(context, 'webdav.cache_needs_online'.tr());
      return;
    }
    final entry = files[index];
    if (!await confirmCellularDownload(context, bytes: entry.contentLength) || !mounted) return;
    final relPath = entry.relPathUnder(widget.bookPath);
    WebDavCacheManager.downloadBook(
      config: widget.config,
      bookPath: widget.bookPath,
      bookName: widget.bookName,
      files: files,
      manual: true,
      priority: true,
      priorityStartIndex: index,
      manualSelection: {relPath},
      // 列表是完整权威目录时记 total/expected；截断列表只记已缓存条目、不冒充完整。
      authoritativeList: !_truncated,
    );
    _downloading.value = true;
    ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
  }

  Future<void> _deleteEpisodeCache(WebDavEntry file) async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.delete_episode_cache_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    final ok = await WebDavCacheManager.deleteCachedEpisode(
      widget.bookPath,
      file.relPathUnder(widget.bookPath),
      scopeKey: _scopeKey,
    );
    if (!mounted) return;
    if (ok) {
      ToastUtils.showSuccess(context, 'webdav.deleted'.tr());
    } else {
      ToastUtils.showError(context, 'webdav.delete_failed'.tr());
    }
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
}
