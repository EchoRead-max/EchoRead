part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailPlayback on _WebDavBookDetailPageState {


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
      // switchToIndex = seekTo（队列失效时内部重载）+ pause/play + 出声验收：
      // 失败不能静默，否则用户点了某一集既没跳过去也没提示。
      final switched = await WebDavPlayback.switchToIndex(index, position: position);
      if (!switched) {
        if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
        return false;
      }
      // 内部重载可能耗时（网络），期间页面可能已退出。
      if (mounted) _syncPlayingIndex();
      return true;
    }
    if (!_offline && !await _confirmCellularForPlayback() || !mounted) return false;
    // 截断的书（子文件夹太多没全展开）照常可播，但先明确提示列表不完整。
    if (_truncated) ToastUtils.showError(context, 'webdav.folders_truncated'.tr());
    // 用户明确点播：记录播放意图，清掉睡眠定时留下的「已停下」标记。
    WebDavPlayback.noteUserPlay();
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
}
