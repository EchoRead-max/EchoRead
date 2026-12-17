import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// 缓存进度事件：每缓存完一个文件发一次，整个任务结束时 [finished] 为 true。
class WebDavCacheEvent {
  final String bookPath;
  final int done;
  final int total;
  final bool finished;

  /// 这个任务里下不下来、被跳过的文件个数（服务器上没了、没权限）。
  final int failed;

  const WebDavCacheEvent({
    required this.bookPath,
    required this.done,
    required this.total,
    required this.finished,
    this.failed = 0,
  });
}

/// 一本书的缓存情况。
class WebDavCacheSummary {
  const WebDavCacheSummary({
    required this.cached,
    required this.total,
    this.partialBytes = 0,
    this.complete,
  });

  /// 已经缓存完整的文件数。
  final int cached;

  /// 整本书的文件数；清单里没记过（旧版缓存）时为 null。
  final int? total;

  final int partialBytes;

  /// 清单里记了「这本书应该有哪些文件」时，按路径集合算出的完整性。
  /// null 表示旧版清单没有期望集合，只能退回按数量判断。
  final bool? complete;

  bool get isComplete => complete ?? (total != null && cached >= total!);
}

/// 下载任务为什么还没在传。
enum WebDavDownloadWait {
  /// 正在传。
  none,

  /// 排在别的任务后面。
  turn,

  /// 「仅自动在 Wi-Fi 下缓存」开着，现在是移动网络：回到 Wi-Fi 再接着传。
  wifi,

  /// 现在没有网络：联网后接着传。
  network,
}

/// 下载进度快照。
class WebDavDownloadProgress {
  final String bookPath;
  final String bookName;
  final int done;
  final int total;

  /// 没在传的原因；正在传或者马上轮到时为 [WebDavDownloadWait.none]。
  final WebDavDownloadWait waiting;

  const WebDavDownloadProgress({
    required this.bookPath,
    required this.bookName,
    required this.done,
    required this.total,
    this.waiting = WebDavDownloadWait.none,
  });

  bool get isWaiting => waiting != WebDavDownloadWait.none;
}

/// 一本已缓存的书（缓存管理页用）。
class WebDavCachedBook {
  final String bookPath;
  final String bookName;
  final String dirPath;

  /// 这份缓存属于哪个书库（scopeKey）；旧版平铺、还没迁移的为 null。
  final String? scopeKey;

  /// 已经缓存完整的文件数。
  final int fileCount;

  /// 已经缓存完整的文件一共占多少字节。
  final int totalBytes;

  /// 没传完的残片占多少字节（下载中途取消、断网留下的）。
  final int partialBytes;

  /// 整本书的文件数；清单里没记过时为 null。
  final int? total;

  /// 按清单里记录的期望文件集合算出的完整性；旧版清单为 null。
  final bool? complete;

  /// 整本都在本地了。
  bool get isComplete => complete ?? (total != null && fileCount >= total!);

  const WebDavCachedBook({
    required this.bookPath,
    required this.bookName,
    required this.dirPath,
    required this.fileCount,
    required this.totalBytes,
    this.scopeKey,
    this.partialBytes = 0,
    this.total,
    this.complete,
  });
}

enum _AbortReason { cancelled, interrupted }

enum _FileResult { ok, cancelled, interrupted, failed }

enum _RunOutcome { done, cancelled, interrupted }

class _DownloadJob {
  _DownloadJob({
    required this.config,
    required this.scopeKey,
    required this.bookPath,
    required this.bookName,
    required List<WebDavEntry> files,
    required this.manual,
    required this.priorityStartIndex,
  }) : files = List<WebDavEntry>.unmodifiable(files);

  WebDavConfig config;

  /// 这份配置对应的书库隔离键（服务器/根路径/账号）：缓存目录、队列去重、
  /// 进度记录都按它区分，两台服务器同路径的书互不串扰。
  final String scopeKey;

  final String bookPath;
  String bookName;
  List<WebDavEntry> files;

  /// 队列去重、进度记录用的复合键。
  String get key => '$scopeKey|$bookPath';

  /// 用户在界面上点的（不受「自动缓存」「仅 Wi-Fi」限制）。
  bool manual;

  /// 这个下标之后的文件先下：听完当前这集时下一集大概率已经就绪。
  int priorityStartIndex;

  /// 这一轮运行「已经停了」的信号。每一轮开始时换新的（[beginRun]）：中断重试后
  /// 任务对象会再跑一轮，删除流程等的是当前这一轮，不是上一轮早已完成的旧信号。
  Completer<void> _settled = Completer<void>();

  Completer<void> get settled => _settled;

  /// 开始一轮新的运行：上一轮的完成信号作废。
  void beginRun() => _settled = Completer<void>();

  /// 中止请求。记在任务对象上而不是按书名记：取消后马上重新加进来的新任务
  /// 不该被旧任务的取消标记误伤。
  _AbortReason? abortReason;

  final List<void Function()> _abortListeners = [];

  /// 自动缓存只预取当前集之后的几集；null = 整本（手动缓存/文件夹视图）。
  int? autoAhead;

  /// 这一轮额外要重下的过期路径（服务器原地换了内容）：自动窗口通常从
  /// 当前集之后开始，但过期的是当前集时也必须把它包含进来。
  final Set<String> refreshPaths = <String>{};

  /// 手动缓存最多往后覆盖多少集；null = 到最后一集。
  /// 已经缓存/已经听过的集由调用方给的起点排除，这里只限制范围。
  int? manualLimit;

  /// 运行期间又并进来了新文件/新起点：这一轮结束后再补一轮。
  bool needsAnotherPass = false;

  /// 已经就「空间不足」提示过用户（手动任务只提示一次）。
  bool storageWarned = false;

  /// 断断续续被打断了几次（连续没有进展才算）。次数太多就不再自动重试。
  int interruptions = 0;

  /// 最早什么时候可以再试（重试退避）。
  DateTime? notBefore;

  /// 这次运行里下不下来的文件数。
  int failedFiles = 0;

  bool get isCancelled => abortReason == _AbortReason.cancelled;

  void abort(_AbortReason reason) {
    if (abortReason != null) return;
    abortReason = reason;
    for (final listener in List<void Function()>.of(_abortListeners)) {
      try {
        listener();
      } catch (e) {
        LogUtils.loge('WEBDAV', 'abort listener failed: $e');
      }
    }
  }
}

/// WebDAV 本地缓存。
///
/// 存储：`<Cache>/webdav_cache/<scopeKey>/<djb2>_<书名>/`——书目录按书库身份
/// （服务器/根路径/账号，见 [WebDavApi.scopeKey]）分层，两台服务器同路径的书
/// 各存各的。书目录里的相对路径原样保留（`CD2/03.mp3` 就落在 `CD2/03.mp3`），
/// 另有一个 `manifest.json` 记录书信息和每个文件。认文件一律用相对书目录的
/// 路径，不用文件名——多碟的书每张碟都有 `01.mp3`。
/// 旧版平铺在根下的书目录首次访问时整体迁入当前书库的子目录（迁不动的留原地）。
///
/// 下载走一个全局串行队列：同一时刻只传一个文件，不和正在播放的流抢带宽；正在
/// 播放的书插队到最前。文件先写 `.part`，支持 Range 续传，传完再改名。
///
/// 断网、或者「仅 Wi-Fi」开着时切到了移动网络：任务不丢，停在原地排队，网络回来
/// 后从断点接着传。
class WebDavCacheManager {
  WebDavCacheManager._();

  static const int _manifestVersion = 3;
  static const String _manifestName = 'manifest.json';
  static const String _manifestTmpName = 'manifest.json.tmp';
  static const String _partSuffix = '.part';

  /// 冷启动全量清理缓存的时间戳（12 小时节流）。
  static const String _keyLastCleanupAt = 'webdav_last_cleanup_at';

  /// 书目录里的封面图单独放一个目录：清空缓存时一起删，但不会被当成一本已缓存的书。
  static const String _coversDirName = 'webdav_covers';

  /// 正文超过这个时长没收到任何数据，就当作连接已死。iOS 把 App 挂起后连接会
  /// 静默失效，不设这个超时下载会永远挂着。
  static const Duration _stallTimeout = Duration(seconds: 45);

  /// 开下载前要求的最小剩余空间：给系统、其它 App 和清单留的余量。
  @visibleForTesting
  static int minFreeReserveBytes = 200 * 1024 * 1024;

  /// 续传前把残片截到这个粒度的整数倍，丢掉上次被杀时可能没写完整的尾巴。
  static const int _resumeBlock = 256 * 1024;

  /// 传到一半被打断后的重试间隔。总共最多重试这么多次，免得网络看着是好的、
  /// 实际不通的时候在那里空转。
  static const List<Duration> _retryDelays = [
    Duration(seconds: 3),
    Duration(seconds: 10),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  /// 实际生效的重试间隔。测试里改短。
  @visibleForTesting
  static List<Duration> retryDelays = _retryDelays;

  /// 等网络的任务隔多久自己再看一眼（正常靠网络状态变化来叫醒）。
  static const Duration _pollInterval = Duration(seconds: 30);

  /// 删除缓存时最多等正在传的任务这么久。
  static const Duration _abortWait = Duration(seconds: 10);

  /// 单个路径段的名字上限。APFS 一段最多 255 字节，中文一个字占 3 个。
  static const int _maxSegmentBytes = 200;

  static EventBus? _eventBus;
  static String? _cacheRootPath;
  static final List<_DownloadJob> _queue = [];
  static _DownloadJob? _active;
  static bool _pumping = false;
  static Timer? _wakeTimer;
  static final Map<String, List<int>> _progress = {};
  static bool _listeningNetwork = false;

  /// 测试用：把缓存根目录指到临时目录，不碰 path_provider。
  @visibleForTesting
  static String? cacheRootOverride;

  static void bindEventBus(EventBus bus) {
    _eventBus = bus;
  }

  // ---------------------------------------------------------------- 路径

  static String _join(String dir, String name) => '$dir${Platform.pathSeparator}$name';

  static String _baseName(String path) {
    final index = path.lastIndexOf(Platform.pathSeparator);
    return index < 0 ? path : path.substring(index + 1);
  }

  /// iOS 上用 Caches 目录：不进 iCloud 备份，空间紧张时系统也能回收。
  static Future<Directory> cacheRoot() async {
    var rootPath = _cacheRootPath;
    if (rootPath == null) {
      rootPath = cacheRootOverride ?? (await getApplicationCacheDirectory()).path;
      _cacheRootPath = rootPath;
    }
    return Directory(_join(rootPath, 'webdav_cache'));
  }

  /// 缓存目录名：稳定（djb2）、可读、不含路径非法字符。
  static String bookDirName(String bookPath) {
    var name = WebDavHref.nameOf(bookPath)
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f]'), '_')
        .trim();
    if (name.isEmpty || name == '.' || name == '..') name = 'book';
    if (name.length > 24) {
      // 别把代理对（emoji 等）从中间切开，否则落盘会报非法文件名。
      final unit = name.codeUnitAt(23);
      final cut = unit >= 0xD800 && unit <= 0xDBFF ? 23 : 24;
      name = name.substring(0, cut);
    }
    return '${WebDavApi.djb2Hex(bookPath)}_$name';
  }

  /// 下载/删除用的目标目录。给了 [scopeKey] 落在当前书库的 scope 子目录下
  /// （先把旧版平铺目录迁进来再解析）；没给则按旧版平铺布局解析。
  static Future<Directory> _bookDir(String bookPath, {String? scopeKey}) async {
    final root = await cacheRoot();
    if (scopeKey == null) return Directory(_join(root.path, bookDirName(bookPath)));
    await _ensureScopeMigrated(scopeKey);
    return Directory(_join(_join(root.path, scopeKey), bookDirName(bookPath)));
  }

  /// 目录名是不是书库隔离键：scopeKey 是 8 位十六进制、不含下划线；书目录名
  /// 恒为 `<hash>_<名字>`（带下划线），凭这个区分新旧两种布局。
  static bool _isScopeDirName(String name) => RegExp(r'^[0-9a-f]+$').hasMatch(name);

  /// 各书库旧目录迁移的执行记录：一个 scope 只迁一次，并发调用共用同一次。
  static final Map<String, Future<void>> _scopeMigrations = {};

  /// 首次以某份配置访问缓存时，把旧版平铺在根下的书目录整体搬进这本书库的
  /// 子目录（旧目录兼容迁移）。搬不动的留在原地并记日志，磁盘视角照常列出，
  /// 下次启动再试。
  static Future<void> _ensureScopeMigrated(String scopeKey) {
    return _scopeMigrations.putIfAbsent(scopeKey, () => _migrateLegacyDirs(scopeKey));
  }

  static Future<void> _migrateLegacyDirs(String scopeKey) async {
    try {
      final root = await cacheRoot();
      if (!await root.exists()) return;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = _baseName(entity.path);
        // 别的书库的 scope 目录和封面目录不动。
        if (_isScopeDirName(name) || name == _coversDirName) continue;
        try {
          final target = Directory(_join(_join(root.path, scopeKey), name));
          if (!await target.parent.exists()) await target.parent.create(recursive: true);
          await entity.rename(target.path);
          LogUtils.log('WEBDAV', 'migrated legacy cache dir "$name" into scope $scopeKey');
        } catch (e) {
          // 移动失败：留在原地（还能被磁盘视角列出来），下次再试。
          LogUtils.loge('WEBDAV', 'migrate legacy cache dir "$name" failed: $e');
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate legacy cache dirs failed: $e');
    }
  }

  /// 这本书的缓存目录。
  ///
  /// 给了 [scopeKey] 只认当前书库名下的（另加旧版平铺目录兜底——迁移没搬动的
  /// 单服务器时代存量数据）；别的书库的同名缓存绝不串过来用。
  /// 没给 scope（磁盘视角的调用方/测试）：先看旧版平铺，再扫各 scope 子目录。
  static Future<Directory?> existingBookDir(String bookPath, {String? scopeKey}) async {
    try {
      final root = await cacheRoot();
      final name = bookDirName(bookPath);
      if (scopeKey != null) {
        await _ensureScopeMigrated(scopeKey);
        final scoped = Directory(_join(_join(root.path, scopeKey), name));
        if (await scoped.exists()) return scoped;
        final legacy = Directory(_join(root.path, name));
        if (await legacy.exists()) return legacy;
        return null;
      }
      final legacy = Directory(_join(root.path, name));
      if (await legacy.exists()) return legacy;
      if (!await root.exists()) return null;
      final scopes = <Directory>[];
      await for (final entity in root.list(followLinks: false)) {
        if (entity is Directory && _isScopeDirName(_baseName(entity.path))) scopes.add(entity);
      }
      scopes.sort((a, b) => a.path.compareTo(b.path));
      for (final scope in scopes) {
        final candidate = Directory(_join(scope.path, name));
        if (await candidate.exists()) return candidate;
      }
      return null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'existingBookDir failed: $e');
      return null;
    }
  }

  /// 相对路径里的一段能不能原样落盘。只有 NUL、`.`、`..` 和超长名字要处理。
  static String _safeSegment(String segment) {
    var name = segment.replaceAll('\x00', '_');
    if (name == '.' || name == '..') name = '_$name';
    if (utf8.encode(name).length > _maxSegmentBytes) {
      final buffer = StringBuffer();
      var bytes = 0;
      for (final rune in name.runes) {
        final width = utf8.encode(String.fromCharCode(rune)).length;
        if (bytes + width > _maxSegmentBytes - 12) break;
        buffer.writeCharCode(rune);
        bytes += width;
      }
      // 接一段原名的哈希，截短后不会和别的长名字撞车。
      name = '$buffer~${WebDavApi.djb2Hex(segment)}';
    }
    return name;
  }

  /// 本地缓存文件路径（书目录 + 相对路径，子文件夹原样保留）。
  static String localFilePath(Directory bookDir, String relPath) {
    final segments = relPath
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .map(_safeSegment)
        .toList();
    if (segments.isEmpty) return _join(bookDir.path, '_');
    return _join(bookDir.path, segments.join(Platform.pathSeparator));
  }

  /// 目录里已经缓存完整的文件：相对书目录的路径 → 字节数。不含清单和残片。
  static Future<Map<String, int>> cachedFilesIn(Directory dir) async {
    return (await _scan(dir)).files;
  }

  static Future<int> cachedFileCountOf(String bookPath, {String? scopeKey}) async {
    final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
    return dir == null ? 0 : (await _scan(dir)).files.length;
  }

  /// 一次 reconcile 同时拿到离线条目和统计，避免启动恢复时扫两遍目录。
  /// 没缓存过返回 null。
  static Future<({List<WebDavEntry> entries, WebDavCacheSummary summary})?> cacheSnapshot(
    String bookPath, {
    String? scopeKey,
  }) async {
    try {
      final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return null;
      final reconciled = await _reconcile(dir, bookPath);
      final expected = reconciled.expected;
      final cachedCount = expected == null
          ? reconciled.files.length
          : expected.where(reconciled.files.containsKey).length;
      final entries = <WebDavEntry>[
        for (final relPath in orderRelPaths(reconciled.files.keys))
          if (expected == null || expected.contains(relPath))
            WebDavEntry.under(bookPath, relPath, size: reconciled.files[relPath]?['size']),
      ];
      return (
        entries: entries,
        summary: WebDavCacheSummary(
          cached: cachedCount,
          total: reconciled.total,
          partialBytes: reconciled.partialBytes,
          complete: reconciled.complete,
        ),
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cacheSnapshot failed: $e');
      return null;
    }
  }

  /// 这本书缓存了多少、整本多少个文件。没缓存过返回 null。
  static Future<WebDavCacheSummary?> cacheSummaryOf(String bookPath, {String? scopeKey}) async {
    return (await cacheSnapshot(bookPath, scopeKey: scopeKey))?.summary;
  }

  /// 只读清单的轻量版（不递归扫磁盘）。文件夹视图给每个子目录挂缓存状态时用：
  /// 一页几百个目录，逐个全盘扫描会把 IO 打爆。
  static Future<WebDavCacheSummary?> cachedManifestCountOf(
    String bookPath, {
    String? scopeKey,
    bool verifyDisk = false,
  }) async {
    try {
      final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return null;
      final manifest = await _readManifest(dir);
      if (manifest == null) return null;
      final files = _filesOf(manifest);
      final total = manifest['total'];
      final expected = manifest['expected'];
      final expectedList = expected is List
          ? [for (final path in expected) if (path is String && path.isNotEmpty) path]
          : null;
      final present = <String>{};
      for (final relPath in files.keys) {
        if (verifyDisk) {
          // 只做逐文件 stat，不递归列目录；文件被系统回收后角标不会继续显示完整。
          final file = File(localFilePath(dir, relPath));
          if (!await file.exists()) continue;
        }
        present.add(relPath);
      }
      final complete = expectedList == null
          ? null
          : expectedList.isNotEmpty && expectedList.every(present.contains);
      final cached = expectedList == null
          ? present.length
          : expectedList.where(present.contains).length;
      return WebDavCacheSummary(
        cached: cached,
        total: total is int ? total : null,
        partialBytes: 0,
        complete: complete,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cachedManifestCountOf failed: $e');
      return null;
    }
  }

  static Future<_Scan> _scan(Directory dir) async {
    final files = <String, int>{};
    var partialBytes = 0;
    final prefix = dir.path.length + 1;
    Future<void> walk(Directory folder) async {
      await for (final entity in folder.list(followLinks: false)) {
        final relPath = entity.path.substring(prefix).replaceAll(Platform.pathSeparator, '/');
        if (entity is Directory) {
          await walk(entity);
        } else if (entity is File) {
          try {
            final length = await entity.length();
            if (relPath == _manifestName || relPath == _manifestTmpName) continue;
            // 残片版本 sidecar 不是音频文件，不能算进缓存清单。
            if (relPath.endsWith(_partMetaSuffix)) continue;
            if (relPath.endsWith(_partSuffix)) {
              if (length > 0) partialBytes += length;
            } else if (length > 0) {
              // 0 字节文件不能算完整缓存：可能是旧 bug/磁盘异常留下的空文件，
              // 拿去播放必失败，也不能让它把 expected 集合判成完整。
              files[relPath] = length;
            }
          } catch (_) {}
        }
      }
    }

    try {
      await walk(dir);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'scan cached files failed: $e');
    }
    return _Scan(files, partialBytes);
  }

  // ---------------------------------------------------------------- 清单

  static Future<Map<String, dynamic>?> _readManifest(Directory dir) async {
    final file = File(_join(dir.path, _manifestName));
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'read manifest failed: $e');
      return null;
    }
  }

  static Future<void> _writeManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> files,
    int? total, {
    required List<String> expected,
  }) async {
    try {
      final target = File(_join(dir.path, _manifestName));
      final tmp = File(_join(dir.path, _manifestTmpName));
      // 先写临时文件再改名：写到一半被杀掉，留下的也还是上一份完整的清单。
      await tmp.writeAsString(
        jsonEncode({
          'v': _manifestVersion,
          'bookPath': bookPath,
          'bookName': bookName,
          'updatedAt': DateTime.now().toIso8601String(),
          // 整本多少个文件 + 期望的相对路径集合：只比数量会把「换了文件但数量
          // 相同」误判成完整，必须按路径身份判断。
          'total': total == null || expected.length > total ? expected.length : total,
          'expected': expected,
          'files': files,
        }),
        flush: true,
      );
      // iOS/Android 上 rename 对已存在的目标是原子替换；不能先删旧文件再改名，
      // 否则删完/改名之间被杀掉会新旧清单都没有。Windows 等平台才退回先删后改名。
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'write manifest failed: $e');
    }
  }

  static String _relPathOfHref(String bookPath, String href) {
    final base = bookPath == '/' ? '' : bookPath;
    if (href.length > base.length && href.startsWith('$base/')) {
      return href.substring(base.length + 1);
    }
    return WebDavHref.nameOf(href);
  }

  /// 把清单和磁盘对一遍，得到「确实在本地、算数」的文件。
  ///
  /// 清单里有、磁盘上没有的（系统回收了缓存）不算数——不然离线时列表里有、一点
  /// 播放却报错。磁盘上有、清单里没有的（清单丢了或写坏了）按实际文件补回来。
  /// 旧版清单以文件名为键、另存了原始路径，这里换算成相对路径。
  static Future<({
    Map<String, Map<String, dynamic>> files,
    int? total,
    Set<String>? expected,
    bool? complete,
    int partialBytes,
    bool upToDate,
  })> _reconcile(
    Directory dir,
    String bookPath,
  ) async {
    final manifest = await _readManifest(dir);
    final recorded = _filesOf(manifest);
    final scan = await _scan(dir);
    final legacy = manifest?['v'] != _manifestVersion;
    final result = <String, Map<String, dynamic>>{};
    recorded.forEach((key, value) {
      if (key.isEmpty) return;
      final info = value is Map ? value : const <String, dynamic>{};
      var relPath = key;
      if (legacy) {
        final href = info['href'];
        final converted = href is String && href.isNotEmpty ? _relPathOfHref(bookPath, href) : key;
        relPath = scan.files.containsKey(converted) ? converted : key;
      }
      final size = scan.files[relPath];
      if (size == null) return;
      result[relPath] = {
        'size': size,
        'at': info['at'],
        'listed': info['listed'] ?? info['listedSize'],
        'etag': info['etag'] ?? '',
        'lm': info['lm'] ?? '',
      };
    });
    scan.files.forEach((relPath, size) {
      result.putIfAbsent(relPath, () => <String, dynamic>{'size': size});
    });
    final total = manifest?['total'];
    final totalValue = total is int ? total : null;
    final rawExpected = manifest?['expected'];
    final expected = rawExpected is List
        ? <String>{
            for (final path in rawExpected)
              if (path is String && path.isNotEmpty) path,
          }
        : null;
    final complete = expected == null
        ? null
        : expected.isNotEmpty && expected.every(result.containsKey);
    final samePaths = result.length == recorded.length && result.keys.every(recorded.containsKey);
    return (
      files: result,
      total: totalValue,
      expected: expected,
      complete: complete,
      partialBytes: scan.partialBytes,
      // 清单丢了、还是旧版的、期望集合缺失、或者和磁盘对不上：跑完这一轮要重写。
      upToDate: !legacy && expected != null && samePaths && totalValue != null,
    );
  }

  static Map<String, dynamic> _filesOf(Map<String, dynamic>? manifest) {
    final files = manifest?['files'];
    return files is Map ? Map<String, dynamic>.from(files) : {};
  }

  /// 本地这份还是不是服务器上那份。
  ///
  /// 优先比 ETag，其次比 Last-Modified；两者都没有时退回比列目录时登记的长度。
  /// 只比长度无法发现「长度没变、内容换了」的文件。
  static bool _sameAsListed(Map<String, dynamic>? meta, WebDavEntry entry) {
    final recordedEtag = meta?['etag'];
    final currentEtag = entry.etag;
    if (recordedEtag is String && recordedEtag.isNotEmpty && currentEtag.isNotEmpty) {
      return recordedEtag == currentEtag;
    }
    final recordedLm = meta?['lm'];
    final currentLm = entry.lastModified;
    if (recordedLm is String && recordedLm.isNotEmpty && currentLm.isNotEmpty) {
      return recordedLm == currentLm;
    }
    final listed = entry.contentLength;
    final recorded = meta?['listed'];
    // 当初没记下服务器报的大小时不比：拿不到大小的服务器不该导致每次都重下。
    if (recorded is! int || listed == null || listed <= 0) return true;
    return recorded == listed;
  }

  /// 离线恢复：这本书已缓存文件的播放列表，顺序和在线时逐项一致。
  static Future<List<WebDavEntry>> loadCachedEntries(String bookPath, {String? scopeKey}) async {
    return (await cacheSnapshot(bookPath, scopeKey: scopeKey))?.entries ?? const [];
  }

  /// 清单里记录过版本、但和当前播放列表对不上的本地文件（服务器原地换过内容）。
  ///
  /// 只做 manifest 比对、不扫盘：调用方已经扫描/持有 `cached` 时用它判断该不该
  /// 继续用本地文件。旧版清单没有可靠路径映射，返回空（无法确认，不误删）。
  static Future<Set<String>> stalePathsFor(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) async {
    try {
      final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return const <String>{};
      final manifest = await _readManifest(dir);
      if (manifest == null || manifest['v'] != _manifestVersion) return const <String>{};
      final recorded = _filesOf(manifest);
      final stale = <String>{};
      for (final entry in playlist) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = recorded[relPath];
        if (meta is Map) {
          final metaMap = Map<String, dynamic>.from(meta);
          if (!_sameAsListed(metaMap, entry)) stale.add(relPath);
        }
      }
      return stale;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'stalePathsFor failed: $e');
      return const <String>{};
    }
  }

  /// 丢掉已确认过期的本地文件（连同残片 sidecar），让接下来的播放/缓存走网络。
  static Future<void> discardCachedFiles(
    String bookPath,
    Iterable<String> relPaths, {
    String? scopeKey,
  }) async {
    try {
      final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return;
      for (final relPath in relPaths) {
        final target = File(localFilePath(dir, relPath));
        try {
          if (await target.exists()) await target.delete();
        } catch (e) {
          LogUtils.loge('WEBDAV', 'delete stale ${target.path} failed: $e');
        }
        await _deletePart(File('${target.path}$_partSuffix'));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'discardCachedFiles failed: $e');
    }
  }

  // ---------------------------------------------------------------- 统计

  /// 所有排队中和正在下载的任务。
  static List<WebDavDownloadProgress> activeDownloads() {
    final result = <WebDavDownloadProgress>[];
    for (final job in _queue) {
      final progress = _progress[job.key];
      result.add(WebDavDownloadProgress(
        bookPath: job.bookPath,
        bookName: job.bookName,
        done: progress?[0] ?? 0,
        total: job.files.length,
        waiting: _waitOf(job),
      ));
    }
    final active = _active;
    if (active != null) {
      final progress = _progress[active.key];
      result.add(WebDavDownloadProgress(
        bookPath: active.bookPath,
        bookName: active.bookName,
        done: progress?[0] ?? 0,
        total: active.files.length,
      ));
    }
    return result;
  }

  static WebDavDownloadWait _waitOf(_DownloadJob job) {
    if (WebDavNetwork.isOffline) return WebDavDownloadWait.network;
    if (!job.manual && WebDavPrefs.wifiOnly && WebDavNetwork.isCellular) {
      return WebDavDownloadWait.wifi;
    }
    return WebDavDownloadWait.turn;
  }

  /// 这本书有没有任务在排/在传。给了 [scopeKey] 只看这本书库的。
  static bool isDownloading(String bookPath, {String? scopeKey}) {
    bool matches(_DownloadJob job) =>
        job.bookPath == bookPath && (scopeKey == null || job.scopeKey == scopeKey);
    final active = _active;
    return (active != null && matches(active)) || _queue.any(matches);
  }

  static bool _hasJobForDir(String dirName, {String? scopeKey}) {
    bool matches(_DownloadJob job) =>
        bookDirName(job.bookPath) == dirName && (scopeKey == null || job.scopeKey == scopeKey);
    return (_active != null && matches(_active!)) || _queue.any(matches);
  }

  static Future<List<WebDavCachedBook>> listCachedBooks() async {
    final result = <WebDavCachedBook>[];
    // 磁盘视角：各 scope 子目录里的书目录 + 还没迁移走的旧版平铺书目录，全列。
    final dirs = <Directory>[];
    try {
      final root = await cacheRoot();
      if (!await root.exists()) return result;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (_isScopeDirName(_baseName(entity.path))) {
          await for (final child in entity.list(followLinks: false)) {
            if (child is Directory) dirs.add(child);
          }
        } else {
          dirs.add(entity);
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'listCachedBooks failed: $e');
      return result;
    }
    for (final dir in dirs) {
      // 一本坏了不影响其它的：错误记下来，接着看下一本。
      try {
        final dirName = _baseName(dir.path);
        final parentName = _baseName(dir.parent.path);
        final inScope = _isScopeDirName(parentName);
        final scan = await _scan(dir);
        if (scan.files.isEmpty && scan.partialBytes == 0) {
          // 空目录（清单坏了、或者文件被系统回收了）：没东西可留，收掉。
          if (_hasJobForDir(dirName, scopeKey: inScope ? parentName : null)) continue;
          await dir.delete();
          continue;
        }
        final manifest = await _readManifest(dir);
        final pathInManifest = manifest?['bookPath'];
        final nameInManifest = manifest?['bookName'];
        final total = manifest?['total'];
        final expected = manifest?['expected'];
        final complete = expected is List
            ? expected.isNotEmpty &&
                expected.every((path) => path is String && path.isNotEmpty && scan.files.containsKey(path))
            : null;
        // 目录在某个书库的 scope 子目录下时记录 scopeKey（旧版平铺的没有）。
        result.add(WebDavCachedBook(
          bookPath: pathInManifest is String ? pathInManifest : '',
          bookName: nameInManifest is String && nameInManifest.isNotEmpty
              ? nameInManifest
              : dirName.substring(dirName.indexOf('_') + 1),
          dirPath: dir.path,
          scopeKey: inScope ? parentName : null,
          fileCount: scan.files.length,
          totalBytes: scan.files.values.fold(0, (sum, size) => sum + size),
          partialBytes: scan.partialBytes,
          total: total is int ? total : null,
          complete: complete,
        ));
      } catch (e) {
        LogUtils.loge('WEBDAV', 'listCachedBooks: ${dir.path}: $e');
      }
    }
    result.sort((a, b) {
      final byName = compareNames(a.bookName, b.bookName);
      return byName != 0 ? byName : a.bookPath.compareTo(b.bookPath);
    });
    return result;
  }

  // ---------------------------------------------------------------- 封面

  static Future<Directory> _coversRoot() async {
    await cacheRoot(); // 确保应用缓存目录已经解析过
    return Directory(_join(_cacheRootPath!, _coversDirName));
  }

  /// 封面缓存文件名。按书库加前缀：两台服务器都有 /Books/封面.jpg 时，
  /// 各自的封面不会互相覆盖。
  static String _coverFileName(String hrefPath) {
    final hash = WebDavApi.djb2Hex(hrefPath);
    final scope = WebDavStore.currentScopeKey;
    return scope.isEmpty ? '$hash.img' : '${scope}_$hash.img';
  }

  /// 已经存到本地的封面文件；没有返回 null。
  static Future<File?> cachedCoverFile(String hrefPath) async {
    try {
      final root = await _coversRoot();
      final scoped = File(_join(root.path, _coverFileName(hrefPath)));
      if (await scoped.exists()) return scoped;
      final scope = WebDavStore.currentScopeKey;
      if (scope.isEmpty) return null;
      // 旧版封面平铺在目录下、没有书库前缀：搬到当前书库再用。
      final legacy = File(_join(root.path, '${WebDavApi.djb2Hex(hrefPath)}.img'));
      if (!await legacy.exists()) return null;
      try {
        await legacy.rename(scoped.path);
        return scoped;
      } catch (_) {
        return legacy;
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cachedCoverFile failed: $e');
      return null;
    }
  }

  /// 把封面图存到本地，下次打开书架不用再去服务器取。
  static Future<File?> saveCoverBytes(String hrefPath, Uint8List bytes) async {
    try {
      final root = await _coversRoot();
      if (!await root.exists()) await root.create(recursive: true);
      final file = File(_join(root.path, _coverFileName(hrefPath)));
      await file.writeAsBytes(bytes, flush: true);
      // 旧版没有书库前缀的封面：当前书库已经存了新的一份，旧图删掉，免得以后串读。
      final legacy = File(_join(root.path, '${WebDavApi.djb2Hex(hrefPath)}.img'));
      if (legacy.path != file.path && await legacy.exists()) await legacy.delete();
      return file;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'saveCoverBytes failed: $e');
      return null;
    }
  }

  static Future<int> _directoryBytes(Directory dir) async {
    var total = 0;
    try {
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        try {
          total += await entity.length();
        } catch (_) {}
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'directoryBytes failed: $e');
    }
    return total;
  }

  static Future<int> totalCacheBytes() async {
    try {
      return await _directoryBytes(await cacheRoot()) + await _directoryBytes(await _coversRoot());
    } catch (e) {
      LogUtils.loge('WEBDAV', 'totalCacheBytes failed: $e');
      return 0;
    }
  }

  /// 音频文件缓存（各书目录，含音频和它们的清单）占多少字节。
  static Future<int> audioCacheBytes() async {
    var total = 0;
    try {
      final root = await cacheRoot();
      if (!await root.exists()) return 0;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        if (entity.path.endsWith(_coversDirName)) continue;
        total += await _directoryBytes(entity);
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'audioCacheBytes failed: $e');
    }
    return total;
  }

  /// 系统缓存（封面目录 + 根目录下的零散文件）= 总量 - 音频。
  static Future<int> systemCacheBytes() async {
    final total = await totalCacheBytes();
    final audio = await audioCacheBytes();
    return total > audio ? total - audio : 0;
  }

  /// 只清系统缓存（封面等），音频文件和书单一个都不动。
  static Future<bool> deleteSystemCache() async {
    var ok = true;
    try {
      ok = await _removeDir(await _coversRoot()) && ok;
      final root = await cacheRoot();
      if (await root.exists()) {
        // 根目录下凡是带清单的目录都是书，不动；其余的（残留目录/散文件）清掉。
        await for (final entity in root.list(followLinks: false)) {
          if (entity is Directory) {
            if (entity.path.endsWith(_coversDirName)) continue;
            // scope 目录是新布局的书库层：里面的书目录另有判断，不整个当残留删。
            if (_isScopeDirName(_baseName(entity.path))) continue;
            if (await File(_join(entity.path, _manifestName)).exists()) continue;
            // 清单没了/写坏了，但目录里（任意深度）看得到音频：多半是被删过
            // 清单的缓存，留着（清系统缓存不能误删音频）；真没音频的才算残留。
            if (await _containsAudioDeep(entity)) continue;
            ok = await _removeDir(entity) && ok;
          } else if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {
              ok = false;
            }
          }
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteSystemCache failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 目录里任意深度有没有音频文件。manifest 被删掉/写坏的书目录靠这个在
  /// 「清系统缓存」时幸存；必须递归检查，多碟书可能是 `Disc1/CD1/01.mp3`。
  static Future<bool> _containsAudioDeep(Directory dir) async {
    try {
      final files = (await _scan(dir)).files;
      return files.keys.any((relPath) {
        final name = relPath.split('/').last;
        return audioExtensions.contains(extensionOf(name));
      });
    } catch (e) {
      LogUtils.loge('WEBDAV', 'scan audio in ${dir.path} failed: $e');
    }
    // 扫描失败时按「可能有音频」处理，宁可留着也不误删。
    return true;
  }

  // ---------------------------------------------------------------- 下载

  /// 自动缓存向前预取的集数（当前集正在流式播放，不重复下载）。
  static const int autoCacheAhead = 5;

  /// 正在播放的书（由 [WebDavPlayback] 更新）：容量淘汰时绝不删它。
  static String? _playingKey;

  /// 手动缓存因空间不足被暂停时通知界面（main 里接到 Toast）。
  static void Function()? onStorageLow;

  static void notePlaying(String bookPath, String? scopeKey) {
    _playingKey = scopeKey == null || bookPath.isEmpty ? null : '$scopeKey|$bookPath';
  }

  /// 把整本书加进下载队列。
  ///
  /// [manual] 为 true 是用户在界面上点的，不受「自动缓存」和「仅 Wi-Fi」限制；
  /// [priority] 为 true 时插到队首（正在播放的书用）。
  /// [priorityStartIndex] 之后的文件先下，听完当前这集时下一集大概率已经就绪。
  static void downloadBook({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> files,
    bool manual = false,
    int priorityStartIndex = 0,
    bool priority = false,
    int? autoAhead,
    int? limit,
    Set<String>? refreshPaths,
    Map<String, int>? knownCached,
  }) {
    if (files.isEmpty) return;
    if (!manual && !WebDavPrefs.autoCache) return;
    _ensureListening();
    // 手动缓存/文件夹视图缓存要整份；自动缓存只预取当前集之后的几集。
    final ahead = manual ? null : autoAhead;

    // 书库身份（服务器/根路径/账号）跟着任务走：同路径的书在两台服务器上
    // 是两个任务、两份缓存，互不合并、互不覆盖。
    final scopeKey = WebDavApi(config).scopeKey;
    final jobKey = '$scopeKey|$bookPath';
    final queuedIndex = _queue.indexWhere((job) => job.key == jobKey);
    if (queuedIndex >= 0) {
      // 还在排队：合并成一份更全的清单，别再排一个重复的。
      final queued = _queue[queuedIndex];
      final wasManual = queued.manual;
      _mergeInto(queued, files);
      queued.refreshPaths.addAll(refreshPaths ?? const <String>{});
      queued.manual = wasManual || manual;
      queued.config = config;
      if (bookName.isNotEmpty) queued.bookName = bookName;
      // 自动预取每一集都会来合并一次：不能把用户手动选的「从当前集往后 N 集」
      // 起点一路推着走，否则最早那几集永远轮不到。只有手动任务本身收到新的
      // 手动请求、或者自动任务收到新起点时才更新。
      if (!wasManual || manual) queued.priorityStartIndex = priorityStartIndex;
      if (manual) {
        queued.autoAhead = null;
        queued.manualLimit = _mergeLimit(wasManual ? queued.manualLimit : -1, limit);
      } else if (queued.autoAhead != null && ahead != null) {
        queued.autoAhead = ahead;
      }
      if (priority && queuedIndex > 0) _queue.insert(0, _queue.removeAt(queuedIndex));
      return;
    }
    final active = _active;
    if (active != null && active.key == jobKey && !active.isCancelled) {
      // 正在传：把新清单并进去；当前这轮用的是启动时的快照，结束后再补一轮。
      final wasManual = active.manual;
      final beforeLength = active.files.length;
      final beforeStart = active.priorityStartIndex;
      final beforeAhead = active.autoAhead;
      final beforeLimit = active.manualLimit;
      final beforeRefresh = active.refreshPaths.length;
      final beforePaths = {for (final entry in active.files) entry.relPathUnder(active.bookPath)};
      _mergeInto(active, files);
      active.refreshPaths.addAll(refreshPaths ?? const <String>{});
      active.manual = wasManual || manual;
      active.config = config;
      if (bookName.isNotEmpty) active.bookName = bookName;
      if (!wasManual || manual) active.priorityStartIndex = priorityStartIndex;
      if (manual) {
        active.autoAhead = null;
        active.manualLimit = _mergeLimit(wasManual ? active.manualLimit : -1, limit);
      } else if (active.autoAhead != null && ahead != null) {
        active.autoAhead = ahead;
      }
      final afterPaths = {for (final entry in active.files) entry.relPathUnder(active.bookPath)};
      if (active.files.length != beforeLength ||
          !_samePathSet(beforePaths, afterPaths) ||
          active.priorityStartIndex != beforeStart ||
          active.autoAhead != beforeAhead ||
          active.manualLimit != beforeLimit ||
          active.refreshPaths.length != beforeRefresh) {
        active.needsAnotherPass = true;
      }
      return;
    }

    final job = _DownloadJob(
      config: config,
      scopeKey: scopeKey,
      bookPath: bookPath,
      bookName: bookName,
      files: files,
      manual: manual,
      priorityStartIndex: priorityStartIndex,
    )
      ..autoAhead = ahead
      ..manualLimit = manual ? limit : null;
    job.refreshPaths.addAll(refreshPaths ?? const <String>{});
    if (priority) {
      _queue.insert(0, job);
    } else {
      _queue.add(job);
    }
    _progress[jobKey] = [_progress[jobKey]?[0] ?? 0, files.length];
    // 自动预取只是后台补几集，没必要为进度条再扫一遍盘；手动缓存才先数一遍。
    if (ahead == null || knownCached != null) {
      unawaited(_primeProgress(job, knownCached: knownCached));
    }
    unawaited(_pump());
  }

  /// 合并两个手动缓存范围：-1 表示之前是自动任务（没设范围），null 表示到最后一集。
  static int? _mergeLimit(int? current, int? next) {
    if (current != null && current < 0) return next;
    if (current == null || next == null) return null;
    return current > next ? current : next;
  }

  static bool _samePathSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.every(b.contains);

  static void _mergeInto(
    _DownloadJob job,
    List<WebDavEntry> files,
  ) {
    // 以更全的清单为主：文件夹视图/旧列表这种子集不能把完整清单降级或改序。
    final incomingIsFuller = files.length >= job.files.length;
    final base = incomingIsFuller ? files : job.files;
    final extra = incomingIsFuller ? job.files : files;
    final known = {for (final entry in base) entry.relPathUnder(job.bookPath)};
    job.files = List<WebDavEntry>.unmodifiable([
      ...base,
      for (final entry in extra)
        if (!known.contains(entry.relPathUnder(job.bookPath))) entry,
    ]);
    _progress[job.key] = [_progress[job.key]?[0] ?? 0, job.files.length];
    // 合并时不再重扫整本书：自动预取每切一集都会合并一次，手动任务
    // （autoAhead == null）以前会因此每集递归扫一遍缓存目录。任务真正开跑时
    // _run 会用 reconcile 结果把进度校正到准确值。
  }

  /// 排队中的任务先把「已经缓存了几个」数出来，进度条一上来就是对的。
  ///
  /// [knownCached] 由播放侧刚扫过的目录结果传进来时不再重复扫盘：一次播放
  /// 里 cachedFilesIn + prime + reconcile 三次全量递归太浪费。
  static Future<void> _primeProgress(_DownloadJob job, {Map<String, int>? knownCached}) async {
    try {
      var cached = knownCached;
      if (cached == null) {
        final dir = await existingBookDir(job.bookPath, scopeKey: job.scopeKey);
        if (dir == null) return;
        cached = (await _scan(dir)).files;
      }
      var done = 0;
      for (final entry in job.files) {
        if (cached.containsKey(entry.relPathUnder(job.bookPath))) done++;
      }
      final current = job.files;
      if (identical(_active, job) || _queue.contains(job)) {
        _progress[job.key] = [done, current.length];
        _fire(WebDavCacheEvent(bookPath: job.bookPath, done: done, total: current.length, finished: false));
      }
    } catch (_) {}
  }

  /// 取消下载：排队中的直接移除，正在传的在下一段数据到达前停下（残片留着续传）。
  /// 给了 [scopeKey] 只取消这本书库的；没给则同路径的任务（任何书库）都取消。
  static void cancelDownload(String bookPath, {String? scopeKey}) {
    _dropQueued(bookPath, scopeKey: scopeKey);
    final active = _active;
    final activeMatches = active != null &&
        active.bookPath == bookPath &&
        (scopeKey == null || active.scopeKey == scopeKey);
    if (activeMatches) {
      active.abort(_AbortReason.cancelled);
    } else if (!_queue.any((job) =>
        job.bookPath == bookPath && (scopeKey == null || job.scopeKey == scopeKey))) {
      _removeProgressFor(bookPath, scopeKey: scopeKey);
    }
  }

  static void cancelAllDownloads() {
    for (final job in List<_DownloadJob>.of(_queue)) {
      _dropQueued(job.bookPath, scopeKey: job.scopeKey);
    }
    _active?.abort(_AbortReason.cancelled);
    if (_active == null) _progress.clear();
  }

  static void _dropQueued(String bookPath, {String? scopeKey}) {
    final doomed = _queue
        .where((job) => job.bookPath == bookPath && (scopeKey == null || job.scopeKey == scopeKey))
        .toList();
    for (final job in doomed) {
      _queue.remove(job);
      if (!_queue.any((other) => other.key == job.key)) _progress.remove(job.key);
      _fire(WebDavCacheEvent(bookPath: bookPath, done: 0, total: job.files.length, finished: true));
    }
  }

  /// 清掉这本书的进度记录。_progress 按 `scope|bookPath` 复合键记：给了 scope
  /// 只清那一个；没给把所有书库下同路径的都清掉。
  static void _removeProgressFor(String bookPath, {String? scopeKey}) {
    if (scopeKey != null) {
      _progress.remove('$scopeKey|$bookPath');
      return;
    }
    _progress.removeWhere((key, _) => key.endsWith('|$bookPath'));
  }

  /// 网络变了、开关改了之后叫一声，让等着的任务再看一眼能不能接着传。
  static void kick() {
    // 关掉自动缓存、打开「仅 Wi-Fi」：正在跑的自动任务也要立刻停（保留残片），
    // 不能让它把整本书传完才生效。
    final active = _active;
    if (active != null && !active.manual && !_isRunnable(active)) {
      active.abort(_AbortReason.interrupted);
    }
    unawaited(_pump());
  }

  static void _ensureListening() {
    if (_listeningNetwork) return;
    _listeningNetwork = true;
    WebDavNetwork.status.addListener(_onNetworkChanged);
  }

  static void _onNetworkChanged() {
    if (!WebDavNetwork.isOffline) {
      // 网络回来了是个明确的信号：等着的任务不用再等退避时间，马上可以试。
      for (final job in _queue) {
        job.notBefore = null;
      }
    }
    unawaited(_pump());
  }

  /// 现在这个任务允许传吗。离线时一律等；自动缓存另受「仅 Wi-Fi」约束。
  static bool _isRunnable(_DownloadJob job) {
    if (WebDavNetwork.isOffline) return false;
    return job.manual || (WebDavPrefs.autoCache && WebDavNetwork.allowsAutoDownload());
  }

  /// 把缓存总量压到「设置 → 缓存上限」以内（0 = 不限）。
  ///
  /// 淘汰顺序按最后收听时间（没有进度记录的算最旧），跳过正在播放、正在下载的
  /// 书和旧版无书库身份的目录。返回是否真的删过东西。
  ///
  /// 全量扫描缓存目录是纯 I/O：任务结束后的自动检查 5 分钟内最多一次；
  /// 用户刚改上限时传 [force] 立即执行。
  static Future<bool> enforceCacheLimit({bool force = false}) => _enforceCacheLimit(force: force);

  static DateTime _lastLimitCheck = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<bool> _enforceCacheLimit({String? keepPath, String? keepScope, bool force = false}) async {
    final limitMb = WebDavPrefs.cacheLimitMb;
    if (limitMb <= 0) return false;
    final now = DateTime.now();
    if (!force && now.difference(_lastLimitCheck) < const Duration(minutes: 5)) return false;
    _lastLimitCheck = now;
    final limit = limitMb * 1024 * 1024;
    var removed = false;
    try {
      // 旧版平铺目录没有 scope，不会进淘汰候选；先按当前书库迁移一次，
      // 否则升级用户可能永远压不到上限以下。
      final currentScope = WebDavStore.currentScopeKey;
      if (currentScope.isNotEmpty) await _ensureScopeMigrated(currentScope);
      final books = await listCachedBooks();
      var total = 0;
      for (final book in books) {
        total += book.totalBytes + book.partialBytes;
      }
      if (total <= limit) return false;
      final playing = _playingKey;
      DateTime lastUsed(WebDavCachedBook book, String scope) {
        final progress = WebDavStore.loadProgress(book.bookPath, scopeKey: scope);
        return DateTime.tryParse(progress?.updatedAt ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0);
      }

      final candidates = <({WebDavCachedBook book, String scope})>[];
      for (final book in books) {
        final scope = book.scopeKey;
        if (scope == null || book.bookPath.isEmpty) continue;
        if ('$scope|${book.bookPath}' == playing) continue;
        if (keepPath != null && book.bookPath == keepPath && scope == keepScope) continue;
        if (isDownloading(book.bookPath, scopeKey: scope)) continue;
        candidates.add((book: book, scope: scope));
      }
      candidates.sort((a, b) => lastUsed(a.book, a.scope).compareTo(lastUsed(b.book, b.scope)));
      for (final item in candidates) {
        if (total <= limit) break;
        if (await deleteCachedBook(item.book)) {
          total -= item.book.totalBytes + item.book.partialBytes;
          removed = true;
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'enforce cache limit failed: $e');
    }
    return removed;
  }

  static _DownloadJob? _takeRunnable() {
    final now = DateTime.now();
    for (var i = 0; i < _queue.length; i++) {
      final job = _queue[i];
      if (!job.manual && !WebDavPrefs.autoCache) {
        // 用户把自动缓存关了：排着队的自动任务不再传。
        _queue.removeAt(i);
        _finish(job);
        i--;
        continue;
      }
      final notBefore = job.notBefore;
      if (notBefore != null && notBefore.isAfter(now)) continue;
      if (!_isRunnable(job)) continue;
      return _queue.removeAt(i);
    }
    return null;
  }

  static Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    try {
      while (true) {
        final job = _takeRunnable();
        if (job == null) break;
        _active = job;
        // 重试的任务对象会被复用：先换一个新的「已停」信号，删除流程等的才是这一轮。
        job.beginRun();
        final _RunOutcome outcome;
        try {
          outcome = await _run(job);
        } finally {
          _active = null;
          if (!job.settled.isCompleted) job.settled.complete();
        }
        if (outcome == _RunOutcome.interrupted && _scheduleRetry(job)) {
          // 放回队首：等网络回来、或者退避时间到了，从残片接着传。
          // 重试会重新读 job.files/priorityStartIndex，不需要再补一轮。
          job.needsAnotherPass = false;
          _queue.insert(0, job);
          continue;
        }
        if (outcome == _RunOutcome.done && job.needsAnotherPass) {
          // 这一轮运行期间并进来了新文件/新起点：再补一轮。
          job.needsAnotherPass = false;
          _queue.insert(0, job);
          continue;
        }
        _finish(job);
        if (outcome == _RunOutcome.done) {
          unawaited(_enforceCacheLimit(keepPath: job.bookPath, keepScope: job.scopeKey));
        }
      }
    } finally {
      _pumping = false;
      _scheduleWake();
    }
  }

  static bool _scheduleRetry(_DownloadJob job) {
    job.interruptions++;
    if (job.interruptions > retryDelays.length) return false;
    job.abortReason = null;
    job.notBefore = DateTime.now().add(retryDelays[job.interruptions - 1]);
    return true;
  }

  /// 队伍里还有等着（等网络、等退避）的任务时，定个闹钟到时候再看一眼。
  static void _scheduleWake() {
    _wakeTimer?.cancel();
    _wakeTimer = null;
    if (_queue.isEmpty) return;
    var delay = _pollInterval;
    final now = DateTime.now();
    for (final job in _queue) {
      final notBefore = job.notBefore;
      if (notBefore == null) continue;
      final remaining = notBefore.difference(now);
      if (remaining < delay) delay = remaining;
    }
    if (delay.isNegative) delay = Duration.zero;
    _wakeTimer = Timer(delay, () {
      _wakeTimer = null;
      unawaited(_pump());
    });
  }

  static void _finish(_DownloadJob job) {
    // 先读再删：进度要随结束事件一起发出去。
    final done = _progress[job.key]?[0] ?? 0;
    // 同一本书还有别的任务在排队时，进度条留给那一个用。
    if (!_queue.any((other) => other.key == job.key)) _progress.remove(job.key);
    _fire(WebDavCacheEvent(
      bookPath: job.bookPath,
      done: done,
      total: job.files.length,
      finished: true,
      failed: job.failedFiles,
    ));
  }

  static void _fire(WebDavCacheEvent event) {
    try {
      _eventBus?.fire(event);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'fire cache event failed: $e');
    }
  }

  static Future<_RunOutcome> _run(_DownloadJob job) async {
    final bookPath = job.bookPath;
    final files = job.files;
    // 这一份清单就是「这本书应该有哪些文件」的身份集合：完整性按路径集合判断，
    // 不能只看文件数量（数量相同但换了集数的缓存不是完整书）。
    final expectedPaths = <String>[for (final entry in files) entry.relPathUnder(bookPath)];
    void watchNetwork() {
      if (!_isRunnable(job)) job.abort(_AbortReason.interrupted);
    }

    WebDavNetwork.status.addListener(watchNetwork);
    try {
      final root = await cacheRoot();
      if (!await root.exists()) await root.create(recursive: true);
      final dir = await _bookDir(bookPath, scopeKey: job.scopeKey);
      if (!await dir.exists()) await dir.create(recursive: true);

      final reconciled = await _reconcile(dir, bookPath);
      final recorded = reconciled.files;

      // 先算实际下载范围：空间预检只能按这一轮真正要下的文件算，不能按整本
      // （自动预取几集、手动「接下来 50 集」都不该被整本书的大小挡住）。
      final start = _clampIndex(job.priorityStartIndex, files.length);
      final ahead = job.manual ? null : job.autoAhead;
      final List<int> order;
      if (ahead != null) {
        // 自动缓存只预取当前集之后的几集：当前集正在流式播放，不重复下载；
        // 已经听过的集也不再回补。唯一例外：当前集在 refreshPaths 里（服务器
        // 原地换了内容），这一集必须重下，否则会一直缓存旧的。
        final currentRel = files[start].relPathUnder(bookPath);
        final first = job.refreshPaths.contains(currentRel) ? start : start + 1;
        final end = math.min(start + 1 + ahead, files.length);
        order = <int>[for (var i = first; i < end; i++) i];
      } else {
        // 手动缓存：从当前/上次听到的集往后，最多 limit 集；不再回头补前面的。
        final limit = job.manualLimit;
        final end = limit == null || limit <= 0 ? files.length : math.min(start + limit, files.length);
        order = <int>[for (var i = start; i < end; i++) i];
      }

      // 空间不够就别开传：写到一半 ENOSPC 会留下残片、还可能拖垮系统。
      // 只算 order 里真正要写的字节：已缓存且版本没变的跳过，有可续传残片的
      // 只算剩余部分。
      final free = await StorageSpace.freeBytes();
      if (free != null) {
        var need = 0;
        for (final index in order) {
          final entry = files[index];
          final relPath = entry.relPathUnder(bookPath);
          final target = File(localFilePath(dir, relPath));
          final meta = recorded[relPath];
          if (meta != null && _sameAsListed(meta, entry) && await target.exists()) continue;
          final expectedBytes = entry.contentLength ?? 0;
          final part = File('${target.path}$_partSuffix');
          if (expectedBytes > 0 &&
              await part.exists() &&
              _partVersionMatches(await _readPartMeta(part), entry, expectedBytes)) {
            final length = await part.length();
            need += expectedBytes > length ? expectedBytes - length : 0;
          } else {
            need += expectedBytes;
          }
        }
        if (free < need + minFreeReserveBytes) {
          LogUtils.logw('WEBDAV', 'low storage: free=$free need=$need, defer $bookPath');
          // 手动缓存是用户明确点的：提示一次，别让它无声无息地停住。
          if (job.manual && !job.storageWarned) {
            job.storageWarned = true;
            try {
              onStorageLow?.call();
            } catch (e) {
              LogUtils.loge('WEBDAV', 'storage low callback failed: $e');
            }
          }
          job.abort(_AbortReason.interrupted);
          return _RunOutcome.interrupted;
        }
      }
      // 只多不少：文件夹视图缓存的可能是这本书的一部分，别把总数改小了。
      var total = reconciled.total ?? 0;
      if (files.length > total) total = files.length;
      // 清单需要重写（丢了、旧版的、对不上）而这一轮一个文件都没下：结束时补写一次。
      var manifestStale = !(reconciled.upToDate && total == reconciled.total);
      var filesSinceManifest = 0;
      var lastManifestWrite = DateTime.now();
      final api = WebDavApi(job.config);
      var done = 0;
      for (final entry in files) {
        if (recorded.containsKey(entry.relPathUnder(bookPath))) done++;
      }
      _progress[job.key] = [done, files.length];
      _fire(WebDavCacheEvent(bookPath: bookPath, done: done, total: files.length, finished: false));

      var consecutiveFailures = 0;
      for (final index in order) {
        if (job.abortReason != null) break;
        // 关掉自动缓存、或者在蜂窝下打开「仅 Wi-Fi」：每个文件前再确认一次，
        // 不能等整本书传完才生效。
        if (!job.manual && !_isRunnable(job)) {
          job.abort(_AbortReason.interrupted);
          break;
        }
        if (!await dir.exists()) break; // 缓存被清掉了
        final entry = files[index];
        final relPath = entry.relPathUnder(bookPath);
        final target = File(localFilePath(dir, relPath));
        // 已经登记过的文件重下（服务器内容变了）时，done 里已经算过它一次了，
        // 成功后不能再加，否则进度会出现 2/1。
        final wasRecorded = recorded.containsKey(relPath);
        if (wasRecorded &&
            _sameAsListed(recorded[relPath], entry) &&
            await target.exists()) {
          continue;
        }
        final result = await _downloadFile(api, job, entry, target);
        // 中断、取消都要把结果带回去：任务层据此决定是排队等网络、隔一会儿重试，还是就此结束。
        if (result == _FileResult.cancelled) return _RunOutcome.cancelled;
        if (result == _FileResult.interrupted) return _RunOutcome.interrupted;
        if (result == _FileResult.failed) {
          job.failedFiles++;
          consecutiveFailures++;
          // 连着两个都下不下来，多半是服务器或登录状态出了问题，剩下的先不试了。
          if (consecutiveFailures >= 2) break;
        } else {
          consecutiveFailures = 0;
          // 这一轮有实际进展：清零「连续中断」计数。否则长书在弱网下累计断几次
          // 就再也不自动重试了。
          job.interruptions = 0;
          recorded[relPath] = {
            'size': await target.length(),
            'at': DateTime.now().toIso8601String(),
            'listed': entry.contentLength,
            'etag': entry.etag,
            'lm': entry.lastModified,
          };
          if (!wasRecorded) done++;
          manifestStale = true;
          filesSinceManifest++;
          final now = DateTime.now();
          // 每下完一个文件就重写整份清单，大书是 O(n²) 的写盘；攒一批再写。
          if (filesSinceManifest >= 10 ||
              now.difference(lastManifestWrite) >= const Duration(seconds: 5)) {
            if (await dir.exists()) {
              await _writeManifest(
                dir,
                bookPath,
                job.bookName,
                recorded,
                total,
                expected: expectedPaths,
              );
              filesSinceManifest = 0;
              lastManifestWrite = now;
              manifestStale = false;
            }
          }
        }
        _progress[job.key] = [done, files.length];
        _fire(WebDavCacheEvent(
          bookPath: bookPath,
          done: done,
          total: files.length,
          finished: false,
          failed: job.failedFiles,
        ));
      }
      // 中断/取消时也尽量落一次清单（目录已经没了就跳过）：保住已下文件的 ETag，
      // 下次续传不用退回只比长度。
      if (manifestStale && recorded.isNotEmpty && await dir.exists()) {
        await _writeManifest(
          dir,
          bookPath,
          job.bookName,
          recorded,
          total,
          expected: expectedPaths,
        );
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'download failed for $bookPath: $e');
      // 目录建不出来、清单损坏这类异常不能当成「完整下完，0 失败」报给界面。
      job.failedFiles++;
    } finally {
      WebDavNetwork.status.removeListener(watchNetwork);
    }
    final reason = job.abortReason;
    if (reason == null) return _RunOutcome.done;
    return reason == _AbortReason.cancelled ? _RunOutcome.cancelled : _RunOutcome.interrupted;
  }

  /// `Content-Range: bytes 100-999/1234` → (100, 999, 1234)；解析不了的返回 null。
  static (int, int, int?)? _parseContentRange(String value) {
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null) return null;
    final total = match.group(3)!;
    return (int.parse(match.group(1)!), int.parse(match.group(2)!), total == '*' ? null : int.parse(total));
  }

  static int _clampIndex(int index, int length) {
    return index < 0 || index >= length ? 0 : index;
  }

  static _FileResult _resultOf(_AbortReason? reason, _FileResult orElse) {
    if (reason == _AbortReason.cancelled) return _FileResult.cancelled;
    if (reason == _AbortReason.interrupted) return _FileResult.interrupted;
    return orElse;
  }

  static bool _isNetworkError(Object error) {
    if (error is SocketException || error is TimeoutException || error is HandshakeException) {
      return true;
    }
    if (error is http.ClientException) return true;
    return error is IOException && error is! FileSystemException;
  }

  static Future<void> _truncate(File part, int length) async {
    // 必须用 append 打开：writeOnly 一打开就把已有内容清空，再 truncate 到更长的
    // 位置就成了一段全零（续传出来的音频前面全是静音）。
    final handle = await part.open(mode: FileMode.append);
    try {
      await handle.truncate(length);
    } finally {
      await handle.close();
    }
  }

  /// 断点残片的版本信息（sidecar）：记录下载时的 ETag / Last-Modified / 预期大小
  /// 和进程会话号。跨启动没有版本校验的残片一律不续传，避免拼接不同版本的音频。
  static const String _partMetaSuffix = '.meta';
  static final String _sessionId = DateTime.now().microsecondsSinceEpoch.toRadixString(16);

  static File _partMeta(File part) => File('${part.path}$_partMetaSuffix');

  static Future<void> _writePartMeta(File part, WebDavEntry entry, int? expected, {String? session}) async {
    try {
      await _partMeta(part).writeAsString(
        jsonEncode({
          'v': 1,
          'session': session ?? _sessionId,
          'etag': entry.etag,
          'lm': entry.lastModified,
          'size': expected ?? 0,
        }),
        flush: true,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'write part meta failed: $e');
    }
  }

  static Future<Map<String, dynamic>?> _readPartMeta(File part) async {
    try {
      final file = _partMeta(part);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'read part meta failed: $e');
      return null;
    }
  }

  /// 残片是不是当前服务器版本的。没有版本校验（无 ETag / Last-Modified）时，
  /// 只允许同一进程内的残片续传；跨启动一律视为版本未知。
  static bool _partVersionMatches(Map<String, dynamic>? meta, WebDavEntry entry, int? expected) {
    if (meta == null) return false;
    final metaSize = meta['size'] is num ? (meta['size'] as num).toInt() : 0;
    if (expected != null && expected > 0 && metaSize != expected) return false;
    final metaEtag = meta['etag'] is String ? meta['etag'] as String : '';
    final metaLm = meta['lm'] is String ? meta['lm'] as String : '';
    if (entry.etag.isNotEmpty && metaEtag.isNotEmpty) return entry.etag == metaEtag;
    if (entry.lastModified.isNotEmpty && metaLm.isNotEmpty) return entry.lastModified == metaLm;
    final session = meta['session'] is String ? meta['session'] as String : '';
    return session.isNotEmpty && session == _sessionId;
  }

  static Future<void> _deletePart(File part) async {
    try {
      if (await part.exists()) await part.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part failed: $e');
    }
    try {
      final meta = _partMeta(part);
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part meta failed: $e');
    }
  }

  /// 测试用：写一份残片版本信息；[session] 可模拟上一次启动。
  @visibleForTesting
  static Future<void> seedPartMetaForTesting(File part, WebDavEntry entry, {String? session}) =>
      _writePartMeta(part, entry, entry.contentLength, session: session);

  static Future<void> _promote(File part, File target) async {
    try {
      // iOS/Android：rename 对已存在的目标是原子替换，中途崩溃不会丢旧缓存。
      await part.rename(target.path);
    } on FileSystemException {
      // Windows 等平台目标存在时 rename 会失败：退化为先删后改名。
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
    }
    try {
      final meta = _partMeta(part);
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part meta after promote failed: $e');
    }
  }

  /// 下载单个文件到 `target.part`，完成后改名为 `target`。
  ///
  /// 取消、断网、超时都保留残片，下次从这里接着传。4xx 是这个文件真拿不到，
  /// 跳过它接着传下一个。
  static Future<_FileResult> _downloadFile(
    WebDavApi api,
    _DownloadJob job,
    WebDavEntry entry,
    File target, {
    bool retriedAfterReset = false,
  }) async {
    final part = File('${target.path}$_partSuffix');
    final expected = entry.contentLength;
    StreamSubscription<List<int>>? subscription;
    final streamEnded = Completer<void>();
    void onAbort() {
      // 取消订阅：这一路连接到此为止。
      unawaited(subscription?.cancel());
      if (!streamEnded.isCompleted) streamEnded.complete();
    }

    job._abortListeners.add(onAbort);
    try {
      await target.parent.create(recursive: true);
      var offset = 0;
      final expectedSize = (expected != null && expected > 0) ? expected : null;
      if (await part.exists()) {
        final length = await part.length();
        final meta = await _readPartMeta(part);
        if (expectedSize != null && length > expectedSize) {
          // 残片比目标大：旧文件 / 写坏了，不能截断后硬拼。
          LogUtils.logw('WEBDAV', 'part oversized for ${entry.name}: $length > $expectedSize, restart');
          await _deletePart(part);
        } else if (expectedSize != null && length == expectedSize) {
          if (_partVersionMatches(meta, entry, expectedSize)) {
            // 上次其实已经下完、只是没来得及改名：版本校验通过后直接转正。
            await _promote(part, target);
            return _FileResult.ok;
          }
          LogUtils.logw('WEBDAV', 'part size matches but version unknown for ${entry.name}, restart');
          await _deletePart(part);
        } else {
          if (!_partVersionMatches(meta, entry, expectedSize)) {
            LogUtils.logw('WEBDAV', 'part version unknown/changed for ${entry.name}, restart');
            await _deletePart(part);
          } else {
            final aligned = length - length % _resumeBlock;
            if (aligned != length) await _truncate(part, aligned);
            offset = aligned;
          }
        }
      }
      if (offset == 0) {
        // 新下载 / 重下：先写残片版本信息，后面中断时下次才能确认版本。
        await _writePartMeta(part, entry, expectedSize);
      }
      // 查残片、建目录都是异步的，这期间任务可能已经被取消：没必要再发请求。
      if (streamEnded.isCompleted) return _resultOf(job.abortReason, _FileResult.interrupted);

      final validator = entry.etag.isNotEmpty ? entry.etag : entry.lastModified;
      final http.StreamedResponse response;
      try {
        response = await api.getWithRedirects(
          entry.hrefPath,
          range: offset > 0 ? 'bytes=$offset-' : null,
          // ETag 优先，其次 Last-Modified：文件换过了就让服务器回整份（200），
          // 而不是把新文件的后半段拼到旧残片上。
          ifRange: offset > 0 && validator.isNotEmpty ? validator : null,
        );
      } catch (e) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} failed: $e');
        return _resultOf(job.abortReason, _FileResult.interrupted);
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} status=${response.statusCode}');
        WebDavApi.closeBody(response);
        // 416 = 残片和服务器文件对不上（收完了没转正、或服务器上文件变短了）：
        // 扔掉残片从头再来一次，不是这个文件真拿不到。
        if (response.statusCode == 416 && !retriedAfterReset) {
          await _deletePart(part);
          LogUtils.log('WEBDAV', 'range 416, restart ${entry.name} from scratch');
          return await _downloadFile(api, job, entry, target, retriedAfterReset: true);
        }
        // 5xx / 429 限流 / 408 超时是服务器暂时不行，等一会儿再试；其余 4xx 是这个文件真拿不到。
        final transient = response.statusCode >= 500 ||
            response.statusCode == 429 ||
            response.statusCode == 408;
        if (!transient) {
          // 文件真没了/没权限：残片再留着也拼不完整，清掉，别占空间。
          await _deletePart(part);
          return _FileResult.failed;
        }
        return _FileResult.interrupted;
      }
      // 服务器不理 Range、回了整文件：从头写。
      if (response.statusCode == 200) offset = 0;
      // 206 声明的文件总长：转正前用它核对「确实下到了文件末尾」。
      int? rangeTotal;
      if (response.statusCode == 206) {
        // 206 必须核对 Content-Range：Range 处理坏了的服务器会回对不上的数据，
        // 盲拼到残片上就是一个长度正确、内容损坏的文件。
        final rangeHeader = response.headers['content-range'];
        final range = rangeHeader == null ? null : _parseContentRange(rangeHeader);
        final total = range?.$3;
        // 起点必须对上；总长已知时必须和目录一致。`*` 总长不能作为完整证据，
        // 但允许继续收——最终是否转正由 expected / 正文长度再判一次。
        final trusted = range != null &&
            range.$1 == offset &&
            (total == null || expected == null || expected <= 0 || total == expected);
        if (!trusted) {
          LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} bad content-range "$rangeHeader", restart from scratch');
          WebDavApi.closeBody(response);
          if (!retriedAfterReset) {
            await _deletePart(part);
            return await _downloadFile(api, job, entry, target, retriedAfterReset: true);
          }
          return _FileResult.failed;
        }
        rangeTotal = total;
      }
      // 等响应头的这段时间里任务被取消了：此刻「流已结束」的标记早已置位，而订阅还没
      // 建起来（取消时没东西可停）。再往下监听的话，收尾会立刻关掉句柄，数据却还在
      // 倾泻，往已关闭的句柄里写就抛 StreamSink is closed。直接关掉响应，按取消处理。
      if (streamEnded.isCompleted) {
        WebDavApi.closeBody(response);
        return _resultOf(job.abortReason, _FileResult.interrupted);
      }

      final declared = response.contentLength;
      var received = offset;
      var streamFailed = false;
      final sink = part.openWrite(mode: offset > 0 ? FileMode.writeOnlyAppend : FileMode.writeOnly);
      try {
        subscription = response.stream.timeout(_stallTimeout).listen(
          (chunk) {
            // 别在这里调 sink.flush()：它会把 sink 绑住直到前面的数据写完，
            // 这期间再 add 会抛异常，整个下载就废了。数据来一块写一块，不用额外落盘。
            try {
              sink.add(chunk);
            } catch (_) {
              // 兜底：句柄已经关了就停掉这一路，按中断处理，不让异常漏到外面。
              streamFailed = true;
              unawaited(subscription?.cancel());
              if (!streamEnded.isCompleted) streamEnded.complete();
              return;
            }
            received += chunk.length;
          },
          onError: (Object e) {
            streamFailed = true;
            if (!streamEnded.isCompleted) streamEnded.complete();
          },
          onDone: () {
            if (!streamEnded.isCompleted) streamEnded.complete();
          },
          cancelOnError: true,
        );
        await streamEnded.future;
      } finally {
        // 先停订阅、再关句柄。顺序反过来的话，关句柄期间还会有一两块数据到达。
        await subscription?.cancel();
        try {
          await sink.close();
        } catch (e) {
          LogUtils.loge('WEBDAV', 'close ${entry.name} failed: $e');
        }
      }

      final reason = job.abortReason;
      if (reason != null) {
        // 取消/中断前其实已经收完整（CI 慢机器上取消和转正的竞态）：转正它，
        // 下次直接算已缓存，不用重传。
        if (expected != null && expected > 0 && received == expected) {
          await _promote(part, target);
        }
        return _resultOf(reason, _FileResult.interrupted);
      }
      if (streamFailed) return _FileResult.interrupted;
      // 正文比声明的短：连接中途断了，留着残片下次续传。
      final truncated = declared != null && declared >= 0 && received != offset + declared;
      if (truncated) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} truncated: got $received, expected ${offset + declared}');
        return _FileResult.interrupted;
      }

      final size = await part.length();
      if (size == 0) {
        await _deletePart(part);
        return _FileResult.failed;
      }
      // 206 允许服务器只回请求范围的子集：没下到 Content-Range 声明的文件末尾
      // 就不算传完，绝不能转正，留着残片下次从断点接着续传。
      if (rangeTotal != null && rangeTotal > 0 && size != rangeTotal) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} incomplete: got $size, range total $rangeTotal');
        return _FileResult.interrupted;
      }
      // `Content-Range: .../*` 没有总长，又没有目录大小：无法证明文件完整。
      if (response.statusCode == 206 && rangeTotal == null && expectedSize == null) {
        LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} 206 without total; cannot verify completeness');
        return _FileResult.interrupted;
      }
      if (expectedSize != null && size != expectedSize) {
        if (response.statusCode == 206) {
          // 断点拼出来的长度和目录/服务器文件对不上：不能转正。
          LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} 206 size $size != expected $expectedSize, keep part');
          if (size > expectedSize) await _deletePart(part);
          return _FileResult.interrupted;
        }
        if (declared == null) {
          // 正文没报长度、又和列目录时登记的大小对不上：没法确认传完没有。
          LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} size mismatch: got $size, expected $expectedSize');
          if (size > expectedSize) await _deletePart(part);
          return _FileResult.failed;
        }
        // 200 整份：正文按它自己声明的长度收全了，只是和列目录时登记的不一样：以正文为准。
        LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} size $size differs from listed $expectedSize');
      }
      await _promote(part, target);
      return _FileResult.ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'download ${entry.name} failed: $e');
      return _resultOf(job.abortReason, _isNetworkError(e) ? _FileResult.interrupted : _FileResult.failed);
    } finally {
      job._abortListeners.remove(onAbort);
    }
  }

  // ---------------------------------------------------------------- 删除

  static Future<bool> _removeDir(Directory dir) async {
    try {
      if (!await dir.exists()) return true;
      await dir.delete(recursive: true);
      return true;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete ${dir.path} failed: $e');
    }
    // 没删干净（个别文件正被占着）：稍等一下再试一次。
    try {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      if (!await dir.exists()) return true;
      await dir.delete(recursive: true);
      return true;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete ${dir.path} retry failed: $e');
      return false;
    }
  }

  /// 等正在传这本书的那个任务真正停下（确认没有谁还在往目录里写）。
  ///
  /// [scopeKey] 给了就只认那个书库的任务：删 B 的缓存不能把 A 正在下的同路径书
  /// 一起停掉。
  static Future<void> _awaitActive(String bookPath, {String? dirName, String? scopeKey}) async {
    final active = _active;
    if (active == null) return;
    final matchesPath = active.bookPath == bookPath || (dirName != null && bookDirName(active.bookPath) == dirName);
    if (!matchesPath) return;
    if (scopeKey != null && active.scopeKey != scopeKey) return;
    active.abort(_AbortReason.cancelled);
    await active.settled.future.timeout(_abortWait, onTimeout: () {});
  }

  /// 删掉一本书的缓存，连同它的下载任务。返回是否真的删干净了。
  ///
  /// 给了 [scopeKey] 只删这本书库名下的（外加没迁走的旧版平铺目录）；
  /// 没给（磁盘视角的调用方/测试）把这本书在各处的目录都清掉。
  static Future<bool> deleteBook(String bookPath, {String? scopeKey}) async {
    _dropQueued(bookPath, scopeKey: scopeKey);
    await _awaitActive(bookPath, scopeKey: scopeKey);
    _removeProgressFor(bookPath, scopeKey: scopeKey);
    if (scopeKey != null) {
      var ok = await _removeDir(await _bookDir(bookPath, scopeKey: scopeKey));
      try {
        // 迁移没搬走的旧版平铺目录一并清掉。
        final root = await cacheRoot();
        final legacy = Directory(_join(root.path, bookDirName(bookPath)));
        if (await legacy.exists()) ok = await _removeDir(legacy) && ok;
      } catch (e) {
        LogUtils.loge('WEBDAV', 'deleteBook legacy dir failed: $e');
        ok = false;
      }
      return ok;
    }
    var ok = true;
    try {
      final root = await cacheRoot();
      if (await root.exists()) {
        final name = bookDirName(bookPath);
        await for (final entity in root.list(followLinks: false)) {
          if (entity is! Directory) continue;
          // 旧版平铺目录本身，或各 scope 子目录下的同名书目录。
          if (_baseName(entity.path) == name) {
            ok = await _removeDir(entity) && ok;
            continue;
          }
          final candidate = Directory(_join(entity.path, name));
          if (await candidate.exists()) ok = await _removeDir(candidate) && ok;
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteBook failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 按目录删除（清单损坏、拿不到 bookPath 时用）。管理页的磁盘视角也走这里：
  /// 只删用户点的那一份，同路径在别的书库的缓存和任务都不动。
  static Future<bool> deleteCachedBook(WebDavCachedBook book) async {
    final dirName = _baseName(book.dirPath);
    // 目录在 scope 子目录下时，任务按「同书库 + 同目录名」精确匹配。
    final scopeName = _baseName(Directory(book.dirPath).parent.path);
    final inScope = _isScopeDirName(scopeName);
    for (final job in _queue
        .where((job) =>
            bookDirName(job.bookPath) == dirName &&
            (!inScope || job.scopeKey == scopeName))
        .toList()) {
      _dropQueued(job.bookPath, scopeKey: job.scopeKey);
    }
    await _awaitActive('', dirName: dirName, scopeKey: inScope ? scopeName : null);
    return _removeDir(Directory(book.dirPath));
  }

  /// 清空全部缓存（含封面）。返回是否真的删干净了。
  static Future<bool> deleteAll() async {
    cancelAllDownloads();
    final active = _active;
    if (active != null) {
      await active.settled.future.timeout(_abortWait, onTimeout: () {});
    }
    var ok = true;
    try {
      ok = await _removeDir(await cacheRoot()) && ok;
      ok = await _removeDir(await _coversRoot()) && ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteAll failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 删掉已经整本听完的书的缓存。
  ///
  /// 特意不在「听完」那一刻删：那时播放器还占着这些文件，删了的话在播放页点重播
  /// 就会报错。改成下次换书或下次启动时再清，[exceptBookPath] 是当前这本。
  ///
  /// 进度和删除都按「这本书自己的书库」来：换服务器后，另一台服务器同路径的书
  /// 不能因为当前书库的进度被误删。旧版平铺目录没有书库身份，不自动删。
  ///
  /// [launch] 为 true 表示冷启动那次：全量扫缓存目录是纯 I/O，12 小时内只做一次；
  /// 换书时的清理不受这个节流限制。
  static Future<void> cleanupFinishedIfEnabled({
    String? exceptBookPath,
    String? exceptScopeKey,
    bool launch = false,
  }) async {
    if (!WebDavPrefs.autoDeleteFinished) return;
    final prefs = SPUtils.prefs;
    if (launch) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = prefs?.getInt(_keyLastCleanupAt) ?? 0;
      if (last > 0 && now - last < const Duration(hours: 12).inMilliseconds) return;
      prefs?.setInt(_keyLastCleanupAt, now);
    }
    try {
      final books = await listCachedBooks();
      for (final book in books) {
        final path = book.bookPath;
        final scope = book.scopeKey;
        if (path.isEmpty || scope == null) continue;
        if (path == exceptBookPath && (exceptScopeKey == null || scope == exceptScopeKey)) continue;
        final active = _active;
        if (active != null && active.bookPath == path && active.scopeKey == scope) continue;
        if (isDownloading(path, scopeKey: scope)) continue;
        if (WebDavStore.loadProgress(path, scopeKey: scope)?.isFinished == true) {
          await deleteBook(path, scopeKey: scope);
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cleanupFinished failed: $e');
    }
  }

  /// 测试用：停掉所有任务、清空队列。根目录缓存一并清掉，下次重新取。
  @visibleForTesting
  static Future<void> resetForTesting() async {
    cancelAllDownloads();
    final active = _active;
    if (active != null) {
      await active.settled.future.timeout(_abortWait, onTimeout: () {});
    }
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _queue.clear();
    _progress.clear();
    _scopeMigrations.clear();
    _cacheRootPath = null;
    _eventBus = null;
    _playingKey = null;
    _lastLimitCheck = DateTime.fromMillisecondsSinceEpoch(0);
    retryDelays = _retryDelays;
    minFreeReserveBytes = 200 * 1024 * 1024;
  }
}

/// 一次目录扫描的结果。
class _Scan {
  const _Scan(this.files, this.partialBytes);

  /// 相对路径 → 字节数，只含缓存完整的文件。
  final Map<String, int> files;

  /// 残片（`.part`）一共占多少字节。
  final int partialBytes;
}
