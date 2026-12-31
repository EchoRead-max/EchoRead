import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:echoread/business/utils/page_jump_throttle.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// WebDAV 文件夹视图：逐级浏览目录树，点音频就以所在目录为「书」、从那一集开始播。
///
/// 子目录在页面内切换（不叠新页面），配合面包屑和返回手势往回走。
/// [embedded] 为 true 时嵌在书架页里，没有 Scaffold，由书架页提供迷你播放条。
class WebDavFolderBrowsePage extends StatefulWidget {
  const WebDavFolderBrowsePage({
    super.key,
    required this.config,
    this.embedded = false,
    this.initialPath = '/',
    this.onPathChanged,
  });

  final WebDavConfig config;
  final bool embedded;

  /// 打开时所在的目录（规范路径；根目录传 `/`）。
  final String initialPath;

  /// 当前目录变了。书架页记下来，切到书架视图再切回来时还停在这个目录。
  final ValueChanged<String>? onPathChanged;

  @override
  State<WebDavFolderBrowsePage> createState() => _WebDavFolderBrowsePageState();
}

class _WebDavFolderBrowsePageState extends State<WebDavFolderBrowsePage> {
  /// 这份配置对应的书库隔离键：缓存读写都按它定位。
  String get _scopeKey => WebDavApi(widget.config).scopeKey;

  /// [path] 是不是当前正在播放的书（必须同时比较书库与路径）。
  bool _isPlayingPath(String path) =>
      WebDavPlayback.isPlaying(BookIdentity(scopeKey: _scopeKey, bookPath: path));

  late final String _startPath = widget.initialPath;
  late String _path;

  /// 进下一级之前所在的目录，返回时逐个弹出来。
  final List<String> _history = [];
  List<WebDavEntry> _entries = const [];
  bool _loading = true;
  String? _error;
  int _loadGeneration = 0;
  final ScrollController _crumbScroll = ScrollController();
  StreamSubscription<PlayStatusEvent>? _statusSub;

  /// 子目录（=一本书）的缓存情况：目录 → 已缓存集数。只有缓存过（有清单）的
  /// 目录才有条目，没缓存过的不显示，免得每进一页都给整个目录树发请求。
  final Map<String, int> _cachedCount = {};
  final Set<String> _cachedComplete = {};

  @override
  void initState() {
    super.initState();
    _path = widget.initialPath;
    _scrollCrumbsToEnd();
    // 播放/暂停会让行首的跳条和底色变，列表本身也得跟着重绘。
    _statusSub = eventBus.on<PlayStatusEvent>().listen((_) {
      if (mounted) setState(() {});
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _crumbScroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- 导航

  /// 进入下一级。
  void _open(String path) {
    _history.add(_path);
    _show(path);
  }

  /// 跳到某个祖先目录。之后按「返回」不该再钻回来，所以把来路清掉。
  void _jump(String path) {
    _history.clear();
    _show(path);
  }

  void _show(String path) {
    setState(() {
      _path = path;
      _loading = true;
      _error = null;
    });
    widget.onPathChanged?.call(path);
    _scrollCrumbsToEnd();
    unawaited(_load());
  }

  /// 路径很长时面包屑要滚到最右边，让当前目录露出来。
  void _scrollCrumbsToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_crumbScroll.hasClients) return;
      _crumbScroll.jumpTo(_crumbScroll.position.maxScrollExtent);
    });
  }

  /// 往回一层：进过下一级就回到来时那层，否则回父目录。
  void _goUp() {
    if (_history.isNotEmpty) {
      _show(_history.removeLast());
      return;
    }
    final segments = WebDavHref.split(_path);
    if (segments.isEmpty) return;
    _show(segments.length == 1 ? '/' : '/${segments.take(segments.length - 1).join('/')}');
  }

  Future<void> _load({bool force = false}) async {
    final generation = ++_loadGeneration;
    final path = _path;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await WebDavDirCache.list(WebDavApi(widget.config), path, force: force);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
      _refreshFolderCacheChips();
    } catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _error = e is WebDavException ? e.message : e.toString();
        _loading = false;
      });
    }
  }

  // ---------------------------------------------------------------- 操作

  /// 给子目录补缓存状态（只读各自的清单文件，不发网络请求、不全盘扫磁盘）。
  /// 目录太多（比如书架根目录几百本）就跳过：状态是锦上添花，不值得拖慢页面。
  Future<void> _refreshFolderCacheChips() async {
    // 每次列目录都会触发一次：等待清单期间用户可能已经进到别的目录，
    // 旧目录的结果不能盖到新页面上。
    final generation = _loadGeneration;
    final folders = [for (final entry in _entries) if (entry.isCollection) entry.hrefPath];
    if (folders.isEmpty || folders.length > 60) return;
    final counts = <String, int>{};
    final complete = <String>{};
    for (final folder in folders) {
      final summary = await WebDavCacheManager.cachedManifestCountOf(folder, scopeKey: _scopeKey, verifyDisk: true);
      if (!mounted || generation != _loadGeneration) return;
      if (summary == null || summary.cached <= 0) continue;
      counts[folder] = summary.cached;
      if (summary.isComplete) complete.add(folder);
    }
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _cachedCount
        ..clear()
        ..addAll(counts);
      _cachedComplete
        ..clear()
        ..addAll(complete);
    });
  }

  Future<void> _playFrom(int index) async {
    final localFiles = WebDavPlayback.audioFilesOf(_entries);
    final clicked = index >= 0 && index < localFiles.length ? localFiles[index] : null;
    // 与书架详情 / 继续收听 / 缓存页共用同一份播放列表与排序：
    // 当前目录作为「书」时连同子目录一并合并，再按集号设置重排。
    final loaded = await WebDavPlayback.loadPlaylist(widget.config, _path);
    if (!mounted) return;
    final files = loaded.files;
    if (files.isEmpty) {
      ToastUtils.showError(context, 'webdav.no_audio'.tr());
      return;
    }
    // 当前目录单层下标 → 统一清单下标：按 hrefPath（或相对路径）定位点的那一集。
    var target = clicked == null
        ? index.clamp(0, files.length - 1)
        : files.indexWhere((e) => e.hrefPath == clicked.hrefPath);
    if (target < 0 && clicked != null) {
      final rel = clicked.relPathUnder(_path);
      target = files.indexWhere((e) => e.relPathUnder(_path) == rel);
    }
    if (target < 0) {
      ToastUtils.showError(context, 'errors.play_failed'.tr());
      return;
    }
    final now = WebDavPlayback.nowPlaying();
    // 这个目录已经在播放器里：直接跳到点的那一集。出错后的队列是空的，要重新载入。
    if (now != null && _isPlayingPath(_path) && WebDavPlayback.canReuseQueue(_path, files)) {
      if (player.processingState != ProcessingState.idle) {
        final switched = await WebDavPlayback.switchToIndex(target);
        if (switched) {
          // 快速路径和下面的全新载入一样: 点了就播, 播了就进播放页。
          if (mounted) unawaited(openPlayerPage());
          return;
        }
        // 切集失败（队列已失效等）：别静默停在原地，继续走下面的全新载入。
      }
    }
    final summary = await WebDavCacheManager.cacheSummaryOf(_path, scopeKey: _scopeKey);
    if (!mounted) return;
    final uncached = summary == null ? files.length : math.max(0, files.length - summary.cached);
    if (!await confirmCellularPlayback(context, uncached: uncached) || !mounted) return;
    // 用户明确点播：记录播放意图，清掉睡眠定时留下的「已停下」标记。
    WebDavPlayback.noteUserPlay();
    final result = await WebDavPlayback.play(
      config: widget.config,
      bookPath: _path,
      bookName: _dirName,
      audioFiles: files,
      startIndex: target,
      partialList: loaded.partial,
    );
    if (result == WebDavPlayResult.failed) {
      if (mounted) ToastUtils.showError(context, 'errors.play_failed'.tr());
      return;
    }
    // 点了哪集就播哪集，直接进播放界面。
    if (mounted) unawaited(openPlayerPage());
  }

  /// 缓存这个文件夹。它里面有子文件夹（多碟的书）的话，整本连起来一起缓存。
  /// 先拉完整清单，再填写要缓存的集数，从已缓存到的位置之后按顺序缓存。
  Future<void> _cacheFolder(WebDavEntry folder) async {
    try {
      // 多碟大部头列清单很慢：和书架页「缓存整本」一样挂 60 秒天花板，别让长按
      // 缓存无限期转圈又不可取消。
      final playlist = await WebDavPlayback.listBookPlaylist(widget.config, folder.hrefPath)
          .timeout(WebDavPlayback.listBookTimeout);
      final files = playlist.files;
      if (!mounted) return;
      // 截断/列目录失败/重复路径的清单不能按「整本」缓存，否则会少集。
      if (!playlist.complete) {
        ToastUtils.showError(context, 'webdav.folders_truncated'.tr());
        return;
      }
      if (files.isEmpty) {
        ToastUtils.showError(context, 'webdav.no_audio'.tr());
        return;
      }
      Set<String> cachedPaths = const <String>{};
      try {
        final cached = await WebDavCacheManager.cacheSnapshot(folder.hrefPath, scopeKey: WebDavApi(widget.config).scopeKey);
        cachedPaths = {for (final e in cached?.entries ?? const <WebDavEntry>[]) e.relPathUnder(folder.hrefPath)};
      } catch (_) {}
      if (!mounted) return;
      var lastCachedIndex = -1;
      var cachedCount = 0;
      for (var i = 0; i < files.length; i++) {
        if (cachedPaths.contains(files[i].relPathUnder(folder.hrefPath))) {
          cachedCount++;
          lastCachedIndex = i;
        }
      }
      var start = lastCachedIndex >= 0
          ? lastCachedIndex + 1
          : WebDavPlayback.cacheStartIndex(widget.config, folder.hrefPath, files);
      if (start >= files.length) {
        ToastUtils.showSuccess(context, 'webdav.cache_done'.tr());
        return;
      }
      final count = await showCacheCountSheet(
        context,
        startIndex: start,
        total: files.length,
        cachedCount: cachedCount,
      );
      if (count == null || count <= 0 || !mounted) return;
      final end = math.min(start + count, files.length);
      var bytes = 0;
      var known = true;
      for (var i = start; i < end; i++) {
        final length = files[i].contentLength;
        if (length == null || length <= 0) {
          known = false;
        } else {
          bytes += length;
        }
      }
      // 移动网络下手动缓存：问一句要用多少流量。
      if (!await confirmCellularDownload(context, bytes: known ? bytes : null) || !mounted) return;
      WebDavCacheManager.downloadBook(
        config: widget.config,
        bookPath: folder.hrefPath,
        bookName: folder.name,
        files: files,
        manual: true,
        priorityStartIndex: start,
        limit: count,
      );
      ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
    } catch (e) {
      if (!mounted) return;
      ToastUtils.showError(
        context,
        e is WebDavException
            ? e.message
            : e is TimeoutException
                ? 'webdav.err_timeout'.tr()
                : e.toString(),
      );
    }
  }

  Future<void> _showFolderActions(WebDavEntry folder) async {
    await showAppActionSheet(
      context,
      title: folder.name,
      actions: [
        AppSheetAction(
          icon: Icons.menu_book_outlined,
          label: 'webdav.open_detail'.tr(),
          // 同一个页面类型可能叠好几层（分类 → 子分类 → 书），走原生 push，绕开 GetX 的防重复。
          onTap: () {
            if (!PageJumpThrottle.shared.allow('detail:${folder.hrefPath}')) return;
            Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => WebDavBookDetailPage(
                config: widget.config,
                bookPath: folder.hrefPath,
                bookName: folder.name,
              ),
            ));
          },
        ),
        AppSheetAction(icon: Icons.download_rounded, label: 'webdav.cache_options'.tr(), onTap: () => _cacheFolder(folder)),
      ],
    );
  }

  // ---------------------------------------------------------------- 界面

  String get _dirName => _path == '/' ? 'webdav.root_folder'.tr() : WebDavHref.nameOf(_path);

  List<WebDavEntry> get _visibleEntries => [
        for (final entry in _entries)
          if (entry.isCollection || WebDavPlayback.isAudioEntry(entry)) entry,
      ];

  @override
  Widget build(BuildContext context) {
    // 在起始目录、或者已经回到根目录（从面包屑跳过去的，没有来路可退）时，返回就是离开这一页。
    final canLeave = _history.isEmpty && (_path == _startPath || _path == '/');
    final body = PopScope(
      canPop: canLeave,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _goUp();
      },
      child: Column(
        children: [
          _buildBreadcrumb(context),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
    if (widget.embedded) return body;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(_dirName, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: body,
      bottomNavigationBar: const WebDavMiniPlayer(),
    );
  }

  Widget _buildBreadcrumb(BuildContext context) {
    final segments = WebDavHref.split(_path);
    final canGoUp = _history.isNotEmpty || segments.isNotEmpty;
    // 行高跟随系统字号放大：固定 34 在 2.0x 大字号下会挤爆面包屑文字。
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    final crumbHeight = (34.0 * textScale).clamp(34.0, 72.0).toDouble();
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 6),
      child: Row(
        children: [
          IconButton(
            tooltip: 'webdav.go_up'.tr(),
            visualDensity: VisualDensity.compact,
            onPressed: canGoUp ? _goUp : null,
            icon: Icon(Icons.arrow_upward_rounded, size: 20, color: AppUi.textPrimary(context)),
          ),
          Expanded(
            child: SizedBox(
              height: crumbHeight,
              child: SingleChildScrollView(
                controller: _crumbScroll,
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _buildCrumb(
                      context,
                      'webdav.root_folder'.tr(),
                      _path == '/' ? null : () => _jump('/'),
                    ),
                    for (var i = 0; i < segments.length; i++) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: Icon(Icons.chevron_right_rounded, size: 16, color: AppUi.textTertiary(context)),
                      ),
                      _buildCrumb(
                        context,
                        segments[i],
                        i == segments.length - 1 ? null : () => _jump('/${segments.take(i + 1).join('/')}'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCrumb(BuildContext context, String label, VoidCallback? onTap) {
    final current = onTap == null;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: current ? FontWeight.w700 : FontWeight.w500,
            color: current ? Theme.of(context).colorScheme.primary : AppUi.textSecondary(context),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) return const Center(child: AppLoadingIndicator());
    final error = _error;
    if (error != null) {
      return AppStateView(
        icon: Icons.cloud_off_outlined,
        message: error,
        actionLabel: 'webdav.retry'.tr(),
        onAction: () => _load(force: true),
      );
    }
    final rows = _visibleEntries;
    if (rows.isEmpty) {
      // 空目录也要能下拉刷新。
      return LayoutBuilder(
        builder: (context, constraints) => RefreshIndicator(
          onRefresh: () => _load(force: true),
          child: SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: SizedBox(
              height: constraints.maxHeight,
              child: AppStateView(icon: Icons.folder_open_rounded, message: 'webdav.folder_empty'.tr()),
            ),
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(force: true),
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 110),
        itemCount: rows.length,
        separatorBuilder: (_, _) => const SizedBox(height: 6),
        itemBuilder: (context, index) => _buildRow(context, rows[index]),
      ),
    );
  }

  Widget _buildRow(BuildContext context, WebDavEntry entry) {
    final now = WebDavPlayback.nowPlaying();
    if (entry.isCollection) {
      final cachedCount = _cachedCount[entry.hrefPath];
      final cacheChip = cachedCount == null
          ? null
          : AppChip(
              _cachedComplete.contains(entry.hrefPath)
                  ? 'webdav.cache_done'.tr()
                  : '${'webdav.cached_count'.tr()} $cachedCount',
              color: _cachedComplete.contains(entry.hrefPath) ? AppUi.success(context) : AppUi.warning(context),
            );
      return _buildRowShell(
        context,
        icon: Icons.folder_rounded,
        iconColor: AppUi.folderAccent(context),
        name: entry.name,
        playing: _isPlayingPath(entry.hrefPath) && player.playing,
        highlighted: _isPlayingPath(entry.hrefPath),
        onTap: () => _open(entry.hrefPath),
        onLongPress: () => _showFolderActions(entry),
        trailing: cacheChip != null
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  cacheChip,
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
                ],
              )
            : Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
      );
    }
    final playable = WebDavPlayback.isPlayableEntry(entry);
    // 播放队列已和书架模式统一（含子目录与集号排序），不能再拿单层下标
    // 比 now.fileIndex：按相对路径认当前这一集，高亮才不会错位。
    final playableIndex = _playableIndexOf(entry);
    final isCurrentTrack = playable &&
        _isPlayingPath(_path) &&
        now != null &&
        now.filePath == entry.relPathUnder(_path);
    return _buildRowShell(
      context,
      icon: playable ? Icons.music_note_rounded : Icons.music_off_rounded,
      iconColor: Theme.of(context).colorScheme.primary,
      name: WebDavPlayback.displayName(entry.name),
      dimmed: !playable,
      playing: isCurrentTrack && player.playing,
      highlighted: isCurrentTrack,
      onTap: playable ? () => _playFrom(playableIndex) : null,
      trailing: !playable
          ? AppChip('webdav.unsupported_short'.tr(), color: AppUi.textTertiary(context))
          : entry.contentLength == null
              ? null
              : Text(AppUi.formatBytes(entry.contentLength!), style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context))),
    );
  }

  /// [entry] 在「本目录可播文件」里的下标。
  int _playableIndexOf(WebDavEntry entry) {
    var index = 0;
    for (final candidate in _entries) {
      if (candidate == entry) return index;
      if (WebDavPlayback.isPlayableEntry(candidate)) index++;
    }
    return 0;
  }

  Widget _buildRowShell(
    BuildContext context, {
    required IconData icon,
    required Color iconColor,
    required String name,
    bool playing = false,
    bool highlighted = false,
    bool dimmed = false,
    VoidCallback? onTap,
    VoidCallback? onLongPress,
    Widget? trailing,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    return GestureDetector(
      onLongPress: onLongPress,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppUi.radiusSmall),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          decoration: BoxDecoration(
            color: highlighted ? AppUi.tint(context, primary, 0.09) : AppUi.cardColor(context),
            borderRadius: BorderRadius.circular(AppUi.radiusSmall),
            boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
          ),
          child: Row(
            children: [
              AppIconBox(icon: icon, color: dimmed ? AppUi.textTertiary(context) : iconColor),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    height: 1.3,
                    fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                    color: dimmed ? AppUi.textTertiary(context) : AppUi.textPrimary(context),
                  ),
                ),
              ),
              if (playing) ...[
                const SizedBox(width: 8),
                const PlayingIndicator(playing: true),
              ],
              if (trailing != null) ...[const SizedBox(width: 8), trailing],
            ],
          ),
        ),
      ),
    );
  }
}
