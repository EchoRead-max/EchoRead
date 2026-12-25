import 'dart:async';

import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_slidable/flutter_slidable.dart';

/// WebDAV 缓存管理：下载中（含等 Wi-Fi / 等网络的）、已缓存的书、占用统计、
/// 单本删除、取消全部、全部清空。
class WebDavCacheManagePage extends StatefulWidget {
  const WebDavCacheManagePage({super.key, this.embedded = false});

  /// 嵌在五 Tab 主壳里。
  final bool embedded;

  @override
  State<WebDavCacheManagePage> createState() => _WebDavCacheManagePageState();
}

class _WebDavCacheManagePageState extends State<WebDavCacheManagePage> {
  List<WebDavCachedBook> _books = const [];
  int _totalBytes = 0;
  int _audioBytes = 0;
  int _systemBytes = 0;
  bool _loading = true;
  bool _clearing = false;
  bool _clearingSystem = false;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;

  /// 扫盘代次：缓存事件会连续触发多次 _load，旧的那次晚回来不能覆盖新结果。
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    // 每缓存完一个文件，下载进度就往前走一格；整个任务结束时它可能已经进了「已缓存」列表。
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (!mounted) return;
      if (event.finished) {
        unawaited(_load());
      } else {
        setState(() {});
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _cacheSub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final books = await WebDavCacheManager.listCachedBooks();
    final audio = await WebDavCacheManager.audioCacheBytes();
    final system = await WebDavCacheManager.systemCacheBytes();
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _books = books;
      _audioBytes = audio;
      _systemBytes = system;
      _totalBytes = audio + system;
      _loading = false;
    });
  }

  /// 只清系统缓存（封面等），音频和书单不动。
  Future<void> _clearSystem() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.clear_system_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearingSystem = true);
    var ok = false;
    try {
      ok = await WebDavCacheManager.deleteSystemCache();
    } catch (_) {
      ok = false;
    } finally {
      // 管理器意外抛异常时也要把按钮恢复可点，不然页面永远卡在「清理中」。
      if (mounted) setState(() => _clearingSystem = false);
    }
    if (!mounted) return;
    _toast(ok ? 'webdav.system_cleared' : 'webdav.delete_failed', error: !ok);
    unawaited(_load());
  }

  Future<void> _deleteBook(WebDavCachedBook book) async {
    // 正在播放的书清了缓存，之后切到没缓存的集会失败，先说一声。
    // 书库身份：目录在 scope 子目录下用目录的 scope，旧版平铺目录按当前书库兼容。
    final identity = BookIdentity(
      scopeKey: book.scopeKey ?? WebDavStore.currentScopeKey,
      bookPath: book.bookPath,
    );
    if (WebDavPlayback.isPlaying(identity)) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    // 误触即删掉几个 GB 的缓存不可恢复：先确认（与详情页口径一致）。
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.clear_book_cache_confirm'.tr(), style: const TextStyle(fontSize: 16)),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text('webdav.cancel'.tr())),
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text('webdav.confirm'.tr())),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // 删除会先停掉这本书的下载、等它真正停下再动手，所以这里不用另外取消。
    var ok = false;
    try {
      ok = await WebDavCacheManager.deleteCachedBook(book);
    } catch (_) {
      ok = false;
    }
    if (!mounted) return;
    _toast(ok ? 'webdav.deleted' : 'webdav.delete_failed', error: !ok);
    unawaited(_load());
  }

  void _toast(String key, {bool error = false}) {
    if (error) {
      ToastUtils.showError(context, key.tr());
    } else {
      ToastUtils.showSuccess(context, key.tr());
    }
  }

  Future<void> _showPlayingBookWarning() => showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: Text('webdav.delete_playing_warning'.tr()),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
          ],
        ),
      );

  void _cancelAll() {
    WebDavCacheManager.cancelAllDownloads();
    _toast('webdav.download_cancelled');
    setState(() {});
  }

  Future<void> _clearAll() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.clear_all_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    if (WebDavPlayback.nowPlaying() != null) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    setState(() => _clearing = true);
    var ok = false;
    try {
      ok = await WebDavCacheManager.deleteAll();
      // 章节缓存是音频的派生物，存在缓存根目录的兄弟目录：清全部时一起清。
      await WebDavChapters.clearAll();
    } catch (_) {
      ok = false;
    } finally {
      // 无论成败都要退出「清理中」，否则清空按钮和 AppBar 图标会一直灰着。
      if (mounted) setState(() => _clearing = false);
    }
    if (!mounted) return;
    _toast(ok ? 'webdav.cleared' : 'webdav.delete_failed', error: !ok);
    unawaited(_load());
  }

  static String _waitText(WebDavDownloadWait wait) => switch (wait) {
        WebDavDownloadWait.wifi => 'webdav.download_waiting_wifi'.tr(),
        WebDavDownloadWait.network => 'webdav.download_waiting_network'.tr(),
        WebDavDownloadWait.turn => 'webdav.download_queued'.tr(),
        WebDavDownloadWait.none => '',
      };

  @override
  Widget build(BuildContext context) {
    final downloads = WebDavCacheManager.activeDownloads();
    final danger = AppUi.danger(context);
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: !widget.embedded,
        toolbarHeight: 64,
        title: Text('webdav.cache_manage'.tr(), style: AppUi.pageTitleStyle(context)),
        actions: [
          if (_books.isNotEmpty || downloads.isNotEmpty)
            IconButton(
              tooltip: 'webdav.clear_all'.tr(),
              icon: Icon(Icons.delete_sweep_outlined, color: danger),
              onPressed: _clearing ? null : _clearAll,
            ),
        ],
      ),
      body: _loading
          ? const Center(child: AppLoadingIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 32),
                children: [
                  _buildSummary(context),
                  if (downloads.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    AppSectionTitle(
                      'webdav.downloading'.tr(),
                      trailing: '${downloads.length}',
                      action: TextButton(
                        onPressed: _cancelAll,
                        child: Text('webdav.cancel_all_downloads'.tr()),
                      ),
                    ),
                    for (final item in downloads)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _buildDownloadRow(context, item),
                      ),
                  ],
                  if (_books.isEmpty && downloads.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 32),
                      child: AppStateView(icon: Icons.inbox_outlined, message: 'webdav.empty_cache'.tr()),
                    )
                  else if (_books.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    AppSectionTitle('webdav.cached_books'.tr(), trailing: '${_books.length}'),
                    for (final book in _books)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: _buildBookRow(context, book),
                      ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      style: AppUi.secondaryButton(context).copyWith(
                        foregroundColor: WidgetStatePropertyAll(danger),
                        side: WidgetStatePropertyAll(BorderSide(color: danger.withValues(alpha: 0.45))),
                      ),
                      onPressed: _clearing ? null : _clearAll,
                      icon: _clearing
                          ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                          : const Icon(Icons.delete_sweep_outlined, size: 18),
                      label: Text('webdav.clear_all'.tr()),
                    ),
                  ],
                ],
              ),
            ),
    );
  }

  Widget _buildSummary(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final danger = AppUi.danger(context);
    return AppCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AppIconBox(icon: Icons.sd_storage_rounded, color: primary),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppUi.formatBytes(_totalBytes),
                      style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${'webdav.total_size'.tr()} · ${'webdav.cached_books'.tr()} ${_books.length}',
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: AppUi.divider(context)),
          // 分层：音频文件（听书的正身）和系统缓存（封面等可再生资源）分开看、分开清。
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                Icon(Icons.graphic_eq_rounded, size: 16, color: primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'webdav.cache_layer_audio'.tr(),
                    style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                  ),
                ),
                Text(
                  AppUi.formatBytes(_audioBytes),
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Icon(Icons.image_outlined, size: 16, color: AppUi.textSecondary(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'webdav.cache_layer_system'.tr(),
                    style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                  ),
                ),
                Text(
                  AppUi.formatBytes(_systemBytes),
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
                const SizedBox(width: 8),
                if (_systemBytes > 0)
                  GestureDetector(
                    onTap: _clearingSystem ? null : _clearSystem,
                    child: _clearingSystem
                        ? const AppLoadingIndicator(size: 14, strokeWidth: 2)
                        : Text(
                            'webdav.system_cache_clear'.tr(),
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: danger),
                          ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Container(height: 1, color: AppUi.divider(context)),
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: InkWell(
              onTap: _pickCacheLimit,
              child: Row(
                children: [
                  Icon(Icons.pie_chart_outline_rounded, size: 16, color: AppUi.textSecondary(context)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'webdav.cache_limit'.tr(),
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                    ),
                  ),
                  Text(
                    _cacheLimitLabel(),
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.chevron_right_rounded, size: 18, color: AppUi.textTertiary(context)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _cacheLimitLabel() {
    final mb = WebDavPrefs.cacheLimitMb;
    return mb <= 0 ? 'webdav.cache_limit_unlimited'.tr() : AppUi.formatBytes(mb * 1024 * 1024);
  }

  Future<void> _pickCacheLimit() async {
    const options = <int>[0, 1024, 2048, 5120, 10240];
    final current = WebDavPrefs.cacheLimitMb;
    final selected = await showAppSheet<int>(
      context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppSheetHeader('webdav.cache_limit'.tr(), subtitle: 'webdav.cache_limit_sub'.tr()),
            for (final mb in options)
              ListTile(
                title: Text(
                  mb <= 0 ? 'webdav.cache_limit_unlimited'.tr() : AppUi.formatBytes(mb * 1024 * 1024),
                  style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(sheetContext)),
                ),
                trailing: current == mb ? Icon(Icons.check_rounded, color: Theme.of(sheetContext).colorScheme.primary) : null,
                onTap: () => Navigator.of(sheetContext).pop(mb),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (selected == null || !mounted) return;
    WebDavPrefs.setCacheLimitMb(selected);
    setState(() {});
    // 选完立刻淘汰超出的部分，用户马上能看到效果。
    await WebDavCacheManager.enforceCacheLimit(force: true);
    if (!mounted) return;
    unawaited(_load());
  }

  Widget _buildDownloadRow(BuildContext context, WebDavDownloadProgress item) {
    final primary = Theme.of(context).colorScheme.primary;
    final waiting = item.isWaiting;
    final accent = waiting ? AppUi.textTertiary(context) : primary;
    final waitText = _waitText(item.waiting);
    return AppCard(
      color: AppUi.tint(context, primary, 0.07),
      padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.bookName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    // 等着的任务进度条停住不动，一眼能看出是「在等」而不是「在传」。
                    value: item.total == 0 ? null : (item.done / item.total).clamp(0.0, 1.0),
                    minHeight: 6,
                    color: accent,
                    backgroundColor: AppUi.seekTrack(context),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '${'webdav.cached_count'.tr()} ${item.done}/${item.total}',
                  style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
                ),
                if (waitText.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Icon(item.waiting == WebDavDownloadWait.turn ? Icons.schedule_rounded : Icons.pause_circle_outline_rounded,
                          size: 13, color: AppUi.warning(context)),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          waitText,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            tooltip: 'webdav.cancel_download'.tr(),
            icon: Icon(Icons.close_rounded, color: AppUi.textSecondary(context)),
            onPressed: () {
              WebDavCacheManager.cancelDownload(item.bookPath);
              setState(() {});
            },
          ),
        ],
      ),
    );
  }

  Widget _buildBookRow(BuildContext context, WebDavCachedBook book) {
    final danger = AppUi.danger(context);
    final subtitle = '${'webdav.chapter_count'.tr(namedArgs: {'n': '${book.fileCount}'})} · ${AppUi.formatBytes(book.totalBytes)}';
    return Slidable(
      key: ValueKey('book_${book.dirPath}'),
      endActionPane: ActionPane(
        motion: const BehindMotion(),
        extentRatio: 0.3,
        children: [
          SlidableAction(
            onPressed: (_) => _deleteBook(book),
            backgroundColor: danger,
            foregroundColor: Colors.white,
            icon: Icons.delete_outline_rounded,
            label: 'webdav.action_clear_cache'.tr(),
          ),
        ],
      ),
      child: AppCard(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Row(
          children: [
            AppIconBox(icon: Icons.menu_book_rounded, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    book.bookName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    book.partialBytes > 0
                        ? '$subtitle · ${'webdav.partial_cached'.tr(namedArgs: {'size': AppUi.formatBytes(book.partialBytes)})}'
                        : subtitle,
                    style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'webdav.action_clear_cache'.tr(),
              icon: Icon(Icons.delete_outline_rounded, color: danger),
              onPressed: () => _deleteBook(book),
            ),
          ],
        ),
      ),
    );
  }
}
