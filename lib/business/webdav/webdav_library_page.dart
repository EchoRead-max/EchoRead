import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_category_sheet.dart';
import 'package:echoread/business/webdav/webdav_config_page.dart';
import 'package:echoread/business/webdav/webdav_folder_browse_page.dart';
import 'package:echoread/business/webdav/webdav_history_page.dart';
import 'package:echoread/business/webdav/webdav_listen_ui.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_settings_root_page.dart';
import 'package:echoread/business/webdav/webdav_shelf_filter_sheet.dart';
import 'package:echoread/business/webdav/webdav_shelf_sections.dart';
import 'package:echoread/business/webdav/webdav_stats_page.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/baidu/baidu_folder_page.dart';
import 'package:echoread/business/baidu/baidu_login_page.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/widgets/lunar_weekday_header.dart';
import 'package:echoread/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:echoread/business/utils/page_jump_throttle.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

part 'webdav_library_shelf_builders.dart';
part 'webdav_library_result_builders.dart';
part 'webdav_library_tiles.dart';

/// WebDAV 书架页（配置过服务器后就是 App 的首页）。
///
/// 「书架」：自动发现两级的书——一级目录里有音频就是一本书，否则它的子文件夹各是一本——
/// 按一级目录分组。扫描结果存在本地，下次打开先显示上次的，再后台增量刷新。
/// 「文件夹」：目录树逐级浏览。
class WebDavLibraryPage extends StatefulWidget {
  const WebDavLibraryPage({
    super.key,
    this.embedded = false,
    this.activeListenable,
  });

  /// 嵌在五 Tab 主壳里：不重复显示迷你播放条/历史/统计/设置入口。
  final bool embedded;

  /// 书架 Tab 是否在前台。五 Tab 用 IndexedStack 保活，不可见时若还每 5 秒
  /// setState，整页会白重建（不绘制）——耗电且无收益。由主壳传入后，
  /// 不可见即停掉播放节拍，切回来立刻补一次刷新。
  final ValueListenable<bool>? activeListenable;

  @override
  State<WebDavLibraryPage> createState() => _WebDavLibraryPageState();
}

class _WebDavLibraryPageState extends State<WebDavLibraryPage> {
  static const String _keyViewMode = 'webdav_view_mode';

  /// 一级目录超过这个数就不逐个下钻确认。每个目录都要单独发一次请求，经网盘代理一次
  /// 一两秒，几百个会扫上很久；这种结构直接把一级目录都当书，详情页发现没音频会提示
  /// 去文件夹视图。
  static const int _maxDrillDown = 40;
  static const int _scanConcurrency = 6;

  WebDavConfig? _config;
  late bool _folderView;
  bool _loading = false;
  bool _searching = false;

  /// 书架是上次扫描的结果、而且这次没扫下来。只在扫描失败时才亮，
  /// 启动时「先显示上次的结果、后台重扫」不算。
  bool _stale = false;
  bool _restoredFromDisk = false;
  int _scanDone = 0;
  int _scanTotal = 0;

  /// 第一次扫描就失败、又没有可显示的书架时的原因。
  String? _error;
  List<ShelfBook> _books = const [];

  /// 一级目录 → `book` / `cat`。记住以后，书架每次刷新只需给分类目录发请求。
  final Map<String, String> _topKinds = {};
  String _filter = '';

  /// 搜索框控制器：只用于「一键清空」同步清掉输入框里的文字。
  final _searchController = TextEditingController();

  /// 书架筛选单一状态（状态 + 分类 + 排序）：底部筛选抽屉（T018）改动即
  /// 时回调到这里，书架刷新不再依赖零散 chips。
  ShelfFilterState _shelfFilterState = const ShelfFilterState();

  /// 置顶的书（最新收藏的在前），书架最上面单独一个分区。
  List<String> _favorites = const [];

  /// 上次在文件夹视图停到的目录，切到书架再切回来时还停在那儿。
  String _folderPath = '/';

  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  Timer? _playingTicker;
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  /// 书架 Tab 是否在前台（未传 activeListenable 的独立用法恒为 true）。
  bool _tabActive = true;

  /// 正在列目录、还没进下载队列的书，防止重复点「缓存」。
  final Set<String> _pendingDownloads = {};

  /// 续听卡片正在备清单的「最新点击胜出」令牌：列目录要等网络，
  /// 期间用户改点别的书，旧的那次完成后作废（不吞新点击、不发旧 toast）。
  int _continuingToken = 0;

  /// 书架扫描的代次：换服务器/重新扫描后，上一轮还在飞的请求不能把旧书塞进新书库。
  int _scanGeneration = 0;

  /// 缓存统计的代次：缓存事件可能连续触发多次扫描，旧结果不能覆盖新结果。
  int _cacheCountsGeneration = 0;

  // 行数据缓存：build 里不重复读 SharedPreferences + 解析 JSON。
  final Map<String, WebDavProgress?> _progressCache = {};
  final Map<String, WebDavMeta?> _metaCache = {};
  final Map<String, int> _cacheCountMap = {};

  /// 上一拍「正在播」的书，和刚让出这个位置的那本（补读口径见 [_refreshRowCaches]）。
  String? _lastNowPath;
  String? _trailingNowPath;

  /// 整本都缓存好了的书。
  final Set<String> _cacheComplete = {};
  Map<String, String>? _lastPlaying;
  WebDavProgress? _lastProgress;

  /// 播放器当前是否在播：前后台切换回来时据此恢复 5 秒刷新节拍。
  bool _playing = false;

  /// 当前书库隔离键；没有配置时为空（旧数据兼容）。
  String get _scopeKey {
    final config = _config;
    return config == null
        ? WebDavStore.currentScopeKey
        : WebDavApi(config).scopeKey;
  }

  /// 书架上这本书的身份（当前书库 + 路径）。
  BookIdentity _identityOf(String bookPath) =>
      BookIdentity(scopeKey: _scopeKey, bookPath: bookPath);

  /// [bookPath] 这本书是不是播放器里当前那一本（同路径不同书库不算）。
  bool _isCurrentBook(String bookPath) =>
      WebDavPlayback.isPlaying(_identityOf(bookPath));

  @override
  void initState() {
    super.initState();
    _folderView = SPUtils.prefs?.getString(_keyViewMode) == 'folders';
    _favorites = WebDavStore.loadFavorites();
    // 首屏网关保证走到这里时一定已配置过 WebDAV。
    _config = WebDavStore.loadConfig();
    _restoreShelf();
    unawaited(_refreshCacheCounts());
    unawaited(_scanBooks());
    // 先确定这个 Tab 是否在前台再起播放刷新节拍：顺序反了的话，启动时不在书架
    // Tab（activeListenable=false）也会先建出 5 秒 Timer.periodic，且之后没人来
    // 取消，后台白白每 5 秒唤醒一次 isolate。
    _tabActive = widget.activeListenable?.value ?? true;
    _syncPlayingTicker(player.playing);
    widget.activeListenable?.addListener(_onActiveChanged);
    AppLifecycle.notifier.addListener(_onAppLifecycleChanged);
    _statusSub = eventBus.on<PlayStatusEvent>().listen((event) {
      final playing = event.state == PlayButtonState.playing;
      _syncPlayingTicker(playing);
      if (!playing) _refreshSoon();
    });
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (!mounted) return;
      // 别的书库同路径书的下载进度不能点亮当前书架的缓存角标。
      final scope = _config == null ? null : WebDavApi(_config!).scopeKey;
      if (event.scopeKey.isNotEmpty && scope != null && event.scopeKey != scope) {
        return;
      }
      if (event.finished) {
        unawaited(_refreshCacheCounts());
      } else {
        setState(() => _cacheCountMap[event.bookPath] = event.done);
      }
    });
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _cacheSub?.cancel();
    _playingTicker?.cancel();
    widget.activeListenable?.removeListener(_onActiveChanged);
    _searchController.dispose();
    AppLifecycle.notifier.removeListener(_onAppLifecycleChanged);
    super.dispose();
  }

  // ---------------------------------------------------------- 行数据刷新

  /// 播放中每 5 秒、以及每次回到这一页时刷新进度/封面。两秒内不重复刷新。
  /// 锁屏/切走后界面看不到：定时器要真正停掉（不是回调里判断一下就让它空转），
  /// 回来（resumed）时立刻补一次刷新再恢复节拍。
  void _syncPlayingTicker(bool playing) {
    _playing = playing;
    if (playing && _tabActive && !AppLifecycle.backgrounded) {
      _playingTicker ??= Timer.periodic(
        const Duration(seconds: 5),
        (_) => _refreshSoon(),
      );
    } else {
      _playingTicker?.cancel();
      _playingTicker = null;
    }
  }

  void _onAppLifecycleChanged() {
    if (!mounted) return;
    _syncPlayingTicker(_playing);
    if (!AppLifecycle.backgrounded) _refreshSoon();
  }

  void _refreshSoon() {
    if (!mounted) return;
    if (AppLifecycle.backgrounded) return;
    if (!_tabActive) return;
    if (DateTime.now().difference(_lastRefresh).inSeconds < 2) return;
    _refreshRowCaches();
  }

  /// 切到/切走书架 Tab：不可见停节拍，切回来补一次刷新再恢复。
  void _onActiveChanged() {
    final active = widget.activeListenable?.value ?? true;
    if (active == _tabActive) return;
    _tabActive = active;
    _syncPlayingTicker(_playing);
    if (active) _refreshSoon();
  }

  @override
  void didUpdateWidget(covariant WebDavLibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeListenable != widget.activeListenable) {
      oldWidget.activeListenable?.removeListener(_onActiveChanged);
      _tabActive = widget.activeListenable?.value ?? true;
      widget.activeListenable?.addListener(_onActiveChanged);
      _syncPlayingTicker(_playing);
    }
  }

  void _refreshRowCaches({bool full = false}) {
    if (!mounted) return;
    _lastRefresh = DateTime.now();
    final paths = {for (final book in _books) book.path};
    if (full) {
      _progressCache.clear();
      _trailingNowPath = null;
    }
    // 播放中每 5 秒只重读「正在播 / 上次播」这两本；几百本书每 5 秒全量读
    // SharedPreferences + 解 JSON 会白白卡主线程。切书/详情页返回等会走 full。
    for (final book in _books) {
      if (full || !_progressCache.containsKey(book.path)) {
        _progressCache[book.path] = WebDavStore.loadProgress(book.path);
      }
    }
    _progressCache.removeWhere((path, _) => !paths.contains(path));
    // 元数据很少变：只给新书补一次。播放中每 5 秒重建整张表的话，几百本书
    // 就是每 5 秒几百次 SharedPreferences 读取 + JSON 解析，纯浪费。
    // 详情页可能改元数据，_push 返回时会清掉重读。
    for (final book in _books) {
      _metaCache.putIfAbsent(
        book.path,
        () => WebDavMetadata.display(book.path, book.name),
      );
    }
    _metaCache.removeWhere((path, _) => !paths.contains(path));
    // 正在播的那本进度每秒都在变：每次刷新都补读，不管 full 不 full。
    final now = WebDavPlayback.nowPlaying();
    final nowPath = now != null && now.bookPath.isNotEmpty
        ? now.bookPath
        : null;
    // 刚让出「正在播」的那本（听完/切书）最后一次落盘可能晚到：之后每拍也补读。
    // 「继续收听」直接读行缓存，不补的话刚听完的书会带着旧进度留到下一次 full。
    if (nowPath != _lastNowPath) {
      _trailingNowPath = _lastNowPath;
      _lastNowPath = nowPath;
    }
    final trailing = _trailingNowPath;
    if (trailing != null && trailing != nowPath && paths.contains(trailing)) {
      _progressCache[trailing] = WebDavStore.loadProgress(trailing);
    }
    if (nowPath != null && paths.contains(nowPath)) {
      _progressCache[nowPath] = WebDavStore.loadProgress(nowPath);
    }
    final last = WebDavStore.loadLastPlaying();
    final bookPath = last?['bookPath'];
    // 上次在听的那本，进度可能刚被暂停/睡眠定时落盘：即使不是 full 也补读一次。
    if (bookPath != null && paths.contains(bookPath)) {
      _progressCache[bookPath] = WebDavStore.loadProgress(bookPath);
    }
    _lastPlaying = last;
    // 上次在听的书可能已经不在书架上了：睡眠提示仍要能读它的进度（旧行为）。
    _lastProgress = bookPath == null
        ? null
        : (_progressCache[bookPath] ?? WebDavStore.loadProgress(bookPath));
    setState(() {});
  }

  Future<void> _refreshCacheCounts() async {
    final generation = ++_cacheCountsGeneration;
    final cached = await WebDavCacheManager.listCachedBooks();
    if (!mounted || generation != _cacheCountsGeneration) return;
    // 只统计当前书库名下的缓存；没迁走的旧版平铺目录（scopeKey 为空）照算，
    // 别的书库的缓存数不串到当前书架的角标上。
    final config = _config;
    final scope = config == null ? null : WebDavApi(config).scopeKey;
    final mine = scope == null
        ? cached
        : cached
              .where((book) => book.scopeKey == null || book.scopeKey == scope)
              .toList();
    setState(() {
      _cacheCountMap
        ..clear()
        ..addAll({for (final book in mine) book.bookPath: book.fileCount});
      _cacheComplete
        ..clear()
        ..addAll({
          for (final book in mine)
            if (book.isComplete) book.bookPath,
        });
    });
  }

  // ---------------------------------------------------------- 书架扫描

  void _restoreShelf() {
    final json = WebDavStore.loadShelf();
    if (json == null || json.isEmpty) return;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return;
      final books = decoded['books'];
      if (books is! List) return;
      final restored = <ShelfBook>[];
      for (final item in books) {
        final book = ShelfBook.fromJson(item);
        if (book != null) restored.add(book);
      }
      final tops = decoded['top'];
      if (tops is Map) {
        tops.forEach((key, value) {
          if (key is String && value is String) _topKinds[key] = value;
        });
      }
      _books = restored;
      _restoredFromDisk = restored.isNotEmpty;
      _refreshRowCaches(full: true);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'restore shelf failed: $e');
    }
  }

  Future<void> _scanBooks({bool force = false}) async {
    final config = _config;
    if (config == null) return;
    // 每次扫描一个代次：换服务器/下拉刷新后，上一轮还在飞的请求不能把旧书塞进
    // 新书库，更不能用新书库的键把旧服务器的书架存下来。
    final generation = ++_scanGeneration;
    setState(() {
      _loading = true;
      _error = null;
      _scanDone = 0;
      _scanTotal = 0;
    });
    try {
      final api = WebDavApi(config);
      final root = await WebDavDirCache.list(api, '/', force: force);
      if (!mounted || generation != _scanGeneration) return;
      final topDirs = root
          .where((entry) => entry.isCollection)
          .toList(growable: false);
      setState(() => _scanTotal = topDirs.length);
      final books = <ShelfBook>[];
      final kinds = <String, String>{};

      if (topDirs.length > _maxDrillDown) {
        for (final top in topDirs) {
          books.add(
            ShelfBook(path: top.hrefPath, name: top.name, section: top.name),
          );
        }
      } else {
        var next = 0;
        Future<void> worker() async {
          while (true) {
            if (generation != _scanGeneration) return;
            final index = next++;
            if (index >= topDirs.length) break;
            final top = topDirs[index];
            final resolved = await _resolveTop(api, top, force: force);
            if (generation != _scanGeneration) return;
            books.addAll(resolved.$1);
            kinds[top.hrefPath] = resolved.$2;
            if (mounted) setState(() => _scanDone++);
          }
        }

        await Future.wait([
          for (var i = 0; i < _scanConcurrency; i++) worker(),
        ]);
      }
      if (!mounted || generation != _scanGeneration) return;
      books.sort(_compareBooks);
      setState(() {
        _books = books;
        _topKinds
          ..clear()
          ..addAll(kinds);
        _loading = false;
        _stale = false;
        _restoredFromDisk = false;
      });
      _refreshRowCaches(full: true);
      // 主动下拉刷新（force）时同时清掉「目录里无封面」的负缓存：用户刚往
      // 服务器传了封面再下拉，应该立刻重查目录而不是继续沿用旧的 noCover。
      BookCover.resetFailures(
        scopeKey: WebDavApi(config).scopeKey,
        clearNoCover: force,
      );
      WebDavStore.saveShelf(
        jsonEncode({
          'at': DateTime.now().toIso8601String(),
          'top': kinds,
          'books': books.map((book) => book.toJson()).toList(),
        }),
      );
    } catch (e) {
      if (!mounted || generation != _scanGeneration) return;
      setState(() {
        _loading = false;
        _stale = _restoredFromDisk && _books.isNotEmpty;
        if (_books.isEmpty) {
          _error = e is WebDavException ? e.message : e.toString();
        }
      });
    }
  }

  /// 弄清一个一级目录是「书」还是「分类」，返回（它下面的书, 类型）。
  Future<(List<ShelfBook>, String)> _resolveTop(
    WebDavApi api,
    WebDavEntry top, {
    required bool force,
  }) async {
    final known = _topKinds[top.hrefPath];
    // 上次确认是书的不再列目录：书架每次刷新只给分类目录发请求。
    if (known == 'book' && !force) return (_booksOf(top, [top]), 'book');
    try {
      final children = await WebDavDirCache.list(
        api,
        top.hrefPath,
        force: force,
      );
      if (children.any(WebDavPlayback.isAudioEntry)) {
        return (_booksOf(top, [top]), 'book');
      }
      return (
        _booksOf(top, children.where((child) => child.isCollection)),
        'cat',
      );
    } on WebDavException {
      // 这个目录这次列不出来：沿用上次的判定和上次扫到的书，不让一个分类拖垮整个书架。
      final previous = [
        for (final book in _books)
          if (book.section == top.name && book.path != top.hrefPath) book,
      ];
      if (known == 'cat' || (known == null && previous.isNotEmpty)) {
        return (previous, 'cat');
      }
      return (_booksOf(top, [top]), 'book');
    }
  }

  static List<ShelfBook> _booksOf(
    WebDavEntry top,
    Iterable<WebDavEntry> entries,
  ) {
    return [
      for (final entry in entries)
        ShelfBook(path: entry.hrefPath, name: entry.name, section: top.name),
    ];
  }

  static int _compareBooks(ShelfBook a, ShelfBook b) {
    final bySection = WebDavApi.compareNatural(a.section, b.section);
    return bySection != 0
        ? bySection
        : WebDavApi.compareNatural(a.name, b.name);
  }

  // ---------------------------------------------------------- 过滤 / 排序

  /// 搜索才走平铺结果区；筛选抽屉的状态/分类/排序留在分节书架内生效（T021）。
  bool get _isSearching => _filter.trim().isNotEmpty;

  String _titleOf(ShelfBook book) {
    final title = _metaCache[book.path]?.title ?? '';
    return title.isNotEmpty ? title : book.name;
  }

  List<ShelfBook> _filtered() {
    final keyword = _filter.trim().toLowerCase();
    var list = _books;
    if (keyword.isNotEmpty) {
      list = [
        for (final book in _books)
          if (_matches(book, keyword)) book,
      ];
    }
    // 状态/分类筛选与搜索 AND 叠加：统一走 T002 的纯函数，查表回调注入
    // 行缓存，口径与分节书架（T020）保持一致。
    list = [
      for (final book in list)
        if (shelfFilterMatches(
          book,
          _shelfFilterState,
          progressOf: (path) => _progressCache[path],
          offlineOf: (path) => _cacheComplete.contains(path),
          categoryOf: WebDavStore.categoryOf,
        ))
          book,
    ];
    if (_shelfFilterState.sortByRecent) {
      list = [...list]..sort((a, b) => _lastPlayedTs(b) - _lastPlayedTs(a));
    }
    return list;
  }

  bool _matches(ShelfBook book, String keyword) {
    if (book.name.toLowerCase().contains(keyword)) return true;
    final meta = _metaCache[book.path];
    return (meta?.title ?? '').toLowerCase().contains(keyword) ||
        (meta?.author ?? '').toLowerCase().contains(keyword);
  }

  int _lastPlayedTs(ShelfBook book) {
    return DateTime.tryParse(_progressCache[book.path]?.updatedAt ?? '')
            ?.millisecondsSinceEpoch ??
        0;
  }

  // ---------------------------------------------------------- 重复书

  /// 认出来「书名+作者」相同的不止一份的书：key → 这几份书。
  /// 路径不同但书是同一本（换过源、整理过两版）的书架常见这样。
  // ---------------------------------------------------------- 操作

  Future<void> _push(Widget page) async {
    if (page is Player) {
      await openPlayerPage();
    } else {
      await Get.to<void>(() => page);
    }
    // 详情页里可能改了元数据/封面/进度，回来重读一次（行缓存里只补新书）。
    _metaCache.clear();
    _refreshRowCaches(full: true);
    unawaited(_refreshCacheCounts());
  }

  void _openHistory() {
    final config = _config;
    if (config == null) return;
    unawaited(Get.to<void>(() => WebDavHistoryPage(config: config)));
  }

  Future<void> _openSettings() async {
    final previousConfig = _config;
    final previousScope = previousConfig == null
        ? null
        : WebDavApi(previousConfig).scopeKey;
    // 设置根页：服务器连接等各子页都从这里进，返回后统一核对配置/作用域。
    await Get.to<void>(() => const WebDavSettingsPage());
    if (!mounted) return;
    _config = WebDavStore.loadConfig();
    if (_config == null) {
      // 解除了 WebDAV 配置：首屏网关会自动切到 WebDAV 配置页（不需要登录页）。
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
      return;
    }
    if (previousScope != WebDavApi(_config!).scopeKey) {
      // 服务器、根路径或账号变了：目录缓存和旧书架都不能用了。
      // 收藏、进度、元数据都是按书库隔离的，内存里的旧值也要一起作废。
      WebDavDirCache.clear();
      _topKinds.clear();
      _folderPath = '/';
      _favorites = WebDavStore.loadFavorites();
      _progressCache.clear();
      _metaCache.clear();
      _lastPlaying = null;
      _lastProgress = null;
      setState(() {
        _books = const [];
        _stale = false;
        _restoredFromDisk = false;
      });
    }
    unawaited(_scanBooks(force: true));
  }

  Future<void> _openBook(ShelfBook book) async {
    final config = _config;
    if (config == null) return;
    if (!PageJumpThrottle.shared.allow('detail:${book.path}')) return;
    await _push(
      WebDavBookDetailPage(
        config: config,
        bookPath: book.path,
        bookName: book.name,
      ),
    );
  }

  /// 继续收听某本书：已经在播放器里就直接播，否则备好清单重新载入。
  /// 继续收听行（T016）的播放钮也走这里，续播口径与旧版大卡一致。
  ///
  /// 换书互斥用「最新点击胜出」：列清单要几秒到几十秒，期间用户改点别的书
  /// 是常见操作——旧的那次完成后直接作废（不发 toast、不进播放页），
  /// 不能像旧版那样直接吞掉新点击（表现为「点不动、播放不了」）。
  Future<void> _continueBook(String bookPath, String bookName) async {
    final config = _config;
    if (config == null || bookPath.isEmpty) return;
    final token = ++_continuingToken;
    try {
      final loaded = WebDavPlayback.nowPlaying();
      // 出错后的队列是空的，不能直接 play，要走下面重新载入。
      if (loaded != null &&
          _isCurrentBook(bookPath) &&
          player.processingState != ProcessingState.idle) {
        // 播到末尾（completed）时 play() 是空操作：回卷到开头重播。
        if (player.processingState == ProcessingState.completed) {
          await PlaybackRouter.replayCurrent();
        } else {
          final finished =
              WebDavStore.loadProgress(
                bookPath,
                scopeKey: WebDavApi(config).scopeKey,
              )?.isFinished ==
              true;
          final targetIndex = loaded.fileIndex;
          final targetPosition = finished
              ? 0.0
              : player.position.inMilliseconds / 1000.0;
          // 统一走 switchToIndex：seek/重载 + pause/play + 出声验收 + 失败恢复；
          // 已听完的书从第 1 集 0 秒重新开始。
          final switched = await WebDavPlayback.switchToIndex(
            finished ? 0 : targetIndex,
            position: targetPosition,
          );
          if (!mounted || token != _continuingToken) return;
          if (!switched) {
            ToastUtils.showError(context, 'webdav.play_failed'.tr());
            return;
          }
        }
        if (!mounted || token != _continuingToken) return;
        await _push(const Player());
        return;
      }
      final prepared = await WebDavPlayback.prepareResume(config, bookPath);
      if (!mounted || token != _continuingToken) return;
      if (prepared.files.isEmpty) {
        ToastUtils.showError(context, 'webdav.no_audio'.tr());
        return;
      }
      // 移动网络下、这本书还有没缓存的集：先问一句再放。
      if (!await confirmCellularPlayback(
        context,
        uncached: prepared.files.length - prepared.cachedCount,
      )) {
        return;
      }
      if (!mounted || token != _continuingToken) return;
      // 用户明确点播：记录播放意图，清掉睡眠定时留下的「已停下」标记。
      WebDavPlayback.noteUserPlay();
      final result = await WebDavPlayback.play(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        audioFiles: prepared.files,
        resume: true,
        partialList: prepared.partial,
        // prepareResume 用缓存兜底时，清单是从缓存目录重建的（不带 ETag/LM）：
        // 不加这句，在线时会被判成 UNKNOWN 而回退网络流——整本缓存白下、
        // 还吃流量，与启动续播（走本地文件）不一致。
        preferLocalCache: prepared.usedCache,
      );
      if (!mounted || token != _continuingToken) return;
      // 失败不能静默：加载出错（404/解码失败/超时）要让用户看见并知道可重试。
      if (result == WebDavPlayResult.failed) {
        if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
        return;
      }
      if (result != WebDavPlayResult.ok || !mounted) return;
      if (prepared.usedCache && !WebDavNetwork.isOffline) {
        // 缓存完整也可能是旧的：起播后后台对一次服务器清单。
        unawaited(WebDavPlayback.revalidateCacheResume(config, bookPath));
      }
      _refreshRowCaches();
      await _push(const Player());
    } catch (e) {
      if (!mounted || token != _continuingToken) return;
      ToastUtils.showError(
        context,
        e is WebDavException ? e.message : 'webdav.play_failed'.tr(),
      );
    }
  }

  /// 睡眠定时停下来的那一次：回到定时开始的地方重听。
  Future<void> _backToSleepStart() async {
    final ok = await WebDavPlayback.restartFromSleepStop();
    if (!ok) {
      if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    if (!mounted) return;
    _refreshRowCaches(full: true);
    await _push(const Player());
  }

  /// 手动缓存：先拉完整清单，再填写要缓存的集数，从已缓存到的位置之后按顺序缓存。
  Future<void> _chooseCacheRange(ShelfBook book) async {
    await _downloadBook(book, promptCount: true);
  }

  Future<void> _downloadBook(
    ShelfBook book, {
    int? limit,
    bool promptCount = false,
  }) async {
    final config = _config;
    if (config == null || _pendingDownloads.contains(book.path)) return;
    // 正在自动预取这本书时也要允许手动追加：downloadBook 会把新范围并进
    // 现有任务（只会变大，不会把已排的集数缩小），不能在这里静默丢掉点击。
    setState(() => _pendingDownloads.add(book.path));
    try {
      // 整本书的清单（多碟、上下册的书会把子文件夹连起来），不是只看第一层。
      // 15 秒预算对大部头根本不够（CD2 代理一次 PROPFIND 要 1-2 秒 × 几十个
      // 子目录），总在「缓存整本」时误报失败——换书同理，统一用 60 秒天花板。
      final playlist = await WebDavPlayback.listBookPlaylist(
        config,
        book.path,
      ).timeout(WebDavPlayback.listBookTimeout);
      // 目录太深/太多时清单不完整：缓存整本会把缺的章节当成「已全部缓存」。
      if (!playlist.complete) {
        if (mounted) {
          ToastUtils.showError(context, 'webdav.folders_truncated'.tr());
        }
        return;
      }
      if (!mounted) return;
      if (playlist.isEmpty) {
        ToastUtils.showError(context, 'webdav.no_audio'.tr());
        return;
      }
      final files = playlist.files;
      var start = WebDavPlayback.cacheStartIndex(config, book.path, files);
      if (promptCount) {
        Set<String> cachedPaths = const <String>{};
        try {
          final cached = await WebDavCacheManager.cacheSnapshot(
            book.path,
            scopeKey: WebDavApi(config).scopeKey,
          );
          cachedPaths = {
            for (final e in cached?.entries ?? const <WebDavEntry>[])
              e.relPathUnder(book.path),
          };
        } catch (_) {}
        if (!mounted) return;
        var lastCachedIndex = -1;
        var cachedCount = 0;
        for (var i = 0; i < files.length; i++) {
          if (cachedPaths.contains(files[i].relPathUnder(book.path))) {
            cachedCount++;
            lastCachedIndex = i;
          }
        }
        if (lastCachedIndex >= 0) start = lastCachedIndex + 1;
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
        limit = count;
      }
      final end = limit == null
          ? files.length
          : math.min(start + limit, files.length);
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
      if (!await confirmCellularDownload(
            context,
            bytes: known ? bytes : null,
          ) ||
          !mounted) {
        return;
      }
      WebDavCacheManager.downloadBook(
        config: config,
        bookPath: book.path,
        bookName: book.name,
        files: files,
        manual: true,
        priorityStartIndex: start,
        limit: limit,
      );
      if (!mounted) return;
      ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
    } catch (e) {
      if (!mounted) return;
      ToastUtils.showError(
        context,
        e is WebDavException ? e.message : 'webdav.cache_prepare_failed'.tr(),
      );
    } finally {
      if (mounted) setState(() => _pendingDownloads.remove(book.path));
    }
  }

  Future<void> _clearBookCache(ShelfBook book) async {
    if (_isCurrentBook(book.path)) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    // 长按即删掉几个 GB 的缓存不可恢复：先二次确认（与缓存管理页、详情页口径一致）。
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          'webdav.clear_book_cache_confirm'.tr(),
          style: const TextStyle(fontSize: 16),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('webdav.cancel'.tr()),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('webdav.confirm'.tr()),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // 只清当前书库名下的缓存；没配置时按磁盘视角全清。
    final config = _config;
    final ok = await WebDavCacheManager.deleteBook(
      book.path,
      scopeKey: config == null ? null : WebDavApi(config).scopeKey,
    );
    if (!mounted) return;
    if (ok) {
      ToastUtils.showSuccess(context, 'webdav.deleted'.tr());
    } else {
      ToastUtils.showError(context, 'webdav.delete_failed'.tr());
    }
    await _refreshCacheCounts();
  }

  /// 正在播放的书清了缓存，之后切到没缓存的集会失败，先说一声。
  Future<void> _showPlayingBookWarning() => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      content: Text('webdav.delete_playing_warning'.tr()),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text('webdav.confirm'.tr()),
        ),
      ],
    ),
  );

  /// 设标签：逗号/顿号分隔多值，去空白、丢空段；清空输入等于清除标签。
  Future<void> _showTagDialog(ShelfBook book) async {
    // 不用局部 TextEditingController：showDialog 的 Future 在 pop 时立刻完成，
    // 弹层退场动画还在用输入框；返回后马上 dispose 会报 used after dispose。
    // TextFormField.initialValue + 局部变量即可，无需持有 controller。
    var input = WebDavStore.tagsOf(book.path).join(', ');
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.tag_set'.tr()),
        content: TextFormField(
          initialValue: input,
          autofocus: true,
          textInputAction: TextInputAction.done,
          cursorColor: Theme.of(dialogContext).colorScheme.primary,
          style: TextStyle(
            fontSize: 14.5,
            color: AppUi.textPrimary(dialogContext),
          ),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'webdav.tag_hint'.tr(),
            hintStyle: TextStyle(color: AppUi.textTertiary(dialogContext)),
          ),
          onChanged: (value) => input = value,
          onFieldSubmitted: (_) => Navigator.of(dialogContext).pop(input),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('webdav.cancel'.tr()),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(input),
            child: Text('webdav.confirm'.tr()),
          ),
        ],
      ),
    );
    if (result == null || !mounted) return; // 取消
    final tags = [
      for (final part in result.split(RegExp(r'[,，、]')))
        if (part.trim().isNotEmpty) part.trim(),
    ];
    WebDavStore.setBookTags(book.path, tags);
    setState(() {});
  }

  Future<void> _showBookActions(ShelfBook book) async {
    final config = _config;
    if (config == null) return;
    final downloading =
        _pendingDownloads.contains(book.path) ||
        WebDavCacheManager.isDownloading(
          book.path,
          scopeKey: WebDavApi(config).scopeKey,
        );
    await showAppActionSheet(
      context,
      title: _titleOf(book),
      actions: [
        AppSheetAction(
          icon: Icons.menu_book_outlined,
          label: 'webdav.open_detail'.tr(),
          onTap: () => _openBook(book),
        ),
        AppSheetAction(
          icon: _favorites.contains(book.path)
              ? Icons.star_outline_rounded
              : Icons.star_rounded,
          label: _favorites.contains(book.path)
              ? 'webdav.fav_remove'.tr()
              : 'webdav.fav_add'.tr(),
          color: _favorites.contains(book.path) ? null : AppUi.star(context),
          onTap: () {
            WebDavStore.toggleFavorite(book.path);
            if (mounted) {
              setState(() => _favorites = WebDavStore.loadFavorites());
            }
          },
        ),
        AppSheetAction(
          icon: Icons.category_outlined,
          label: 'webdav.category_set'.tr(),
          onTap: () => WebDavCategorySheet.show(
            context,
            bookPath: book.path,
            bookName: _titleOf(book),
            // 分类变了：分类筛选 chip 行和结果列表都要跟着刷新。
            onChanged: () {
              if (mounted) setState(() {});
            },
          ),
        ),
        AppSheetAction(
          icon: Icons.sell_outlined,
          label: 'webdav.tag_set'.tr(),
          onTap: () => _showTagDialog(book),
        ),
        if (downloading)
          AppSheetAction(
            icon: Icons.close_rounded,
            label: 'webdav.cancel_download'.tr(),
            color: AppUi.danger(context),
            onTap: () {
              WebDavCacheManager.cancelDownload(
                book.path,
                scopeKey: WebDavApi(config).scopeKey,
              );
              _refreshRowCaches();
            },
          )
        else
          AppSheetAction(
            icon: Icons.download_rounded,
            label: 'webdav.cache_options'.tr(),
            onTap: () => _chooseCacheRange(book),
          ),
        if ((_cacheCountMap[book.path] ?? 0) > 0)
          AppSheetAction(
            icon: Icons.delete_outline_rounded,
            label: 'webdav.action_clear_cache'.tr(),
            color: AppUi.danger(context),
            onTap: () => _clearBookCache(book),
          ),
      ],
    );
  }

  void _setFolderView(bool folderView) {
    setState(() {
      _folderView = folderView;
      _searching = false;
      _filter = '';
      _searchController.clear();
    });
    SPUtils.prefs?.setString(_keyViewMode, folderView ? 'folders' : 'books');
  }

  /// 顶部筛选按钮（T019）：零散 chips 收敛成一个入口。无筛选时只显图标；
  /// 有筛选时展开显示摘要（如「在听 · 玄幻修仙」），点击弹底部筛选抽屉。
  Widget _buildFilterBar(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final active = _shelfFilterState.isActive;
    final radius = BorderRadius.circular(22);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 6, AppUi.gutter, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _searching = true),
                  child: Container(
                    height: 44,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: AppUi.fillColor(context),
                      borderRadius: radius,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.search_rounded,
                          size: 17,
                          color: AppUi.textTertiary(context),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'webdav.search_hint'.tr(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              color: AppUi.textTertiary(context),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Semantics(
                button: true,
                label: 'webdav.filter_title'.tr(),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _showFilterSheet,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: active
                          ? AppUi.tint(context, primary, 0.14)
                          : AppUi.fillColor(context),
                      borderRadius: radius,
                      border: active
                          ? Border.all(color: primary.withValues(alpha: 0.5))
                          : null,
                    ),
                    child: Icon(
                      Icons.tune_rounded,
                      size: 19,
                      color: active ? primary : AppUi.textSecondary(context),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (active)
            Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _filterSummary(context),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(
                      () => _shelfFilterState = const ShelfFilterState(),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.close_rounded,
                            size: 14,
                            color: AppUi.textSecondary(context),
                          ),
                          const SizedBox(width: 3),
                          Text(
                            'webdav.filter_reset'.tr(),
                            style: TextStyle(
                              fontSize: 12,
                              color: AppUi.textSecondary(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 激活筛选摘要：状态 · 分类 · 排序，有哪段拼哪段。
  String _filterSummary(BuildContext context) {
    final parts = <String>[];
    switch (_shelfFilterState.status) {
      case ShelfFilterStatus.all:
        break;
      case ShelfFilterStatus.listening:
        parts.add('webdav.filter_listening'.tr());
      case ShelfFilterStatus.finished:
        parts.add('webdav.filter_finished'.tr());
      case ShelfFilterStatus.offline:
        parts.add('webdav.filter_offline'.tr());
    }
    if (_shelfFilterState.uncategorizedOnly) {
      parts.add('webdav.category_uncategorized'.tr());
    } else if (_shelfFilterState.category != null) {
      parts.add(
        WebDavStore.categoryLabel(_shelfFilterState.category!, context),
      );
    }
    if (_shelfFilterState.sortByRecent) parts.add('webdav.sort_recent'.tr());
    return parts.join(' · ');
  }

  /// 抽屉里的分类选项：预设 + 自定义，「全部 / 未分类」由抽屉自己固定提供。
  List<ShelfCategoryOption> _categoryOptions(BuildContext context) {
    return [
      for (final key in WebDavStore.presetCategoryKeys)
        ShelfCategoryOption(
          value: key,
          label: WebDavStore.categoryLabel(key, context),
        ),
      for (final name in WebDavStore.loadCustomCategories())
        ShelfCategoryOption(value: name, label: name),
    ];
  }

  Future<void> _showFilterSheet() async {
    await WebDavShelfFilterSheet.show(
      context,
      state: _shelfFilterState,
      categories: _categoryOptions(context),
      onChanged: (state) => setState(() => _shelfFilterState = state),
      onReset: () =>
          setState(() => _shelfFilterState = _shelfFilterState.cleared()),
    );
  }

  // ---------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final config = _config;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: _buildAppBar(context),
      // 配置理论上由首屏网关保证存在; 万一真的空了, 内嵌配置页而不是白屏。
      body: config == null
          ? const WebDavConfigPage()
          : Column(
              children: [
                // 没网时网络状态条已经说明了情况，不再叠一条「上次扫描结果」。
                if (_stale && !WebDavNetwork.isOffline)
                  _buildStaleBanner(context),
                WebDavNetworkBanner(onRetry: () => _scanBooks(force: true)),
                // 视图切换收进顶栏文字（书架 / 文件夹），不再占一整条 segmented 卡片。
                if (!_folderView && !_searching) _buildFilterBar(context),
                Expanded(
                  child: _folderView
                      ? WebDavFolderBrowsePage(
                          // 换了服务器就把旧页面整个换掉，不然它还停在上一台服务器的目录上。
                          key: ValueKey<String>(config.baseUrl),
                          config: config,
                          embedded: true,
                          initialPath: _folderPath,
                          onPathChanged: (path) => _folderPath = path,
                        )
                      : _buildShelf(context),
                ),
              ],
            ),
      bottomNavigationBar: widget.embedded ? null : const WebDavMiniPlayer(),
    );
  }

  /// 打开网盘（百度网盘官方 API 直连）：未授权先走授权页，
  /// 已授权直接进文件夹视图，按文件夹一层层排列浏览、点音频即播。
  void _openNetDisk() {
    if (!BaiduOAuth.isConfigured) {
      // 占位 AppKey/SecretKey 发出去只会得到看不懂的百度错误页，直接提示配置。
      ToastUtils.showError(context, 'webdav.baidu_not_configured'.tr());
      return;
    }
    if (!BaiduStore.isAuthorized) {
      Get.to<bool>(() => const BaiduLoginPage())
          ?.then((ok) {
            if (ok == true) {
              unawaited(Get.to<void>(() => const BaiduFolderPage()));
            }
          })
          .catchError((Object e) {
            // 路由 future 极少失败，但失败不能变成未捕获异步异常。
            LogUtils.loge('BAIDU', 'login route failed: $e');
          });
      return;
    }
    unawaited(Get.to<void>(() => const BaiduFolderPage()));
  }

  PreferredSizeWidget _buildAppBar(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return AppBar(
      backgroundColor: AppUi.pageBackground(context),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      toolbarHeight: 64,
      titleSpacing: AppUi.gutter,
      title: _searching
          ? TextField(
              controller: _searchController,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: (value) => setState(() => _filter = value),
              cursorColor: primary,
              style: TextStyle(fontSize: 15, color: AppUi.textPrimary(context)),
              decoration: InputDecoration(
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
                hintText: 'webdav.search_hint'.tr(),
                hintStyle: TextStyle(color: AppUi.textTertiary(context)),
                border: InputBorder.none,
                // 输入后给一键清空，不用长按删除或退出搜索再进来。
                suffixIcon: _filter.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'webdav.search_clear'.tr(),
                        onPressed: () {
                          _searchController.clear();
                          setState(() => _filter = '');
                        },
                        icon: Icon(
                          Icons.cancel_rounded,
                          size: 18,
                          color: AppUi.textTertiary(context),
                        ),
                      ),
              ),
            )
          : Row(
              children: [
                Expanded(child: const LunarWeekdayHeader()),
                const SizedBox(width: 10),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 200),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: _buildViewToggle(context),
                  ),
                ),
              ],
            ),
      actions: [
        if (_searching)
          IconButton(
            tooltip: 'webdav.cancel'.tr(),
            icon: Icon(
              Icons.close_rounded,
              color: AppUi.textSecondary(context),
            ),
            onPressed: () => setState(() {
              _searching = false;
              _filter = '';
              _searchController.clear();
            }),
          )
        else ...[
          // 书架内已有搜索框，这里的入口换成「网盘」：直达百度网盘（WebDAV 源）
          // 的文件夹视图，从根目录一层层往下翻。
          IconButton(
            tooltip: 'webdav.netdisk'.tr(),
            style: IconButton.styleFrom(
              backgroundColor: AppUi.tint(context, primary),
            ),
            icon: Icon(Icons.cloud_rounded, color: AppUi.textPrimary(context)),
            onPressed: _openNetDisk,
          ),
          if (!widget.embedded) ...[
            IconButton(
              tooltip: 'webdav.history_title'.tr(),
              style: IconButton.styleFrom(backgroundColor: Colors.transparent),
              icon: Icon(
                Icons.history_rounded,
                color: AppUi.textPrimary(context),
              ),
              onPressed: _openHistory,
            ),
            IconButton(
              tooltip: 'webdav.stats_title'.tr(),
              style: IconButton.styleFrom(backgroundColor: Colors.transparent),
              icon: Icon(
                Icons.insights_rounded,
                color: AppUi.textPrimary(context),
              ),
              onPressed: () => Get.to<void>(() => const WebDavStatsPage()),
            ),
            IconButton(
              tooltip: 'webdav.config_title'.tr(),
              style: IconButton.styleFrom(backgroundColor: Colors.transparent),
              icon: Icon(
                Icons.settings_rounded,
                color: AppUi.textPrimary(context),
              ),
              onPressed: _openSettings,
            ),
          ],
        ],
        const SizedBox(width: 6),
      ],
      bottom: _loading
          ? const PreferredSize(
              preferredSize: Size.fromHeight(2),
              child: LinearProgressIndicator(
                minHeight: 2,
                backgroundColor: Colors.transparent,
              ),
            )
          : null,
    );
  }
}
