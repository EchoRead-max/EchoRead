part of 'webdav_ui.dart';

/// 没有封面时的占位：主色渐变 + 书名首字。
class CoverPlaceholder extends StatelessWidget {
  const CoverPlaceholder({super.key, this.label = '', this.iconSize = 32});

  final String label;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final runes = label.trim().runes;
    final initial = runes.isEmpty ? '' : String.fromCharCode(runes.first);
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            AppUi.tint(context, primary, 0.34),
            AppUi.tint(context, primary, 0.1),
          ],
        ),
      ),
      alignment: Alignment.center,
      child: initial.isEmpty
          ? Icon(
              Icons.headphones,
              size: iconSize,
              color: primary.withValues(alpha: 0.5),
            )
          : Text(
              initial,
              style: TextStyle(
                fontSize: iconSize * 1.2,
                fontWeight: FontWeight.w700,
                color: primary.withValues(alpha: 0.6),
              ),
            ),
    );
  }
}

class _CoverQueue {
  _CoverQueue._();

  /// 同时最多 2 个：书架一屏十几本书，不限流的话会同时对服务器发起十几个请求。
  static const int _limit = 2;
  static final List<Future<void> Function()> _pending = [];
  static int _running = 0;

  static void run(Future<void> Function() task) {
    _pending.add(task);
    _drain();
  }

  static void _drain() {
    while (_running < _limit && _pending.isNotEmpty) {
      final task = _pending.removeAt(0);
      _running++;
      // 任务异常不能漏成未处理异步错误（会把整个队列卡住甚至冒到 Zone），
      // 记日志后让位给下一个。
      unawaited(
        task()
            .catchError((Object e, StackTrace stack) {
              LogUtils.loge('WEBDAV', 'cover task failed: $e');
            })
            .whenComplete(() {
              _running--;
              _drain();
            }),
      );
    }
  }
}

/// 书封面，按优先级取：刮削到的网络封面 → 书目录里的图片（本地留一份）→ 占位。
///
/// 每本书的封面在哪个文件，第一次用到时查一次目录并记住（[WebDavStore.saveCoverHref]），
/// 之后的封面字节存到本地磁盘，再打开书架不用重新下载，离线也有图。
class BookCover extends StatefulWidget {
  const BookCover({
    super.key,
    required this.bookPath,
    this.config,
    this.metaCoverUrl = '',
    this.label = '',
    this.scopeKey = '',
    this.radius = AppUi.radiusSmall,
    this.iconSize = 32,
    this.cacheWidth = 480,
    this.progressFraction,
  });

  final String bookPath;
  final WebDavConfig? config;
  final String metaCoverUrl;
  final String label;

  /// 这本书所属书库。不传时按 [config] 推导，再退回当前配置。
  final String scopeKey;
  final double radius;
  final double iconSize;

  /// 解码宽度：按显示尺寸给（dp × 2.5–3）。列表缩略图不要按大图解码。
  final int cacheWidth;

  /// 整本收听比例 0~1 的进度角标：null 或 <=0 不显示；>=1 显示「完」完成态；
  /// 否则右下角显示整型百分比。风格与现有离线角标一致，未听的书不传即可。
  final double? progressFraction;

  /// 书架重新扫描成功后调用：上次因为断网失败的书再试一次。
  /// 给了 [scopeKey] 只清这个书库的；不传清全部。
  /// [clearNoCover] 为 true（用户主动下拉刷新）时，顺带清掉该库已记住的
  /// 「目录里没有封面」负缓存标记，重新列一次书目录找封面。
  static void resetFailures({String? scopeKey, bool clearNoCover = false}) {
    _BookCoverState._failed.removeWhere(
      (key) => scopeKey == null || key.startsWith('$scopeKey|'),
    );
    if (clearNoCover) WebDavStore.clearNoCoverMarks(scopeKey: scopeKey);
  }

  /// 本地可见的封面文件：自定义 → 已解析的目录封面（本地缓存）→ null。
  ///
  /// 拆成静态方法便于纯逻辑测试（widget 测试里真实磁盘 IO 不可靠）。
  static Future<File?> resolveLocalCover(
    String bookPath,
    String scopeKey,
  ) async {
    final custom = await WebDavStore.loadCustomCover(
      bookPath,
      scopeKey: scopeKey,
    );
    final isAuto =
        custom != null &&
        WebDavStore.isAutoCustomCover(bookPath, scopeKey: scopeKey);
    if (custom != null && !isAuto) return File(custom);
    final href = WebDavStore.loadCoverHref(bookPath, scopeKey: scopeKey);
    if (href != null && href != WebDavStore.noCover) {
      final cached = await WebDavCacheManager.cachedCoverFile(
        href,
        scopeKey: scopeKey,
      );
      if (cached != null) return cached;
    }
    // 目录封面本地没缓存时，自动矢量图才作为最后的本地兜底。
    return custom != null ? File(custom) : null;
  }

  /// 测试用：某个书库的某本书是否被记成「封面取不到」。
  @visibleForTesting
  static bool isCoverFailed(String scopeKey, String bookPath) =>
      _BookCoverState._failed.contains('$scopeKey|$bookPath');

  /// 测试用：直接写入失败集合（widget 测试里真实网络/磁盘 IO 不可靠）。
  @visibleForTesting
  static void markCoverFailed(String scopeKey, String bookPath) =>
      _BookCoverState._failed.add('$scopeKey|$bookPath');

  @override
  State<BookCover> createState() => _BookCoverState();
}

class _BookCoverState extends State<BookCover> {
  /// 本次运行期里取不到封面的书（按 `scope|bookPath` 隔离）。不记的话，列表每次
  /// 滚到这本书都会重新发一次失败的请求；不隔离的话，A 服务器失败会让 B 也不显示。
  static final Set<String> _failed = {};

  /// 正在下载的封面，同一路径共用一个任务（按 `scope|href` 隔离）。
  static final Map<String, Future<File?>> _inflight = {};

  File? _file;

  /// 自动生成的矢量书封（当真实封面找不到时的临时美化占位，不享有用户封面优先级）。
  File? _autoFallback;

  /// 上次开始加载时的 coverHref：详情页解析出封面或改回目录封面后，回到保活的书架
  /// 页（widget 复用、bookPath 不变）也能感知并重载。
  String? _loadedHref;

  /// 当前 [_file] 是不是用户亲手选的封面：自定义封面优先级最高，必须压过刮削图。
  bool _custom = false;

  /// 上次加载时用户自定义封面的版本号：变了（刚选了新封面）就强制重载。
  int _customRev = -1;
  bool _started = false;

  /// 加载代次：同一行复用到另一本书时，旧书还在 await 的加载结果必须作废，
  /// 否则晚到的旧封面会盖到新书上。
  int _generation = 0;

  String get _scopeKey => _scopeOf(widget.scopeKey, widget.config);

  static String _scopeOf(String scopeKey, WebDavConfig? config) =>
      scopeKey.isNotEmpty
      ? scopeKey
      : (config == null
            ? WebDavStore.currentScopeKey
            : WebDavApi(config).scopeKey);

  String get _coverKey => '$_scopeKey|${widget.bookPath}';

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(covariant BookCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    final customRev = WebDavStore.customCoverVersionOf(
      widget.bookPath,
      scopeKey: _scopeKey,
    );
    final hrefNow = WebDavStore.loadCoverHref(
      widget.bookPath,
      scopeKey: _scopeKey,
    );
    final scopeChanged =
        _scopeKey != _scopeOf(oldWidget.scopeKey, oldWidget.config);
    if (oldWidget.bookPath != widget.bookPath ||
        scopeChanged ||
        customRev != _customRev ||
        hrefNow != _loadedHref) {
      // coverHref 变了（比如详情页刚解析出真封面）说明上次失败已过时，允许重试。
      if (hrefNow != _loadedHref) _failed.remove(_coverKey);
      _file = null;
      _autoFallback = null;
      _custom = false;
      _started = false;
      // 旧书/旧书库还在飞的加载结果直接作废。
      _generation++;
      _start();
    }
  }

  void _start() {
    if (_started) return;
    _started = true;
    final generation = ++_generation;
    _customRev = WebDavStore.customCoverVersionOf(
      widget.bookPath,
      scopeKey: _scopeKey,
    );
    _loadedHref = WebDavStore.loadCoverHref(
      widget.bookPath,
      scopeKey: _scopeKey,
    );
    unawaited(_loadLocal(generation));
  }

  bool _isCurrent(int generation) => mounted && generation == _generation;

  void _showAutoFallback(int generation) {
    final fb = _autoFallback;
    if (!_isCurrent(generation) || fb == null || _file != null) return;
    setState(() {
      _file = fb;
      // 不标成用户自定义封面：这样后续刮削到网络封面（metaCoverUrl）时仍能正常显示。
      _custom = false;
    });
  }

  Future<void> _loadLocal(int generation) async {
    // 用户亲手选的封面优先级最高（自定义封面是用户数据，不依赖服务器和刮削）。
    // 版本号为 0 表示没设过：不用去碰 Documents 目录（测试环境也没有平台通道）。
    final customPath = _customRev > 0
        ? await WebDavStore.loadCustomCover(
            widget.bookPath,
            scopeKey: _scopeKey,
          )
        : null;
    if (!_isCurrent(generation)) return;
    final isAutoVector =
        customPath != null &&
        WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey);
    if (customPath != null && !isAutoVector) {
      setState(() {
        _file = File(customPath);
        _custom = true;
      });
      return;
    }
    if (isAutoVector) {
      // 自动生成的矢量书封只当兜底占位：先继续找服务器目录封面，找到了盖过它。
      _autoFallback = File(customPath);
    }

    final saved = WebDavStore.loadCoverHref(
      widget.bookPath,
      scopeKey: _scopeKey,
    );
    if (saved == null ||
        (saved == WebDavStore.noCover &&
            WebDavStore.isNoCoverStale(widget.bookPath, scopeKey: _scopeKey))) {
      // 还不知道这本书的目录里有没有图（或上次的「无封面」负缓存已过期）：限流后台查一次。
      _CoverQueue.run(() async {
        if (!_isCurrent(generation)) return;
        final href = await _resolveHref(generation);
        if (href != null && _isCurrent(generation)) {
          await _loadHref(href, generation);
          if (!_isCurrent(generation)) return;
        }
        _showAutoFallback(generation);
      });
      return;
    }
    await _loadHref(saved, generation);
    if (!_isCurrent(generation)) return;
    _showAutoFallback(generation);
  }

  Future<void> _loadHref(String href, int generation) async {
    if (href == WebDavStore.noCover || _failed.contains(_coverKey)) return;
    final file = await WebDavCacheManager.cachedCoverFile(
      href,
      scopeKey: _scopeKey,
    );
    if (!_isCurrent(generation)) return;
    if (file != null) {
      _failed.remove(_coverKey);
      setState(() {
        _file = file;
        _custom = false;
      });
      return;
    }
    // 内嵌封面不是 WebDAV 上的图片文件，不能直接按图片 URL 去下载；但本地封面缓存
    // 可能被「清系统缓存」删过——去音频标签里把内嵌封面重新读出来（优先读章节磁盘缓存）。
    if (href.startsWith(WebDavChapters.embeddedCoverPrefix)) {
      final restored = await _restoreEmbeddedCover(href, generation);
      if (!_isCurrent(generation)) return;
      if (restored != null) {
        _failed.remove(_coverKey);
        setState(() {
          _file = restored;
          _custom = false;
        });
      } else {
        _failed.add(_coverKey);
      }
      return;
    }
    final coverKey = _coverKey;
    final config = widget.config;
    _CoverQueue.run(() async {
      if (!_isCurrent(generation)) return;
      final saved = await _fetchCover(config, href, _scopeKey);
      if (!_isCurrent(generation)) return;
      if (saved == null) {
        _failed.add(coverKey);
        return;
      }
      _failed.remove(coverKey);
      setState(() {
        _file = saved;
        _custom = false;
      });
    });
  }

  /// 本地封面缓存被清后，重新从对应音频文件的内嵌标签恢复封面（同一 href 去重并发）。
  Future<File?> _restoreEmbeddedCover(String href, int generation) async {
    final config = widget.config;
    if (config == null || WebDavApi(config).scopeKey != _scopeKey) return null;
    final key = 'embedded-restore|$_scopeKey|$href';
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = () async {
      try {
        final entries = await WebDavDirCache.list(
          WebDavApi(config),
          widget.bookPath,
        );
        if (!_isCurrent(generation)) return null;
        for (final entry in entries) {
          if (!WebDavPlayback.isAudioEntry(entry)) continue;
          if (WebDavChapters.embeddedCoverHref(_scopeKey, entry.hrefPath) != href) {
            continue;
          }
          return await WebDavChapters.adoptEmbeddedCover(
            config: config,
            bookPath: widget.bookPath,
            entry: entry,
          );
        }
        return null;
      } catch (e) {
        LogUtils.loge('WEBDAV', 'restore embedded cover failed: $e');
        return null;
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = future;
    return future;
  }

  /// 取封面字节并落盘；失败返回 null。
  static Future<File?> _fetchCover(
    WebDavConfig? config,
    String href,
    String scopeKey,
  ) {
    // 同一相对路径在两家服务器上是两张不同的图：在途任务按书库隔离。
    final resolvedScope = scopeKey.isNotEmpty
        ? scopeKey
        : (config == null
              ? WebDavStore.currentScopeKey
              : WebDavApi(config).scopeKey);
    final key = '$resolvedScope|$href';
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = () async {
      try {
        if (config == null) return null;
        final bytes = await WebDavApi(config)
            .downloadBytes(href, maxBytes: 6 * 1024 * 1024);
        if (bytes == null) return null;
        return await WebDavCacheManager.saveCoverBytes(
          href,
          bytes,
          scopeKey: resolvedScope,
        );
      } finally {
        _inflight.remove(key);
      }
    }();
    _inflight[key] = future;
    return future;
  }

  /// 列一次书目录，找出封面文件并把结果（包括「没有封面」）记住。
  Future<String?> _resolveHref(int generation) async {
    final config = widget.config;
    final bookPath = widget.bookPath;
    if (config == null) return null;
    try {
      final entries = await WebDavDirCache.list(WebDavApi(config), bookPath);
      final cover = WebDavPlayback.pickCoverEntry(entries);
      WebDavStore.saveCoverHref(
        bookPath,
        cover?.hrefPath ?? WebDavStore.noCover,
        scopeKey: _scopeKey,
      );
      if (_isCurrent(generation)) {
        _loadedHref = cover?.hrefPath ?? WebDavStore.noCover;
      }
      return cover?.hrefPath;
    } catch (e) {
      if (_isCurrent(generation)) _failed.add(_coverKey);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(widget.radius);
    final scraped = widget.metaCoverUrl.trim();
    final davCover = ClipRRect(borderRadius: borderRadius, child: _davCover());
    // 用户自定义封面最高优先级：即使这本书刮削过封面，选了本地图也要显示本地图。
    final cover = scraped.isEmpty || _custom
        ? davCover
        : ClipRRect(
            borderRadius: borderRadius,
            child: Image.network(
              scraped,
              // 豆瓣这类图床有防盗链，要带 Referer。
              headers: WebDavMetadata.coverHeaders(scraped),
              // 按调用方的显示尺寸解码，别把大图整张读进内存。
              cacheWidth: widget.cacheWidth,
              fit: BoxFit.cover,
              // 网络刮削图加载途中（或慢到快超时还没报错）先显示本地/目录封面，
              // 不让卡片空着一块——这也是「明明有封面却看着像没加载」的来源之一。
              frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
                if (wasSynchronouslyLoaded || frame != null) return child;
                return davCover;
              },
              errorBuilder: (_, _, _) => davCover,
            ),
          );
    // 未听（null/0/NaN）不占角标；听完显示「完」；在听显示整型百分比。
    final fraction = widget.progressFraction;
    if (fraction == null || fraction.isNaN || fraction <= 0) return cover;
    final finished = fraction >= 1;
    return ClipRRect(
      borderRadius: borderRadius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          cover,
          Positioned(
            right: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                finished
                    ? 'webdav.cover_finished'.tr()
                    : '${(fraction * 100).round()}%',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _davCover() {
    final file = _file;
    if (file == null) {
      return CoverPlaceholder(label: widget.label, iconSize: widget.iconSize);
    }
    return Image.file(
      file,
      fit: BoxFit.cover,
      // 按调用方的显示尺寸解码，别把 3000px 的扫描图整张读进内存。
      cacheWidth: widget.cacheWidth,
      errorBuilder: (_, _, _) =>
          CoverPlaceholder(label: widget.label, iconSize: widget.iconSize),
    );
  }
}
