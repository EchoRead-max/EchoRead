part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailDiagnostics on _WebDavBookDetailPageState {


  Widget _buildHealthWarning(BuildContext context) {
    final color = AppUi.warning(context);
    final radius = BorderRadius.circular(12);
    final title = _healthScanning
        ? 'webdav.health_scanning'.tr(namedArgs: {'done': '$_healthDone', 'total': '$_healthTotal'})
        : 'webdav.health_suspicious'.tr(namedArgs: {'n': '${_healthIssues.length}'});
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: Material(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: radius,
        child: InkWell(
          key: const ValueKey<String>('detail_health_warning'),
          borderRadius: radius,
          onTap: _healthScanning ? null : () => _showHealthIssues(context),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            // 标题一行、按钮一行：文案再长也只会折行，不会把条挤爆。
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    _healthScanning
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: color),
                          )
                        : Icon(Icons.bug_report_rounded, size: 18, color: color),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color),
                      ),
                    ),
                    if (!_healthScanning) Icon(Icons.chevron_right_rounded, size: 20, color: color),
                  ],
                ),
                if (!_healthScanning)
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 4,
                    runSpacing: 2,
                    children: [
                      TextButton(
                        key: const ValueKey<String>('detail_health_scan'),
                        onPressed: _startHealthScan,
                        child: Text('webdav.health_scan'.tr()),
                      ),
                      TextButton(
                        key: const ValueKey<String>('detail_health_deep'),
                        onPressed: () => _startHealthScan(deep: true),
                        child: Text('webdav.health_deep'.tr()),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 哪几个文件、什么毛病。
  Future<void> _showHealthIssues(BuildContext context) async {
    final issues = _healthIssues;
    final secondary = AppUi.textSecondary(context);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.health_suspicious'.tr(namedArgs: {'n': '${issues.length}'}),
            style: const TextStyle(fontSize: 16)),
        contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final issue in issues)
                      Padding(
                        key: ValueKey<String>('detail_health_issue_${issue.hrefPath}'),
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(
                                text: WebDavPlayback.displayName(issue.name),
                                style: TextStyle(
                                    fontSize: 14, fontWeight: FontWeight.w600, color: AppUi.textPrimary(dialogContext)),
                              ),
                              TextSpan(
                                text: ' · ${issue.reasonKey.tr()}',
                                style: TextStyle(fontSize: 13, color: secondary),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (_healthTruncated)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'webdav.health_truncated'.tr(namedArgs: {'n': '${WebDavAudioHealth.maxFilesPerScan}'}),
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
                ),
              ),
            if (_healthServerIgnoredRange)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'webdav.health_no_range'.tr(),
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              'webdav.health_hint'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 集号体检

  /// 行首的号：文件名里认出集号的用集号（缺了一集时，后面的集不会都往前挪一位）；
  /// 文件名本身就只是这个号的，标题里已经有了，行首留空；没认出集号的书按顺序编；
  /// 认出集号的书里偏偏没写集号的那个，写一横。
  String _rowNumber(int index, WebDavEntry file) {
    final order = _episodeOrder;
    final number = order?.numbers[index];
    if (number == null) return order?.numbered == true ? '—' : '${index + 1}';
    return WebDavPlayback.displayName(file.name) == number.text ? '' : number.text;
  }

  /// 缺集 / 重号 / 乱序：列表上方一条提示，点开看是哪几集。只提醒，不改排序。
  Widget _buildEpisodeWarning(BuildContext context) {
    final order = _episodeOrder!;
    final sortedOnly = _episodeSorted;
    final color = sortedOnly ? Theme.of(context).colorScheme.primary : AppUi.warning(context);
    final parts = [
      if (order.missing.isNotEmpty) 'webdav.episode_missing'.tr(namedArgs: {'n': '${order.missing.length}'}),
      if (order.duplicates.isNotEmpty) 'webdav.episode_duplicates'.tr(namedArgs: {'n': '${order.duplicates.length}'}),
      if (order.outOfOrder.isNotEmpty) 'webdav.episode_out_of_order'.tr(namedArgs: {'n': '${order.outOfOrder.length}'}),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
      child: Material(
        color: AppUi.tint(context, color, 0.14),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: const ValueKey<String>('detail_episode_warning'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => _showEpisodeIssues(context, order),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                sortedOnly ? Icon(Icons.swap_vert_rounded, size: 18, color: color) : Icon(Icons.warning_amber_rounded, size: 18, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    sortedOnly
                        ? 'webdav.episode_sort_applied'.tr()
                        : '${'webdav.episode_anomaly'.tr()} · ${parts.join(' · ')}',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color),
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 20, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 异常详情：缺哪几集、哪几集重号、哪几集排错了位置。
  Future<void> _showEpisodeIssues(BuildContext context, EpisodeOrder order) async {
    final secondary = AppUi.textSecondary(context);
    final sorted = WebDavPrefs.episodeSortOf(widget.bookPath, scopeKey: _scopeKey);
    final rows = <(String, String)>[
      if (order.missing.isNotEmpty)
        ('webdav.episode_missing_list', formatEpisodeNumbers(order.missing)),
      if (order.duplicates.isNotEmpty)
        ('webdav.episode_duplicate_list', formatEpisodeNumbers(order.duplicates)),
      if (order.outOfOrder.isNotEmpty)
        ('webdav.episode_out_of_order_list', formatEpisodeNumbers(order.outOfOrder)),
    ];
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.episode_anomaly'.tr(), style: const TextStyle(fontSize: 16)),
        contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (key, list) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  key.tr(namedArgs: {'list': list}),
                  key: ValueKey<String>('detail_episode_issue_$key'),
                  style: TextStyle(fontSize: 14, height: 1.5, color: AppUi.textPrimary(dialogContext)),
                ),
              ),
            const SizedBox(height: 10),
            Text(
              sorted ? 'webdav.episode_sort_applied'.tr() : 'webdav.episode_anomaly_hint'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: secondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            key: const ValueKey<String>('episode_sort_toggle'),
            onPressed: () async {
              Navigator.of(dialogContext).pop();
              // 写完再刷新：开关落盘是异步的，立刻 _load 会读到旧值。
              await WebDavPrefs.setEpisodeSort(widget.bookPath, !sorted, scopeKey: _scopeKey);
              _load();
            },
            child: Text((sorted ? 'webdav.episode_sort_remove' : 'webdav.episode_sort_apply').tr()),
          ),
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
        ],
      ),
    );
  }
}
