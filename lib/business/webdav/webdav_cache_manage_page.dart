import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/player/audio_source_provider.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:just_audio/just_audio.dart' show PlayerState, ProcessingState, SequenceState;

/// 统一缓存管理：书架（WebDAV）与百度网盘缓存在同一窗口分两区展示，
/// 各自逐集展开点播、统计占用与清理；两套缓存树仍各自独立，互不误删。
class WebDavCacheManagePage extends StatefulWidget {
  const WebDavCacheManagePage({super.key, this.embedded = false, this.focusNetdisk = false});

  /// 嵌在五 Tab 主壳里。
  final bool embedded;

  /// 从百度网盘目录页进入时自动定位到网盘缓存分区。
  final bool focusNetdisk;

  @override
  State<WebDavCacheManagePage> createState() => _WebDavCacheManagePageState();
}

/// 网盘一个目录的逐集列表：以权威播放列表为唯一范围/顺序，
/// 缓存状态只是按 fsId 叠加「已缓存 + 本地大小」标记（与 WebDAV 缓存页同口径）。
class _BaiduCachedFolder {
  const _BaiduCachedFolder({
    required this.files,
    required this.cachedSizes,
    required this.partial,
    required this.bytes,
    this.fullFiles,
  });

  /// 缓存页展示的已缓存子集（按权威顺序）。
  final List<BaiduEntry> files;
  final Map<int, int> cachedSizes;
  final bool partial;
  final int bytes;

  /// 在线拿到的完整目录清单（用于点播时映射到完整队列，联网时可继续播未缓存集）。
  final List<BaiduEntry>? fullFiles;
}

/// 一本书展开后的逐集列表：以服务器数据播放列表为唯一顺序，缓存状态只是叠加标记。
class _CachedPlaylist {
  final List<WebDavEntry> files;
  final Map<String, int> cachedSizes;

  /// 服务器目录拿不到（离线退化）时为 true，标明这不是完整清单。
  final bool partialList;

  /// 旧书库（其他服务器）的缓存：只能看文件名，不能用当前配置点播。
  final bool otherScope;

  /// 在线拿到的完整播放清单（用于点播时映射到完整队列，联网时可继续播未缓存集）。
  final List<WebDavEntry>? fullFiles;

  const _CachedPlaylist({
    required this.files,
    required this.cachedSizes,
    this.partialList = false,
    this.otherScope = false,
    this.fullFiles,
  });
}

class _WebDavCacheManagePageState extends State<WebDavCacheManagePage> {
  List<WebDavCachedBook> _books = const [];
  int _totalBytes = 0;
  int _audioBytes = 0;
  int _systemBytes = 0;
  bool _loading = true;
  bool _clearing = false;
  bool _clearingSystem = false;
  bool _clearingBaidu = false;
  int _baiduBytes = 0;
  int _baiduValidBytes = 0;
  List<String> _baiduFolders = const [];
  final Map<String, _BaiduCachedFolder> _baiduExpanded = {};
  final Map<String, int> _baiduExpandGeneration = {};
  final GlobalKey _netdiskAnchor = GlobalKey();
  bool _didFocusNetdisk = false;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  StreamSubscription<BaiduCacheEvent>? _baiduCacheSub;
  Timer? _baiduRefreshTimer;
  Timer? _webdavRefreshTimer;

  /// 展开的书籍（key = dirPath）→ 与数据播放列表统一的逐集清单。
  final Map<String, _CachedPlaylist> _expanded = {};
  final Map<String, bool> _expanding = {};
  final Map<String, int> _expandGeneration = {};

  /// 扫盘代次：缓存事件会连续触发多次 _load，旧的那次晚回来不能覆盖新结果。
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    // 每缓存完一个文件，下载进度就往前走一格；整个任务结束时它可能已经进了「已缓存」列表。
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (!mounted) return;
      if (event.finished) {
        // 任务收尾防抖：cancelAll 会按队列里的书一连连发 finished（取消 20 本
        // 就是 20 个事件），不合并的话会并发跑起 20 次全树扫描。
        _webdavRefreshTimer?.cancel();
        _webdavRefreshTimer = Timer(const Duration(milliseconds: 500), () {
          _webdavRefreshTimer = null;
          if (!mounted) return;
          unawaited(_refreshWebDavCache(event.bookPath, event.scopeKey));
        });
      } else {
        setState(() {});
      }
    });
    _baiduCacheSub = eventBus.on<BaiduCacheEvent>().listen(_onBaiduCacheEvent);
    unawaited(_load());
  }

  @override
  void dispose() {
    _cacheSub?.cancel();
    _baiduCacheSub?.cancel();
    _baiduRefreshTimer?.cancel();
    _baiduRefreshTimer = null;
    _webdavRefreshTimer?.cancel();
    _webdavRefreshTimer = null;
    super.dispose();
  }

  /// 网盘缓存实时刷新：单集落盘事件 500ms 防抖（连续小文件不抖动画），
  /// 人工任务收尾/清理/预算淘汰立即刷新；同时更新顶部统计与展开中的逐集标记。
  void _onBaiduCacheEvent(BaiduCacheEvent event) {
    if (!mounted) return;
    _baiduRefreshTimer?.cancel();
    _baiduRefreshTimer = Timer(
      event.finished ? Duration.zero : const Duration(milliseconds: 500),
      () {
        _baiduRefreshTimer = null;
        if (!mounted) return;
        unawaited(_refreshBaiduCache(event.folderPath));
      },
    );
  }

  /// WebDAV 缓存任务结束后刷新顶部统计，并只重读该书本地缓存记录更新展开
  /// 列表里的「已缓存」标记/大小（不重新请求服务器清单）。
  Future<void> _refreshWebDavCache(String bookPath, String scopeKey) async {
    await _load();
    if (!mounted) return;
    WebDavCachedBook? target;
    for (final b in _books) {
      if (b.bookPath == bookPath && (scopeKey.isEmpty || b.scopeKey == null || b.scopeKey == scopeKey)) {
        target = b;
        break;
      }
    }
    final book = target;
    if (book == null) return;
    final current = _expanded[book.dirPath];
    if (current == null) return;
    try {
      final cached = await WebDavCacheManager.cacheSnapshot(book.bookPath, scopeKey: book.scopeKey);
      final entries = cached?.entries ?? const <WebDavEntry>[];
      final sizes = {for (final e in entries) e.relPathUnder(book.bookPath): e.contentLength ?? 0};
      // 缓存页只展示已缓存的集：被清理/删除的集同步从列表里去掉。
      final visible = current.files
          .where((e) => sizes.containsKey(e.relPathUnder(book.bookPath)))
          .toList();
      if (!mounted || _expanded[book.dirPath] != current) return;
      setState(() => _expanded[book.dirPath] = _CachedPlaylist(
            files: visible,
            cachedSizes: sizes,
            partialList: current.partialList || visible.length < current.files.length,
            otherScope: current.otherScope,
            fullFiles: current.fullFiles,
          ));
    } catch (_) {
      // 刷新失败保留旧标记，下次事件/下拉刷新会再更新。
    }
  }

  Future<void> _refreshBaiduCache(String folderPath) async {
    await _load();
    if (!mounted || folderPath.isEmpty) return;
    await _refreshBaiduFolderCache(folderPath);
  }

  /// 只刷新已展开目录的缓存标记/占用，不重新请求网盘目录清单（避免每个文件
  /// 落盘都打一次在线 API）；目录本身不存在时保持原展开清单不变。
  Future<void> _refreshBaiduFolderCache(String folderPath) async {
    final current = _baiduExpanded[folderPath];
    if (current == null) return;
    final cachedEntries = await BaiduCacheManager.instance.cachedEntriesFor(folderPath);
    final bytes = await BaiduCacheManager.instance.folderSize(folderPath);
    if (!mounted || _baiduExpanded[folderPath] != current) return;
    // 缓存页只展示已缓存的集：新落盘的补进来，被清掉的删掉。
    setState(() => _baiduExpanded[folderPath] = _BaiduCachedFolder(
          files: cachedEntries,
          cachedSizes: {for (final e in cachedEntries) e.fsId: e.size},
          partial: current.partial || cachedEntries.length < current.files.length,
          bytes: bytes,
          fullFiles: current.fullFiles,
        ));
  }

  Future<void> _load({bool forceExpand = false}) async {
    final generation = ++_loadGeneration;
    final books = await WebDavCacheManager.listCachedBooks();
    final shelfBytes = await WebDavCacheManager.cacheBytesBreakdown();
    final audio = shelfBytes.audio;
    final system = shelfBytes.system;
    // 百度缓存一次扫盘拿统计，避免 total/valid/folders 各扫一遍目录树。
    final baidu = await BaiduCacheManager.instance.cacheOverview();
    final baiduBytes = baidu.totalBytes;
    final baiduValidBytes = baidu.validBytes;
    final baiduFolders = baidu.folders;
    if (!mounted || generation != _loadGeneration) return;
    final livePaths = {for (final book in books) book.dirPath};
    final liveBaidu = baiduFolders.toSet();
    setState(() {
      _books = books;
      _audioBytes = audio;
      _systemBytes = system;
      _totalBytes = audio + system;
      _baiduBytes = baiduBytes;
      _baiduValidBytes = baiduValidBytes;
      _baiduFolders = baiduFolders;
      _loading = false;
      // 已删除/被清理的书：同步丢弃展开状态与在途代次，否则同名书再出现时
      // 会拿旧清单展示，或者已在途的旧加载晚到又把列表塞回来。
      _expanded.removeWhere((key, _) => !livePaths.contains(key));
      _expanding.removeWhere((key, _) => !livePaths.contains(key));
      _expandGeneration.removeWhere((key, _) => !livePaths.contains(key));
      _baiduExpanded.removeWhere((key, _) => !liveBaidu.contains(key));
      _baiduExpandGeneration.removeWhere((key, _) => !liveBaidu.contains(key));
    });
    // 默认展开每本缓存书：直接看到每一集音频文件并可点播。
    // 缓存事件连续触发 _load 时只补新书，避免反复列目录；下拉刷新才强制刷新。
    for (final book in books) {
      // 用户手动收起过的书（代次已推进、当前不在展开表里）不要被缓存事件重新展开；
      // 下拉刷新 forceExpand 才强制刷新所有书。
      if (forceExpand ||
          (!_expanded.containsKey(book.dirPath) && (_expandGeneration[book.dirPath] ?? 0) == 0)) {
        unawaited(_ensureExpanded(book, force: forceExpand));
      }
    }
    for (final folder in baiduFolders) {
      if (forceExpand ||
          (!_baiduExpanded.containsKey(folder) && (_baiduExpandGeneration[folder] ?? 0) == 0)) {
        unawaited(_ensureBaiduExpanded(folder, force: forceExpand));
      }
    }
    if (widget.focusNetdisk && !_didFocusNetdisk) {
      _didFocusNetdisk = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _netdiskAnchor.currentContext == null) return;
        Scrollable.ensureVisible(
          _netdiskAnchor.currentContext!,
          duration: const Duration(milliseconds: 250),
          alignment: 0.05,
        );
      });
    }
  }

  Future<void> _ensureBaiduExpanded(String folder, {bool force = false}) async {
    if (!force && (_baiduExpanded.containsKey(folder) || (_baiduExpandGeneration[folder] ?? 0) > 0)) return;
    final generation = (_baiduExpandGeneration[folder] = (_baiduExpandGeneration[folder] ?? 0) + 1);
    // 先展示已校验的本地缓存集（纯本地，秒开），再刷新成权威目录清单。
    final cachedEntries = await BaiduCacheManager.instance.cachedEntriesFor(folder);
    final bytes = await BaiduCacheManager.instance.folderSize(folder);
    if (!mounted || _baiduExpandGeneration[folder] != generation) return;
    setState(() => _baiduExpanded[folder] = _BaiduCachedFolder(
          files: cachedEntries,
          cachedSizes: {for (final e in cachedEntries) e.fsId: e.size},
          partial: true,
          bytes: bytes,
        ));
    try {
      // 与网盘目录页直连播放共用同一份权威清单；只在其上叠加缓存标记。
      // 8s 上限：网盘接口挂住时别让缓存页长期停在「已缓存子集」或等待中。
      final playlist =
          await BaiduPlayback.loadPlaylist(folder, preferOnline: true).timeout(const Duration(seconds: 8));
      if (!mounted || _baiduExpandGeneration[folder] != generation) return;
      final cachedByFs = {for (final e in cachedEntries) e.fsId: e};
      // 只保留已缓存的集（按在线清单顺序）；用本地清单还原的条目，路径/大小以缓存为准。
      final visible = <BaiduEntry>[
        for (final f in playlist.files)
          if (cachedByFs[f.fsId] != null) cachedByFs[f.fsId]!,
      ];
      final seenFs = {for (final f in visible) f.fsId};
      visible.addAll(cachedEntries.where((e) => !seenFs.contains(e.fsId)));
      setState(() => _baiduExpanded[folder] = _BaiduCachedFolder(
            files: visible,
            cachedSizes: {for (final e in cachedEntries) e.fsId: e.size},
            partial: playlist.partial || visible.length != playlist.files.length,
            bytes: bytes,
            fullFiles: playlist.partial ? null : playlist.files,
          ));
    } catch (_) {
      // 离线/目录接口不可达：保留本地缓存集展示。
    }
  }

  Future<void> _toggleExpand(WebDavCachedBook book) async {
    final key = book.dirPath;
    if (_expanded.containsKey(key)) {
      // 递增代次：收起瞬间若有在途加载，别让它的旧结果又把列表展开。
      _expandGeneration[key] = (_expandGeneration[key] ?? 0) + 1;
      setState(() {
        _expanded.remove(key);
        // 一并清掉「加载中」：在途加载会被上面的代次拦下、不再复位 _expanding，
        // 不清的话这一行会永远挂着「加载剧集」卡片。
        _expanding.remove(key);
      });
      return;
    }
    await _ensureExpanded(book, force: true);
  }

  Future<void> _ensureExpanded(WebDavCachedBook book, {bool force = false}) async {
    final key = book.dirPath;
    if (!force && (_expanded.containsKey(key) || (_expanding[key] ?? false))) return;
    final generation = (_expandGeneration[key] = (_expandGeneration[key] ?? 0) + 1);
    if (mounted) setState(() => _expanding[key] = true);
    // 先展示磁盘缓存清单（纯本地扫描，秒开）；在线再异步刷新成服务器完整清单，
    // 避免 NAS 不可达时每本书都卡在 60s 目录超时上。
    _CachedPlaylist data;
    try {
      data = await _loadLocalPlaylist(book);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load local cached episode list failed: $e');
      data = _CachedPlaylist(files: const [], cachedSizes: const {});
    }
    if (!mounted || _expandGeneration[key] != generation) return;
    setState(() {
      _expanded[key] = data;
      _expanding[key] = false;
    });
    final refreshed = await _loadRemotePlaylist(book, data);
    if (refreshed == null || !mounted || _expandGeneration[key] != generation) return;
    setState(() => _expanded[key] = refreshed);
  }

  /// 磁盘缓存快照 → 逐集清单（与在线清单同口径排序，旧书库标记 otherScope）。
  Future<_CachedPlaylist> _loadLocalPlaylist(WebDavCachedBook book) async {
    final scope = book.scopeKey ?? WebDavStore.currentScopeKey;
    final cached = await WebDavCacheManager.cacheSnapshot(book.bookPath, scopeKey: book.scopeKey);
    final cachedEntries = cached?.entries ?? const <WebDavEntry>[];
    final cachedSizes = <String, int>{
      for (final e in cachedEntries) e.relPathUnder(book.bookPath): e.contentLength ?? 0,
    };
    return _CachedPlaylist(
      files: WebDavPlayback.applyEpisodeSort(book.bookPath, cachedEntries, scopeKey: scope),
      cachedSizes: cachedSizes,
      // 完整清单（整本已缓存）可以按整本播放；子集必须标 partial，防止听完判定/
      // 自动缓存把缺角清单当整本。
      partialList: !book.isComplete,
      otherScope: scope != WebDavStore.currentScopeKey,
    );
  }

  /// 在线拉取与书籍详情页/文件夹/继续收听共用的完整清单（带 8s 上限）；
  /// 只保留已缓存的集（按服务器清单顺序），离线/旧书库/不可达返回 null 保留本地清单。
  Future<_CachedPlaylist?> _loadRemotePlaylist(WebDavCachedBook book, _CachedPlaylist fallback) async {
    final scope = book.scopeKey ?? WebDavStore.currentScopeKey;
    if (scope != WebDavStore.currentScopeKey || WebDavNetwork.isOffline) return null;
    final config = WebDavStore.loadConfig();
    if (config == null) return null;
    try {
      final playlist = await WebDavPlayback.loadPlaylist(config, book.bookPath)
          .timeout(const Duration(seconds: 8));
      final visible = playlist.files
          .where((e) => fallback.cachedSizes.containsKey(e.relPathUnder(book.bookPath)))
          .toList();
      if (visible.isEmpty) return null;
      return _CachedPlaylist(
        files: visible,
        cachedSizes: fallback.cachedSizes,
        partialList: playlist.partial || visible.length != playlist.files.length,
        fullFiles: playlist.partial ? null : playlist.files,
      );
    } catch (_) {
      return null;
    }
  }

  /// 点击某一集：复用当前书的播放队列直接 seek；否则用同一份数据播放列表起播。
  /// 已缓存的集由播放侧自动选本地文件，未缓存的集走 WebDAV 流，三处列表下标一致。
  Future<void> _playEpisode(WebDavCachedBook book, _CachedPlaylist data, int index) async {
    if (data.otherScope) {
      _toast('webdav.cache_wrong_scope', error: true);
      return;
    }
    final config = WebDavStore.loadConfig();
    if (config == null || index < 0 || index >= data.files.length) {
      _toast('errors.play_failed', error: true);
      return;
    }
    final scope = book.scopeKey ?? WebDavStore.currentScopeKey;
    final identity = BookIdentity(scopeKey: scope, bookPath: book.bookPath);
    WebDavPlayback.noteUserPlay();
    // 在线且拿到了完整清单：点缓存页里的已缓存集时映射回完整队列的下标，
    // 这样下一集（哪怕未缓存）能正常连播；离线才退回已缓存子集。
    final full = WebDavNetwork.isOffline ? null : data.fullFiles;
    final playFiles = full ?? data.files;
    final targetRel = data.files[index].relPathUnder(book.bookPath);
    var playIndex = full == null
        ? index
        : playFiles.indexWhere((e) => e.relPathUnder(book.bookPath) == targetRel);
    if (playIndex < 0) playIndex = index;
    final partialPlay = full == null ? data.partialList : false;
    if (WebDavPlayback.isPlaying(identity) &&
        WebDavPlayback.canReuseQueue(book.bookPath, playFiles) &&
        player.processingState != ProcessingState.idle) {
      // 与详情页/队列/目录页统一：seekTo/重载 + pause/play + 出声验收 + 失败恢复。
      final switched = await WebDavPlayback.switchToIndex(playIndex);
      if (!switched) {
        _toast('errors.play_failed', error: true);
        return;
      }
    } else {
      final result = await WebDavPlayback.play(
        config: config,
        bookPath: book.bookPath,
        bookName: book.bookName,
        audioFiles: playFiles,
        startIndex: playIndex,
        autoPlay: true,
        partialList: partialPlay,
      );
      if (result != WebDavPlayResult.ok) {
        _toast('errors.play_failed', error: true);
        return;
      }
    }
    if (!mounted) return;
    await openPlayerPage();
  }

  bool _isCurrentPlayingBook(WebDavCachedBook book) {
    final extras = WebDavPlayback.currentItem?.extras;
    // 书库也要比：多个服务器上同路径的书会一起列在这里，只比路径会把
    // 别的书库里那本也标成「正在播放」。
    return extras?['sourceType'] == WebDavPlayback.sourceType &&
        extras?['webdavBookPath'] == book.bookPath &&
        extras?['webdavScopeKey'] == (book.scopeKey ?? WebDavStore.currentScopeKey);
  }

  /// 当前播放集在书目录下的相对路径：缓存页只列缓存子集，播放队列可能是完整
  /// 清单（下标不同），所以高亮按文件身份而不是下标比较。
  String? _webdavCurrentRelPath(WebDavCachedBook book) {
    if (!_isCurrentPlayingBook(book)) return null;
    final path = WebDavPlayback.currentItem?.extras?['webdavFilePath'];
    return path is String && path.isNotEmpty ? path : null;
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

  void _toast(String key, {bool error = false, Map<String, String>? namedArgs}) {
    if (error) {
      ToastUtils.showError(context, key.tr(namedArgs: namedArgs));
    } else {
      ToastUtils.showSuccess(context, key.tr(namedArgs: namedArgs));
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

  // ------------------------------------------------------- 百度网盘缓存分区

  /// 当前正在播的网盘目录（与播放侧 playlistFolder 单一口径）。
  String? _baiduPlayingFolder() =>
      AudioSourceProviders.baidu.isCurrentSource ? BaiduCacheManager.instance.playlistFolder : null;

  void _toggleBaiduExpand(String folder) {
    if (_baiduExpanded.containsKey(folder)) {
      // 递增代次：收起瞬间若有在途加载，别让它的旧结果又把列表展开。
      _baiduExpandGeneration[folder] = (_baiduExpandGeneration[folder] ?? 0) + 1;
      setState(() => _baiduExpanded.remove(folder));
      return;
    }
    unawaited(_ensureBaiduExpanded(folder, force: true));
  }

  /// 点击网盘缓存单集：与网盘目录页共用 BaiduPlayback.playQueue，
  /// 已缓存集由 BaiduStreamAudioSource 读本地文件，断网也能播。
  Future<void> _playBaiduEpisode(String folder, _BaiduCachedFolder data, int index) async {
    if (index < 0 || index >= data.files.length) return;
    try {
      // 在线且拿到了完整目录清单：映射回完整队列的下标（下一集可继续连播）；
      // 离线才用已缓存子集，并带 partial=true（不写整本进度，回网后按 fsId 升级）。
      final full = WebDavNetwork.isOffline ? null : data.fullFiles;
      final playFiles = full ?? data.files;
      final targetFsId = data.files[index].fsId;
      var playIndex = full == null ? index : playFiles.indexWhere((e) => e.fsId == targetFsId);
      if (playIndex < 0) playIndex = index;
      final ok = await BaiduPlayback.playQueue(
        folderPath: folder,
        audio: playFiles,
        index: playIndex,
        partial: full == null ? data.partial : false,
      );
      if (!ok) {
        _toast('errors.play_failed', error: true);
        return;
      }
    } on BaiduAuthRequired {
      _toast('webdav.baidu_need_reauth', error: true);
      return;
    } catch (e) {
      LogUtils.loge('BAIDU', 'cache episode play failed: $e');
      _toast('errors.play_failed', error: true);
      return;
    }
    if (!mounted) return;
    await openPlayerPage();
  }

  Future<void> _clearBaiduFolder(String folder) async {
    if (_baiduPlayingFolder() == folder) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.baidu_cache_clear_book'.tr(), style: const TextStyle(fontSize: 16)),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text('webdav.cancel'.tr())),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('webdav.confirm'.tr(), style: TextStyle(color: AppUi.danger(dialogContext))),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    var ok = false;
    var freed = 0;
    try {
      freed = await BaiduCacheManager.instance.clearFolder(folder);
      ok = true;
    } catch (e) {
      LogUtils.loge('BAIDU', 'clear cached folder failed: $e');
      ok = false;
    }
    if (!mounted) return;
    _toast(
      ok ? 'webdav.baidu_cache_cleared' : 'webdav.delete_failed',
      error: !ok,
      namedArgs: {'n': AppUi.formatBytes(freed)},
    );
    unawaited(_load());
  }

  Future<void> _clearAllBaidu() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.baidu_cache_clear_all'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    if (AudioSourceProviders.baidu.isCurrentSource) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    setState(() => _clearingBaidu = true);
    var ok = false;
    var freed = 0;
    try {
      freed = await BaiduCacheManager.instance.clearAll();
      ok = true;
    } catch (_) {
      ok = false;
    } finally {
      if (mounted) setState(() => _clearingBaidu = false);
    }
    if (!mounted) return;
    _toast(
      ok ? 'webdav.baidu_cache_cleared' : 'webdav.delete_failed',
      error: !ok,
      namedArgs: {'n': AppUi.formatBytes(freed)},
    );
    unawaited(_load());
  }

  int? _baiduCurrentFsId() {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || !tag.id.startsWith('baidu_')) return null;
    return int.tryParse(tag.id.substring('baidu_'.length));
  }

  Widget _buildBaiduSection(BuildContext context) {
    final danger = AppUi.danger(context);
    return Column(
      key: _netdiskAnchor,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 18),
        AppSectionTitle(
          'webdav.cache_netdisk'.tr(),
          trailing: _baiduValidBytes < _baiduBytes
              ? '${_baiduFolders.length} · ${AppUi.formatBytes(_baiduValidBytes)}'
              : '${_baiduFolders.length}',
        ),
        if (_baiduFolders.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: AppCard(
              padding: const EdgeInsets.all(14),
              child: Text('webdav.empty_cache'.tr(),
                  style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context))),
            ),
          )
        else
          for (final folder in _baiduFolders) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _buildBaiduFolderRow(context, folder),
            ),
            _buildBaiduEpisodeList(context, folder),
          ],
        const SizedBox(height: 12),
        OutlinedButton.icon(
          style: AppUi.secondaryButton(context).copyWith(
            foregroundColor: WidgetStatePropertyAll(danger),
            side: WidgetStatePropertyAll(BorderSide(color: danger.withValues(alpha: 0.45))),
          ),
          onPressed: _baiduBytes <= 0 || _clearingBaidu ? null : _clearAllBaidu,
          icon: _clearingBaidu
              ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
              : const Icon(Icons.delete_sweep_outlined, size: 18),
          label: Text('webdav.baidu_cache_clear_all'.tr()),
        ),
      ],
    );
  }

  Widget _buildBaiduFolderRow(BuildContext context, String folder) {
    final danger = AppUi.danger(context);
    final segments = folder.split('/').where((s) => s.isNotEmpty).toList();
    final name = segments.isEmpty ? 'webdav.netdisk'.tr() : segments.last;
    final data = _baiduExpanded[folder];
    final subtitle = '${'webdav.chapter_count'.tr(namedArgs: {'n': '${data?.cachedSizes.length ?? 0}'})} · '
        '${AppUi.formatBytes(data?.bytes ?? 0)}';
    return AppCard(
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      child: Row(
        children: [
          IconButton(
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            tooltip: _baiduExpanded.containsKey(folder)
                ? 'webdav.collapse_episodes'.tr()
                : 'webdav.expand_episodes'.tr(),
            icon: Icon(
              _baiduExpanded.containsKey(folder) ? Icons.expand_less_rounded : Icons.expand_more_rounded,
              color: AppUi.textSecondary(context),
            ),
            onPressed: () => _toggleBaiduExpand(folder),
          ),
          const SizedBox(width: 4),
          AppIconBox(icon: Icons.folder_rounded, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _toggleBaiduExpand(folder),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600,
                          color: AppUi.textPrimary(context))),
                  const SizedBox(height: 3),
                  Text(subtitle, style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context))),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: 'webdav.action_clear_cache'.tr(),
            icon: Icon(Icons.delete_outline_rounded, color: danger),
            onPressed: () => unawaited(_clearBaiduFolder(folder)),
          ),
        ],
      ),
    );
  }

  Widget _buildBaiduEpisodeList(BuildContext context, String folder) {
    final data = _baiduExpanded[folder];
    if (data == null) return const SizedBox.shrink();
    if (data.files.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
        child: AppCard(
          padding: const EdgeInsets.all(14),
          child: Text('webdav.empty_cache'.tr(),
              style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context))),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 10),
      child: AppCard(
        padding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
        child: StreamBuilder<SequenceState?>(
          stream: player.sequenceStateStream,
          initialData: player.sequenceState,
          builder: (context, _) => StreamBuilder<PlayerState>(
            stream: player.playerStateStream,
            initialData: player.playerState,
            builder: (context, stateSnapshot) {
              final playing = stateSnapshot.data?.playing ?? false;
              final currentFsId = _baiduPlayingFolder() == folder ? _baiduCurrentFsId() : null;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Text(
                          'webdav.cached_episodes'.tr(namedArgs: {
                            'cached': '${data.cachedSizes.length}',
                            'total': '${data.files.length}',
                          }),
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600,
                              color: AppUi.textSecondary(context)),
                        ),
                        const Spacer(),
                        Text('webdav.episode_play_hint'.tr(),
                            style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context))),
                      ],
                    ),
                  ),
                  if (data.partial)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text('webdav.baidu_cache_cached_only'.tr(),
                          style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context))),
                    ),
                  for (var i = 0; i < data.files.length; i++)
                    _buildBaiduEpisodeRow(
                      context,
                      folder,
                      data,
                      i,
                      isCurrent: currentFsId != null && currentFsId == data.files[i].fsId,
                      playing: playing,
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildBaiduEpisodeRow(
    BuildContext context,
    String folder,
    _BaiduCachedFolder data,
    int index, {
    required bool isCurrent,
    required bool playing,
  }) {
    final entry = data.files[index];
    final cachedSize = data.cachedSizes[entry.fsId];
    final isCached = cachedSize != null;
    final primary = AppUi.primary(context);
    return InkWell(
      onTap: () => unawaited(_playBaiduEpisode(folder, data, index)),
      borderRadius: BorderRadius.circular(AppUi.radiusSmall),
      child: Container(
        decoration: BoxDecoration(
          color: isCurrent ? primary.withValues(alpha: 0.10) : Colors.transparent,
          borderRadius: BorderRadius.circular(AppUi.radiusSmall),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 30,
              child: Text(
                '${index + 1}'.padLeft(2, '0'),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700,
                    color: isCurrent ? primary : AppUi.textTertiary(context)),
              ),
            ),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14,
                        fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                        color: isCurrent ? primary : AppUi.textPrimary(context)),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isCached
                        ? '${'webdav.episode_cached'.tr()} · ${AppUi.formatBytes(cachedSize)}'
                        : 'webdav.episode_uncached'.tr(),
                    style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context))),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (isCurrent && playing)
              Icon(Icons.graphic_eq_rounded, size: 18, color: primary)
            else if (isCached)
              Icon(Icons.check_circle_rounded, size: 18, color: primary)
            else
              Icon(Icons.cloud_outlined, size: 18, color: AppUi.textTertiary(context)),
          ],
        ),
      ),
    );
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
              onRefresh: () => _load(forceExpand: true),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 32),
                children: [
                  _buildSummary(context),
                  if (_books.isEmpty && downloads.isEmpty && _baiduFolders.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 32),
                      child: AppStateView(icon: Icons.inbox_outlined, message: 'webdav.empty_cache'.tr()),
                    )
                  else ...[
                    // 书架（WebDAV）分区：下载中 + 已缓存书逐集 + 仅清书架缓存。
                    if (_books.isNotEmpty || downloads.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      AppSectionTitle('webdav.cache_shelf'.tr(), trailing: '${_books.length}'),
                      if (downloads.isNotEmpty) ...[
                        const SizedBox(height: 10),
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
                      if (_books.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        for (final book in _books) ...[
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: _buildBookRow(context, book),
                          ),
                          _buildEpisodeList(context, book),
                        ],
                      ],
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
                    // 百度网盘分区：独立缓存树，逐集点播与单独清理，互不误删。
                    _buildBaiduSection(context),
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
                      AppUi.formatBytes(_totalBytes + _baiduBytes),
                      style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${'webdav.total_size'.tr()} · ${'webdav.cache_shelf'.tr()} ${_books.length} / '
                          '${'webdav.cache_netdisk'.tr()} ${_baiduFolders.length}',
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(height: 1, color: AppUi.divider(context)),
          // 两类缓存合计下的直接分层：书架 / 网盘各自独立统计与清理。
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                Icon(Icons.menu_book_rounded, size: 16, color: primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('webdav.cache_shelf'.tr(),
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
                ),
                Text(
                  AppUi.formatBytes(_totalBytes),
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Icon(Icons.cloud_done_outlined, size: 16, color: primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('webdav.cache_netdisk'.tr(),
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
                ),
                Text(
                  AppUi.formatBytes(_baiduBytes),
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Container(height: 1, color: AppUi.divider(context)),
          // 书架分层：音频文件（听书的正身）和系统缓存（封面等可再生资源）分开看、分开清。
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
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              tooltip: _expanded.containsKey(book.dirPath)
                  ? 'webdav.collapse_episodes'.tr()
                  : 'webdav.expand_episodes'.tr(),
              icon: Icon(
                _expanded.containsKey(book.dirPath)
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                color: AppUi.textSecondary(context),
              ),
              onPressed: () => _toggleExpand(book),
            ),
            const SizedBox(width: 4),
            AppIconBox(icon: Icons.menu_book_rounded, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _toggleExpand(book),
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

  /// 逐集音频文件列表：以数据播放列表为顺序，已缓存/未缓存只是行标记。
  Widget _buildEpisodeList(BuildContext context, WebDavCachedBook book) {
    if (_expanding[book.dirPath] == true && !_expanded.containsKey(book.dirPath)) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
        child: AppCard(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              const AppLoadingIndicator(size: 16, strokeWidth: 2),
              const SizedBox(width: 10),
              Text('webdav.loading_episodes'.tr(),
                  style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context))),
            ],
          ),
        ),
      );
    }
    final data = _expanded[book.dirPath];
    if (data == null) return const SizedBox.shrink();
    if (data.files.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 8),
        child: AppCard(
          padding: const EdgeInsets.all(14),
          child: Text('webdav.empty_cache'.tr(),
              style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context))),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 0, AppUi.gutter, 10),
      child: AppCard(
        padding: const EdgeInsets.fromLTRB(14, 6, 10, 6),
        child: StreamBuilder<SequenceState?>(
          stream: player.sequenceStateStream,
          initialData: player.sequenceState,
          builder: (context, _) {
            final currentIsThisBook = _isCurrentPlayingBook(book);
            return StreamBuilder<PlayerState>(
              stream: player.playerStateStream,
              initialData: player.playerState,
              builder: (context, stateSnapshot) {
                final playing = stateSnapshot.data?.playing ?? false;
                final currentRelPath = currentIsThisBook ? _webdavCurrentRelPath(book) : null;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                        children: [
                          Text(
                            'webdav.cached_episodes'.tr(namedArgs: {
                              'cached': '${data.cachedSizes.length}',
                              'total': '${data.files.length}',
                            }),
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600,
                                color: AppUi.textSecondary(context)),
                          ),
                          const Spacer(),
                          Text('webdav.episode_play_hint'.tr(),
                              style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context))),
                        ],
                      ),
                    ),
                    for (var i = 0; i < data.files.length; i++)
                      _buildEpisodeRow(
                        context,
                        book,
                        data,
                        i,
                        isCurrent: currentRelPath != null &&
                            data.files[i].relPathUnder(book.bookPath) == currentRelPath,
                        playing: playing,
                      ),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }

  Widget _buildEpisodeRow(
    BuildContext context,
    WebDavCachedBook book,
    _CachedPlaylist data,
    int index, {
    required bool isCurrent,
    required bool playing,
  }) {
    final file = data.files[index];
    final cachedSize = data.cachedSizes[file.relPathUnder(book.bookPath)];
    final isCached = cachedSize != null;
    final primary = AppUi.primary(context);
    final subtitle = isCached
        ? '${'webdav.episode_cached'.tr()} · ${AppUi.formatBytes(cachedSize)}'
        : 'webdav.episode_uncached'.tr();
    return InkWell(
      onTap: data.otherScope ? null : () => _playEpisode(book, data, index),
      borderRadius: BorderRadius.circular(AppUi.radiusSmall),
      child: Container(
        decoration: BoxDecoration(
          color: isCurrent ? primary.withValues(alpha: 0.10) : Colors.transparent,
          borderRadius: BorderRadius.circular(AppUi.radiusSmall),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        child: Row(
          children: [
            SizedBox(
              width: 30,
              child: Text(
                '${index + 1}'.padLeft(2, '0'),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700,
                    color: isCurrent ? primary : AppUi.textTertiary(context)),
              ),
            ),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14,
                        fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                        color: isCurrent ? primary : AppUi.textPrimary(context)),
                  ),
                  const SizedBox(height: 2),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context))),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (isCurrent && playing)
              Icon(Icons.graphic_eq_rounded, size: 18, color: primary)
            else if (isCached)
              Icon(Icons.check_circle_rounded, size: 18, color: primary)
            else
              Icon(Icons.cloud_outlined, size: 18, color: AppUi.textTertiary(context)),
          ],
        ),
      ),
    );
  }
}
