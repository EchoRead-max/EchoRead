part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailNotice on _WebDavBookDetailPageState {


  // ---------------------------------------------------------------- 更新提示

  /// 服务器上的更新：先看后台有没有查到过（书架横幅那条），再自己增量查一次。
  /// 查出变化时监控已经把新清单放进目录缓存，重列一遍列表就是新的。
  Future<void> _watchServerChanges(
    int generation, {
    required List<WebDavEntry> top,
    required List<WebDavEntry> files,
    required bool force,
  }) async {
    final monitor = WebDavChangeMonitor.instance;
    final seen = await monitor.takeNotice(widget.config, widget.bookPath);
    if (seen != null && mounted) _showChangeNotice(seen);
    await monitor.observeBook(widget.config, widget.bookPath, top: top, files: files);
    if (!mounted || generation != _loadGeneration) return;
    final change = await monitor.checkBook(widget.config, widget.bookPath, minGap: force ? Duration.zero : null);
    if (!mounted || generation != _loadGeneration || change == null || !change.hasChanges) return;
    final notice = await monitor.takeNotice(widget.config, widget.bookPath);
    if (!mounted || generation != _loadGeneration || notice == null) return;
    _applyState(() => _pendingChange = notice);
    await _load();
  }

  /// 把等着的更新挂出来：新出现的集在重列后的清单里找得到才给「从新一集听」。
  void _applyPendingChange() {
    final notice = _pendingChange;
    if (notice == null || !mounted) return;
    _pendingChange = null;
    _showChangeNotice(notice);
  }

  void _showChangeNotice(WebDavChangeNotice notice) {
    if (!mounted) return;
    _applyState(() => _changeNotice = notice);
  }

  Widget _buildChangeNotice(BuildContext context) {
    // 每次构建都按当前清单现算「新增集」的位置：横幅挂出之后的重载（排序切换、
    // 离线回退、再次换书重列）会整份换血 _audioFiles，缓存的下标会指到别的集
    // （最坏情况越界后被 play 夹到第 0 集，顶着「新一集」的名头放错书）。
    final notice = _changeNotice!;
    final wanted = notice.added.toSet();
    int? first;
    for (var i = 0; i < _audioFiles.length; i++) {
      if (wanted.contains(_audioFiles[i].hrefPath)) {
        first = i;
        break;
      }
    }
    final target = first;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: WebDavChangeNoticeBar(
        notice: notice,
        showTitle: false,
        actionLabel: target == null ? null : 'webdav.change_play_new',
        onAction: target == null ? null : () => _play(fromIndex: target),
        onDismiss: () => _applyState(() => _changeNotice = null),
      ),
    );
  }
}
