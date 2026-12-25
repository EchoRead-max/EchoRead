import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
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

  /// 任务所属书库（服务器/根路径/账号）。两台服务器同路径的书不能互相
  /// 点亮缓存进度；旧调用方不传时为空。
  final String scopeKey;

  const WebDavCacheEvent({
    required this.bookPath,
    required this.done,
    required this.total,
    required this.finished,
    this.failed = 0,
    this.scopeKey = '',
  });
}

/// 缓存完整性判定结果的原因。
enum CacheCompletenessReason {
  complete,

  /// 期望路径集合为空：无法证明整本缓存。
  emptyExpected,

  /// 旧版清单没有总数，或总数未知。
  missingTotal,

  /// 期望数量与总数不一致（如 expected=10/total=100）。
  countMismatch,

  /// 期望集合里有重复路径。
  duplicatePaths,

  /// 有期望路径在本地不存在。
  missingFiles,

  /// 有文件是 0 字节（旧 bug/磁盘异常留下的空文件）。
  emptyFiles,
}

/// 缓存完整性判定：Manifest、启动恢复、缓存列表、详情页共用同一套规则。
class CacheCompleteness {
  const CacheCompleteness({
    required this.complete,
    required this.reason,
    required this.expectedPaths,
    required this.total,
  });

  final bool complete;
  final CacheCompletenessReason reason;

  /// 去重后的期望路径。
  final List<String> expectedPaths;
  final int? total;
}

/// 纯函数：expected 非空、无重复、数量 == total、所有路径存在且非零长度才算完整。
///
/// [present] 是「实际存在的文件 → 字节数」；0 字节按不存在处理。
CacheCompleteness evaluateCacheCompleteness(
  List<String> expected,
  int? total,
  Map<String, int> present,
) {
  final paths = <String>[];
  var duplicates = false;
  final seen = <String>{};
  for (final path in expected) {
    if (path.isEmpty) continue;
    if (!seen.add(path)) duplicates = true;
    paths.add(path);
  }
  if (paths.isEmpty) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.emptyExpected,
      expectedPaths: const <String>[],
      total: total,
    );
  }
  if (duplicates) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.duplicatePaths,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  if (total == null) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.missingTotal,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  if (seen.length != total) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.countMismatch,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  for (final path in seen) {
    final size = present[path];
    if (size == null) {
      return CacheCompleteness(
        complete: false,
        reason: CacheCompletenessReason.missingFiles,
        expectedPaths: seen.toList(),
        total: total,
      );
    }
    if (size <= 0) {
      return CacheCompleteness(
        complete: false,
        reason: CacheCompletenessReason.emptyFiles,
        expectedPaths: seen.toList(),
        total: total,
      );
    }
  }
  return CacheCompleteness(
    complete: true,
    reason: CacheCompletenessReason.complete,
    expectedPaths: seen.toList(),
    total: total,
  );
}

/// 缓存文件版本状态：只有 [valid] 能证明还是服务器上那份；[unknown] 在线不算有效。
enum CacheFileVersionState { valid, stale, unknown, invalid }

/// 断点残片与当前服务器版本的匹配状态。
enum PartVersionState { match, restart, unknown }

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

enum _FileResult { ok, cancelled, interrupted, failed, failedMissing }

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
    this.authoritative = true,
    this.playbackRecovery = false,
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

  /// 清单是不是权威的（完整目录）。离线子集/截断列表不能写成完整 expected/total。
  bool authoritative;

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

  /// 播放恢复（直连装载失败后的兜底）：只下用户正等着出声的那一集。
  /// 受「仅 Wi-Fi / 低电量」约束，但不受「自动缓存」总开关影响。
  bool playbackRecovery;

  /// 用户正在等这一集：下一次循环先把这一集下完，再按原顺序继续。
  /// 直连兜底撞上同一个书的长任务时用它插队，而不是把整段范围挪过来。
  String? urgentRelPath;

  /// 自动预取请求撞上本任务（手动范围/恢复任务还在跑）时先记下来：
  /// 等本任务跑完再补排一队。否则播放推进触发的预取会被整个吞掉，
  /// 手动范围之外的那一集永远等不到缓存。
  int? pendingAutoStart;
  int? pendingAutoAhead;

  /// 运行期间又并进来了新文件/新起点：这一轮结束后再补一轮。
  bool needsAnotherPass = false;

  /// 已经就「空间不足」提示过用户（手动任务只提示一次）。
  bool storageWarned = false;

  /// 上次复查剩余空间后已经写了多少字节。
  int sinceSpaceCheck = 0;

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

  /// 边播边缓存用的旁路临时文件：和下载任务的 `.part` 分开，互不干扰。
  static const String _streamPartSuffix = '.streampart';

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
  /// 删除缓存时最多等正在传的任务这么久。
  static const Duration _abortWaitDefault = Duration(seconds: 10);


  /// 删除任务等待下载任务收尾的上限（测试可缩短）。
  @visibleForTesting
  static Duration abortWait = _abortWaitDefault;

  /// 下载过程中复查剩余空间的步长（测试可缩短）。
  @visibleForTesting
  static int spaceCheckEvery = 16 * 1024 * 1024;

  /// 单个路径段的名字上限。APFS 一段最多 255 字节，中文一个字占 3 个。
  static const int _maxSegmentBytes = 200;

  static EventBus? _eventBus;
  static String? _cacheRootPath;

  /// 缓存目录是否已经建好并排除过备份（每次进程/测试重置一次）。
  static bool _cacheRootPrepared = false;
  static final List<_DownloadJob> _queue = [];
  static _DownloadJob? _active;
  static bool _pumping = false;
  static Timer? _wakeTimer;
  static final Map<String, List<int>> _progress = {};
  static bool _listeningNetwork = false;

  /// 测试用：把缓存根目录指到临时目录，不碰 path_provider。
  /// 换目录时一并作废旧路径：否则同一测试文件里的后续用例还会用上一个临时目录。
  @visibleForTesting
  static String? get cacheRootOverride => _cacheRootOverride;

  @visibleForTesting
  static set cacheRootOverride(String? value) {
    _cacheRootOverride = value;
    _cacheRootPath = null;
    _cacheRootPrepared = false;
  }

  static String? _cacheRootOverride;

  static void bindEventBus(EventBus bus) {
    _eventBus = bus;
  }

  // ---------------------------------------------------------------- 路径

  static String _join(String dir, String name) => '$dir${Platform.pathSeparator}$name';

  static String _baseName(String path) {
    final index = path.lastIndexOf(Platform.pathSeparator);
    return index < 0 ? path : path.substring(index + 1);
  }

  /// 缓存根目录：放在持久目录（Application Support / files），系统清理临时
  /// 文件时不会把手动下载的整本书一起回收；旧版 Caches 目录一次性迁移过来。
  static Future<Directory> cacheRoot() async {
    var rootPath = _cacheRootPath;
    if (rootPath == null) {
      if (cacheRootOverride != null) {
        rootPath = cacheRootOverride;
      } else {
        final support = await getApplicationSupportDirectory();
        await _migrateLegacyCache(support);
        rootPath = support.path;
      }
      _cacheRootPath = rootPath;
    }
    final dir = Directory(_join(rootPath!, 'webdav_cache'));
    if (!await dir.exists()) {
      try {
        await dir.create(recursive: true);
      } catch (e) {
        // 建目录失败留给调用方按正常错误处理，下次再试。
        LogUtils.loge('WEBDAV', 'prepare cache root failed: $e');
      }
    }
    if (!_cacheRootPrepared) {
      if (cacheRootOverride == null) {
        // 只把可再生的缓存目录排除出 iCloud 备份，不再整份排除
        // Application Support——以后放进去的用户数据还得备份。
        await StorageSpace.excludeFromBackup(dir.path);
        await StorageSpace.excludeFromBackup(_join(rootPath, _coversDirName));
      }
      _cacheRootPrepared = true;
    }
    return dir;
  }

  /// 把旧版 Caches 下的缓存/封面搬到持久目录（目标已存在就保持现状）。
  static Future<void> _migrateLegacyCache(Directory support) async {
    try {
      final legacyBase = await getApplicationCacheDirectory();
      if (legacyBase.path == support.path) return;
      await _moveDirIfMissing(
        Directory(_join(legacyBase.path, 'webdav_cache')),
        Directory(_join(support.path, 'webdav_cache')),
      );
      await _moveDirIfMissing(
        Directory(_join(legacyBase.path, _coversDirName)),
        Directory(_join(support.path, _coversDirName)),
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cache migrate failed: $e');
    }
  }

  static Future<void> _moveDirIfMissing(Directory from, Directory to) async {
    try {
      if (await to.exists() || !await from.exists()) return;
      try {
        await from.rename(to.path);
      } catch (_) {
        // 跨卷或被占用：逐文件复制后删旧目录。
        await _copyDir(from, to);
        try {
          await from.delete(recursive: true);
        } catch (_) {}
      }
      LogUtils.log('WEBDAV', 'migrated ${from.path} -> ${to.path}');
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate ${from.path} failed: $e');
    }
  }

  static Future<void> _copyDir(Directory from, Directory to) async {
    await to.create(recursive: true);
    await for (final entity in from.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path.substring(from.path.length + 1);
      final target = File(_join(to.path, rel));
      await target.parent.create(recursive: true);
      await entity.copy(target.path);
    }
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

  // ---------------------------------------------------------------- 完整性

  /// 边缘指纹：读文件首尾各 4KB + 文件大小，做一个快速哈希。
  /// 能检测截断（下载中断）、边缘损坏和错误内容（HTML 报错页写成了音频）。
  /// 不是加密安全的 SHA-256，但比全文件哈希快 100 倍（400MB 只读 8KB）。
  static Future<String> edgeFingerprint(File file) async {
    final length = await file.length();
    const edge = 4096;
    var hash = length ^ 0x5A5A5A5A;
    final raf = await file.open();
    try {
      // 头 4KB
      final headLen = length < edge ? length : edge;
      final head = await raf.read(headLen);
      for (final b in head) {
        hash = ((hash * 31) + b) & 0x7FFFFFFF;
      }
      // 尾 4KB（与头重叠的短文件只读一次）
      if (length > edge) {
        await raf.setPosition(length - edge);
        final tail = await raf.read(edge);
        for (final b in tail) {
          hash = ((hash * 31) + b) & 0x7FFFFFFF;
        }
      }
    } finally {
      await raf.close();
    }
    return '$length-${hash.toRadixString(16)}';
  }

  /// 完整性检查：对一本书的所有缓存文件验证大小 + 边缘指纹。
  /// 返回损坏文件列表（重新下载的候选）。
  static Future<List<({String relPath, int actualSize, int manifestSize, String reason})>> verifyIntegrity(
    String bookPath, {
    String? scopeKey,
    Set<String>? only,
  }) async {
    final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
    if (dir == null) return [];
    final manifest = await _readManifest(dir);
    final expected = _filesOf(manifest);
    final files = await cachedFilesIn(dir);
    final broken = <({String relPath, int actualSize, int manifestSize, String reason})>[];
    for (final item in expected.entries) {
      final relPath = item.key;
      if (only != null && !only.contains(relPath)) continue;
      final meta = item.value;
      final manifestSize = meta['size'] is int ? meta['size'] as int : 0;
      final actual = files[relPath];
      if (actual == null) {
        broken.add((relPath: relPath, actualSize: 0, manifestSize: manifestSize, reason: '文件不存在'));
        continue;
      }
      if (actual != manifestSize) {
        broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '大小不一致'));
        continue;
      }
      // 边缘指纹验证（首尾各 4KB + 大小）：抓同大小截断/边缘损坏。
      final stored = meta['edge_fp'];
      if (stored is String && stored.isNotEmpty) {
        try {
          final fp = await edgeFingerprint(File(localFilePath(dir, relPath)));
          if (stored != fp) {
            broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '边缘指纹不一致'));
          }
        } catch (_) {
          // 读不了 ≠ 验证通过：文件可能被锁/损坏/IO 异常。单独归为一类，
          // 调用方据此保留文件但本轮不走本地（删好文件是误伤，走流是安全面）。
          broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '边缘指纹无法读取'));
        }
      }
    }
    return broken;
  }

  /// 下载完成后记录边缘指纹到 manifest 条目里。
  static Future<void> recordEdgeFingerprint(Directory dir, String relPath) async {
    try {
      final file = File(localFilePath(dir, relPath));
      if (!await file.exists()) return;
      final fp = await edgeFingerprint(file);
      final manifest = await _readManifest(dir);
      final recorded = <String, Map<String, dynamic>>{
        for (final item in _filesOf(manifest).entries)
          item.key: item.value is Map ? Map<String, dynamic>.from(item.value as Map) : <String, dynamic>{},
      };
      final meta = recorded[relPath];
      if (meta == null) return;
      meta['edge_fp'] = fp;
      final bookPath = manifest?['bookPath'];
      final bookName = manifest?['bookName'];
      final total = manifest?['total'];
      final rawExpected = manifest?['expected'];
      await _writeManifest(
        dir,
        bookPath is String ? bookPath : '',
        bookName is String ? bookName : '',
        recorded,
        total is int ? total : null,
        expected: rawExpected is List
            ? <String>[
                for (final path in rawExpected)
                  if (path is String && path.isNotEmpty) path,
              ]
            : null,
      );
    } catch (_) {
      // 指纹记录失败不影响使用。
    }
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
          : expected.toSet().where(reconciled.files.containsKey).length;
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
      final present = <String, int>{};
      for (final relPath in files.keys) {
        final meta = files[relPath];
        final size = meta is Map && meta['size'] is int ? meta['size'] as int : 1;
        if (verifyDisk) {
          // 只做逐文件 stat，不递归列目录；文件被系统回收后角标不会继续显示完整。
          final file = File(localFilePath(dir, relPath));
          if (!await file.exists()) continue;
        }
        present[relPath] = size;
      }
      final evaluated = expectedList == null ? null : evaluateCacheCompleteness(expectedList, total is int ? total : null, present);
      final complete = evaluated?.complete;
      final expectedPaths = evaluated?.expectedPaths ?? present.keys.toList();
      final cached = expectedPaths.where(present.containsKey).length;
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
            if (relPath == _manifestName || relPath.startsWith('$_manifestTmpName.')) continue;
            // 边播边缓存的 .streampart 计入 partialBytes：否则一本只靠旁路
            // 写盘、还没有整文件的书会被扫成「空目录」而被清扫删掉——写盘器
            // 拿着已 unlink 的 fd，这一集的旁路缓存就静默丢了。
            // 残片版本 sidecar 不是音频文件，不能算进缓存清单。
            if (relPath.endsWith(_partMetaSuffix)) continue;
            if (relPath.endsWith(_streamPartSuffix)) {
              // 边播边缓存的 .streampart 计入 partialBytes（不进 files）：
              // 半截流缓存不算完整缓存，但要让「非空目录」判定成立，
              // 否则一本只靠旁路写盘的书会被空目录清扫删掉。
              // ❗注意 .streampart 不以 .part 结尾，上面的 _partSuffix 分支
              // 接不到它——漏了这条分支它会落进 files 被当成完整缓存。
              if (length > 0) partialBytes += length;
            } else if (relPath.endsWith(_partSuffix)) {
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

  static Future<bool> _writeManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> files,
    int? total, {
    required List<String>? expected,
  }) async {
    try {
      final target = File(_join(dir.path, _manifestName));
      // ❗tmp 名必须每次唯一：清单有三个并发写者（下载任务/流播转正/指纹登记），
      // 共用一个固定 tmp 会在 read-modify-write 交错时互相截断/混写。
      final tmp = File(_join(dir.path, '$_manifestTmpName.${DateTime.now().microsecondsSinceEpoch}.${_tmpNonce()}'));
      // 非权威列表（离线/截断）：没有可信的 expected/total，绝不写成「完整」。
      var manifestTotal = total;
      if (expected != null && (manifestTotal == null || expected.length > manifestTotal)) {
        manifestTotal = expected.length;
      }
      // 先写临时文件再改名：写到一半被杀掉，留下的也还是上一份完整的清单。
      await tmp.writeAsString(
        jsonEncode({
          'v': _manifestVersion,
          'bookPath': bookPath,
          'bookName': bookName,
          'updatedAt': DateTime.now().toIso8601String(),
          // 整本多少个文件 + 期望的相对路径集合：只比数量会把「换了文件但数量
          // 相同」误判成完整，必须按路径身份判断。
          'total': manifestTotal,
          'expected': expected,
          'files': files,
        }),
        flush: true,
      );
      await _cleanupStaleManifestTmps(dir);
      // iOS/Android 上 rename 对已存在的目标是原子替换；不能先删旧文件再改名，
      // 否则删完/改名之间被杀掉会新旧清单都没有。只有确认目标存在（平台不支持
      // 覆盖）时才先删；其它 FileSystemException 不能当目标冲突，保留旧清单。
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (!await target.exists()) rethrow;
        await target.delete();
        await tmp.rename(target.path);
      }
      return true;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'write manifest failed: $e');
      return false;
    }
  }

  static int _tmpSeq = 0;

  /// 同一微秒内并发写清单也各自拿到不重名的 tmp。
  static String _tmpNonce() => '${(++_tmpSeq).toRadixString(36)}${DateTime.now().hashCode.toUnsigned(20).toRadixString(36)}';

  /// 清掉改名后遗留/崩溃残留的清单 tmp：前缀匹配 `_manifestTmpName.`、
  /// 修改时间超过 15 分钟的才删——正在写的并发 tmp 都是刚建的，不会误伤。
  static Future<void> _cleanupStaleManifestTmps(Directory dir) async {
    try {
      final now = DateTime.now();
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.startsWith('$_manifestTmpName.')) continue;
        final stat = await entity.stat();
        if (now.difference(stat.modified).abs() > const Duration(minutes: 15)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {
      // 清扫失败不影响主流程。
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
    List<String>? expected,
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
        'session': info['session'] ?? '',
        // 边缘指纹必须跟着走：漏了它，下一轮 _run 按 recorded 重写清单时会把
        // 已缓存文件的 edge_fp 全抹掉，verifyIntegrity 从此查不出同大小损坏。
        if (info['edge_fp'] is String && (info['edge_fp'] as String).isNotEmpty) 'edge_fp': info['edge_fp'],
      };
    });
    scan.files.forEach((relPath, size) {
      result.putIfAbsent(relPath, () => <String, dynamic>{'size': size});
    });
    // 旧版清单/清单丢失：存量文件没有验证器记录，一次性按同进程弱一致信任
    // （不重下、可计进度），重建出 v3 清单后下一轮起按新的版本状态机处理。
    if (manifest == null || legacy) {
      for (final info in result.values) {
        info['session'] ??= _sessionId;
      }
    }
    final total = manifest?['total'];
    final totalValue = total is int ? total : null;
    final rawExpected = manifest?['expected'];
    final expected = rawExpected is List
        ? <String>[
            for (final path in rawExpected)
              if (path is String && path.isNotEmpty) path,
          ]
        : null;
    final present = <String, int>{
      for (final entry in result.entries)
        if (entry.value['size'] is int) entry.key: entry.value['size'] as int,
    };
    final complete = expected == null ? null : evaluateCacheCompleteness(expected, totalValue, present).complete;
    final samePaths = result.length == recorded.length && result.keys.every(recorded.containsKey);
    final expectedUnique = expected != null && expected.toSet().length == expected.length;
    return (
      files: result,
      total: totalValue,
      expected: expected,
      complete: complete,
      partialBytes: scan.partialBytes,
      // 清单丢了、还是旧版的、期望集合缺失/重复、或者和磁盘对不上：跑完这一轮要重写。
      upToDate: !legacy && expectedUnique && samePaths && totalValue != null,
    );
  }

  static Map<String, dynamic> _filesOf(Map<String, dynamic>? manifest) {
    final files = manifest?['files'];
    return files is Map ? Map<String, dynamic>.from(files) : {};
  }

  /// 本地这份还是不是服务器上那份。
  ///
  /// 强 ETag 优先，其次强 Last-Modified；只有能证明「同一个版本」才返回 valid。
  /// 一侧有验证器另一侧没有、或双方都没有验证器（只有大小）都是 unknown：
  /// 同大小不能证明同内容，在线时不能当有效缓存，离线可使用但 UI 需标记。
  static CacheFileVersionState _sameAsListed(Map<String, dynamic>? meta, WebDavEntry entry) {
    if (meta == null) return CacheFileVersionState.invalid;
    final recordedEtag = _strongEtag(meta['etag']);
    final currentEtag = _strongEtag(entry.etag);
    if (recordedEtag.isNotEmpty && currentEtag.isNotEmpty) {
      return recordedEtag == currentEtag ? CacheFileVersionState.valid : CacheFileVersionState.stale;
    }
    if (recordedEtag.isNotEmpty || currentEtag.isNotEmpty) {
      return CacheFileVersionState.unknown;
    }
    final recordedLm = meta['lm'] is String ? (meta['lm'] as String).trim() : '';
    final currentLm = entry.lastModified.trim();
    if (recordedLm.isNotEmpty && currentLm.isNotEmpty) {
      return recordedLm == currentLm ? CacheFileVersionState.valid : CacheFileVersionState.stale;
    }
    if (recordedLm.isNotEmpty || currentLm.isNotEmpty) {
      return CacheFileVersionState.unknown;
    }
    // 双方都没有验证器：本进程刚写下的文件按同进程弱一致算有效；跨启动的
    // 只有大小，不能证明同内容 → unknown。但在信任 session 之前，至少要比
    // 一次「下载时目录里的大小」和「现在目录里的大小」——同一进程里服务器
    // 换了文件、大小变了，不能还当有效。
    final listed = meta['listed'];
    final currentSize = entry.contentLength;
    if (listed is int && listed > 0 && currentSize != null && currentSize > 0 && listed != currentSize) {
      return CacheFileVersionState.stale;
    }
    final session = meta['session'] is String ? meta['session'] as String : '';
    if (session.isNotEmpty && session == _sessionId) return CacheFileVersionState.valid;
    return CacheFileVersionState.unknown;
  }

  /// 强 ETag：`W/"..."` 是弱验证器，不参与强匹配。
  static String _strongEtag(Object? raw) {
    final value = raw is String ? raw.trim() : '';
    if (value.isEmpty || value.startsWith('W/')) return '';
    return value;
  }

  /// 下载任务跳过已有文件的条件：能证明同版本；或双方无验证器但长度一致
  /// （旧版行为，只用于下载去重；完整性和进度仍只认 valid）。
  static bool _canSkipExisting(CacheFileVersionState state, Map<String, dynamic>? meta, WebDavEntry entry) {
    if (state == CacheFileVersionState.valid) return true;
    // 清单丢了但磁盘上有文件：不重下，按实际文件重建清单（无法证明版本，进度不算 valid）。
    if (state == CacheFileVersionState.invalid) return true;
    if (state != CacheFileVersionState.unknown) return false;
    final listed = entry.contentLength;
    final recorded = meta?['listed'];
    // 服务器/目录没给大小时没法比：沿用旧行为不重下（完整性仍只认 valid）。
    if (listed == null || listed <= 0) return true;
    return recorded is int && recorded == listed;
  }

  /// 离线恢复：这本书已缓存文件的播放列表，顺序和在线时逐项一致。
  static Future<List<WebDavEntry>> loadCachedEntries(String bookPath, {String? scopeKey}) async {
    return (await cacheSnapshot(bookPath, scopeKey: scopeKey))?.entries ?? const [];
  }

  /// 播放侧用：磁盘上实际存在的文件 + 清单里每个文件的版本状态。
  ///
  /// 在线只信 [CacheFileVersionState.valid]；unknown/invalid（没有可靠验证器、
  /// 跨启动无法证明同版本）在线必须走流，离线才允许降级播放并标记未验证。
  static Future<({Map<String, int> files, Map<String, CacheFileVersionState> states})> localCacheSnapshot(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) async {
    final empty = (files: <String, int>{}, states: <String, CacheFileVersionState>{});
    try {
      final dir = await existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return empty;
      final reconciled = await _reconcile(dir, bookPath);
      final files = <String, int>{
        for (final item in reconciled.files.entries)
          if (item.value['size'] is int) item.key: item.value['size'] as int,
      };
      final states = <String, CacheFileVersionState>{};
      for (final entry in playlist) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = reconciled.files[relPath];
        if (meta == null) continue;
        states[relPath] = _sameAsListed(meta, entry);
      }
      return (files: files, states: states);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'local cache snapshot failed: $e');
      return empty;
    }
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
          if (_sameAsListed(metaMap, entry) == CacheFileVersionState.stale) stale.add(relPath);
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
        final name = _baseName(entity.path);
        // 封面目录和书目录都平铺在缓存根下：它不是一本书，不能列出、不能算音频缓存。
        if (name == _coversDirName) continue;
        if (_isScopeDirName(name)) {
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
        final expectedList = expected is List
            ? [for (final path in expected) if (path is String && path.isNotEmpty) path]
            : null;
        final complete = expectedList == null
            ? null
            : evaluateCacheCompleteness(expectedList, total is int ? total : null, scan.files).complete;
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

  /// 封面缓存按书库分目录：两台服务器都有 /Books/封面.jpg 时各存各的。
  static Future<Directory> _coversScopeDir({String? scopeKey}) async {
    final root = await _coversRoot();
    final scope = scopeKey ?? WebDavStore.currentScopeKey;
    return scope.isEmpty ? root : Directory(_join(root.path, scope));
  }

  /// 封面缓存文件名（scope 目录内，按 URL 路径哈希）。
  static String _coverFileName(String hrefPath) => '${WebDavApi.djb2Hex(hrefPath)}.img';

  /// 已经存到本地的封面文件；没有返回 null。
  ///
  /// [scopeKey] 不传时用当前配置的书库；旧版本平铺的封面文件首次访问时搬进
  /// 当前书库目录。
  static Future<File?> cachedCoverFile(String hrefPath, {String? scopeKey}) async {
    try {
      final root = await _coversRoot();
      final scope = scopeKey ?? WebDavStore.currentScopeKey;
      final dir = scope.isEmpty ? root : Directory(_join(root.path, scope));
      final name = _coverFileName(hrefPath);
      final target = File(_join(dir.path, name));
      if (await target.exists()) return target;
      if (scope.isEmpty) return null;

      // 上一个版本把 scope 拼在文件名里平铺在 covers 根下：搬到新布局。
      final legacyScoped = File(_join(root.path, '${scope}_$name'));
      if (await legacyScoped.exists()) {
        try {
          if (!await dir.exists()) await dir.create(recursive: true);
          await legacyScoped.rename(target.path);
          return target;
        } catch (_) {
          return legacyScoped;
        }
      }
      // 更早的版本没有书库前缀：只在当前书库下搬一次。
      final legacy = File(_join(root.path, name));
      if (!await legacy.exists()) return null;
      try {
        if (!await dir.exists()) await dir.create(recursive: true);
        await legacy.rename(target.path);
        return target;
      } catch (_) {
        return legacy;
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cachedCoverFile failed: $e');
      return null;
    }
  }

  /// 把封面图存到本地，下次打开书架不用再去服务器取。
  static Future<File?> saveCoverBytes(String hrefPath, Uint8List bytes, {String? scopeKey}) async {
    try {
      final scope = scopeKey ?? WebDavStore.currentScopeKey;
      final dir = await _coversScopeDir(scopeKey: scope);
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File(_join(dir.path, _coverFileName(hrefPath)));
      await file.writeAsBytes(bytes, flush: true);
      final root = await _coversRoot();
      // 旧布局的两份文件（scope 前缀 / 无前缀）都不再读，清掉免得占空间、串读。
      final legacyScoped = File(_join(root.path, '${scope}_${_coverFileName(hrefPath)}'));
      if (legacyScoped.path != file.path && await legacyScoped.exists()) await legacyScoped.delete();
      final legacy = File(_join(root.path, _coverFileName(hrefPath)));
      if (scope.isNotEmpty && await legacy.exists()) await legacy.delete();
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
  ///
  /// [playbackRecovery] 是直连播放失败后的兜底：只下当前这一集（调用方传
  /// `files: [entry]` + `limit: 1` + `authoritativeList: false`），受「仅 Wi-Fi /
  /// 低电量」约束，但不受「自动缓存」总开关影响——用户正等着这一集出声。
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
    bool authoritativeList = true,
    bool playbackRecovery = false,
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
    // 合并后文件顺序可能变得以更全的清单为准：优先级起点按相对路径重新定位，
    // 不能沿用旧下标（那会把「当前集」指到另一集）。
    final requestedPriorityPath = priorityStartIndex >= 0 && priorityStartIndex < files.length
        ? files[priorityStartIndex].relPathUnder(bookPath)
        : null;
    int remapPriority(List<WebDavEntry> merged) {
      if (requestedPriorityPath != null) {
        final index = merged.indexWhere((entry) => entry.relPathUnder(bookPath) == requestedPriorityPath);
        if (index >= 0) return index;
      }
      return _clampIndex(priorityStartIndex, merged.length);
    }

    final queuedIndex = _queue.indexWhere((job) => job.key == jobKey);
    if (queuedIndex >= 0) {
      // 还在排队：合并成一份更全的清单，别再排一个重复的。
      final queued = _queue[queuedIndex];
      final wasManual = queued.manual;
      _mergeInto(queued, files, incomingAuthoritative: authoritativeList);
      queued.refreshPaths.addAll(refreshPaths ?? const <String>{});
      queued.manual = wasManual || (manual && !playbackRecovery);
      queued.authoritative = queued.authoritative || authoritativeList;
      queued.config = config;
      if (bookName.isNotEmpty) queued.bookName = bookName;
      if (playbackRecovery) {
        // 直连兜底只求「尽快把这一集落到本地」：不动机手任务的起点和范围，
        // 只把这一集插到下一轮下载队首；自动窗口/手动范围都保持原样。
        queued.urgentRelPath = requestedPriorityPath;
      } else {
        // 自动预取每一集都会来合并一次：不能把用户手动选的「从当前集往后 N 集」
        // 起点一路推着走，否则最早那几集永远轮不到。只有手动任务本身收到新的
        // 手动请求、或者自动任务收到新起点时才更新。
        if (!wasManual || manual) queued.priorityStartIndex = remapPriority(queued.files);
        if (manual) {
          queued.autoAhead = null;
          queued.manualLimit = _mergeLimit(wasManual ? queued.manualLimit : -1, limit);
          queued.pendingAutoStart = null;
          queued.pendingAutoAhead = null;
        } else if (queued.autoAhead != null && ahead != null) {
          queued.autoAhead = ahead;
        } else if (ahead != null && wasManual) {
          // 自动预取撞上手动范围：先记下最新起点，手动任务跑完再单独补排。
          queued.pendingAutoStart = remapPriority(queued.files);
          queued.pendingAutoAhead = ahead;
        }
      }
      if (priority && queuedIndex > 0) _queue.insert(0, _queue.removeAt(queuedIndex));
      return;
    }
    final active = _active;
    if (active != null && active.key == jobKey && !active.isCancelled) {
      // 正在传：把新清单并进去；当前这轮用的是启动时的快照，结束后再补一轮。
      final wasManual = active.manual;
      final beforeFiles = active.files;
      final beforeLength = active.files.length;
      final beforeStart = active.priorityStartIndex;
      final beforeAhead = active.autoAhead;
      final beforeLimit = active.manualLimit;
      final beforeRefresh = active.refreshPaths.length;
      final beforePaths = {for (final entry in active.files) entry.relPathUnder(active.bookPath)};
      _mergeInto(active, files, incomingAuthoritative: authoritativeList);
      active.refreshPaths.addAll(refreshPaths ?? const <String>{});
      active.manual = wasManual || (manual && !playbackRecovery);
      active.authoritative = active.authoritative || authoritativeList;
      active.config = config;
      if (bookName.isNotEmpty) active.bookName = bookName;
      if (playbackRecovery) {
        // 只插队这一集：不动起点/范围，避免把用户的手动范围整体往后挪。
        active.urgentRelPath = requestedPriorityPath;
      } else {
        if (!wasManual || manual) active.priorityStartIndex = remapPriority(active.files);
        if (manual) {
          active.autoAhead = null;
          active.manualLimit = _mergeLimit(wasManual ? active.manualLimit : -1, limit);
          active.pendingAutoStart = null;
          active.pendingAutoAhead = null;
        } else if (active.autoAhead != null && ahead != null) {
          active.autoAhead = ahead;
        } else if (ahead != null && wasManual) {
          active.pendingAutoStart = remapPriority(active.files);
          active.pendingAutoAhead = ahead;
        }
      }
      final afterPaths = {for (final entry in active.files) entry.relPathUnder(active.bookPath)};
      if (active.files.length != beforeLength ||
          !_samePathSet(beforePaths, afterPaths) ||
          !_sameVersions(beforeFiles, active.files, active.bookPath) ||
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
      authoritative: authoritativeList,
      playbackRecovery: playbackRecovery,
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

  /// 同一路径的文件版本（长度 + 强验证器）是否都没变。
  ///
  /// 合并清单时只比路径集合会漏掉「服务器原地换了内容」：路径没多没少，
  /// 但同一集的 ETag/大小已经变了，正在跑的这轮还在用旧快照。至少要让任务
  /// 结束后再补一轮，按新版本重下过期的文件。
  static bool _sameVersions(List<WebDavEntry> before, List<WebDavEntry> after, String bookPath) {
    final old = <String, WebDavEntry>{for (final entry in before) entry.relPathUnder(bookPath): entry};
    for (final entry in after) {
      final prev = old[entry.relPathUnder(bookPath)];
      if (prev == null) return false;
      if (prev.contentLength != entry.contentLength) return false;
      if (_strongEtag(prev.etag) != _strongEtag(entry.etag)) return false;
      if (prev.lastModified.trim() != entry.lastModified.trim()) return false;
    }
    return true;
  }

  static void _mergeInto(
    _DownloadJob job,
    List<WebDavEntry> files, {
    bool incomingAuthoritative = false,
  }) {
    // 权威清单（完整目录）比任何旧子集都可信：服务器删集/换集后不能继续
    // 把旧路径当成「这本书应该有的文件」，否则 expected 永远凑不齐、进度
    // 也永远到不了 100%。权威清单直接替换路径集合；非权威清单才按
    // 「更全的为主」做并集。
    final incomingWins = incomingAuthoritative || files.length >= job.files.length;
    final base = incomingWins ? files : job.files;
    final extra = incomingWins ? job.files : files;
    final keepExtra = !incomingAuthoritative;
    final known = {for (final entry in base) entry.relPathUnder(job.bookPath)};
    job.files = List<WebDavEntry>.unmodifiable([
      ...base,
      if (keepExtra)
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
      var recorded = <String, dynamic>{};
      final dir = await existingBookDir(job.bookPath, scopeKey: job.scopeKey);
      if (dir != null) {
        recorded = _filesOf(await _readManifest(dir));
        cached ??= (await _scan(dir)).files;
      }
      if (cached == null) return;
      var done = 0;
      for (final entry in job.files) {
        final relPath = entry.relPathUnder(job.bookPath);
        if (!cached.containsKey(relPath)) continue;
        final meta = recorded[relPath];
        // 进度 done 只统计能证明同版本的 valid；unknown（同大小/无验证器）不算。
        if (meta is Map && _sameAsListed(Map<String, dynamic>.from(meta), entry) == CacheFileVersionState.valid) {
          done++;
        }
      }
      final current = job.files;
      if (identical(_active, job) || _queue.contains(job)) {
        _progress[job.key] = [done, current.length];
        // 播放恢复是后台兜底，不该在详情页/书架上闪一条「缓存中 1/1」。
        if (!job.playbackRecovery) {
          _fire(WebDavCacheEvent(
            bookPath: job.bookPath,
            done: done,
            total: current.length,
            finished: false,
            scopeKey: job.scopeKey,
          ));
        }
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
      _fire(WebDavCacheEvent(
        bookPath: bookPath,
        done: 0,
        total: job.files.length,
        finished: true,
        scopeKey: job.scopeKey,
      ));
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
    if (active != null && _policyBound(active) && !_isRunnable(active)) {
      active.abort(_AbortReason.interrupted);
    }
    unawaited(_pump());
  }

  static void _ensureListening() {
    if (_listeningNetwork) return;
    _listeningNetwork = true;
    WebDavNetwork.status.addListener(_onNetworkChanged);
    // 监听综合的「是否让路」变化（含智能节能：电量 ≤15%、过热、设置开关），
    // 不只是系统低电量开关，否则这些状态命中时正在跑的自动下载不会立即中止。
    WebDavEnergySaver.powerRevision.addListener(_onEnergyChanged);
  }

  static void _onEnergyChanged() {
    final active = _active;
    if (active != null && _policyBound(active) && !_isRunnable(active)) {
      LogUtils.log('WEBDAV', 'low power: pause auto cache ${active.bookPath}');
      WebDavEnergySaver.noteAutoPaused();
      // 只中断自动缓存/播放兜底；.part 保留，解除低电量后按退避/续传恢复。
      active.abort(_AbortReason.interrupted);
    }
    unawaited(_pump());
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

  /// 这个任务是否受「自动缓存」策略约束（网络/低电量/过热）。手动缓存不受
  /// 影响；播放兜底虽然 manual=true，但它是 App 自动排的，同样受约束。
  static bool _policyBound(_DownloadJob job) => job.playbackRecovery || !job.manual;

  /// 现在这个任务允许传吗。离线时一律等；自动缓存另受「仅 Wi-Fi」约束。
  static bool _isRunnable(_DownloadJob job) {
    if (WebDavNetwork.isOffline) return false;
    if (job.playbackRecovery) {
      // 播放兜底是 App 自己排的，不是用户手动缓存：受「仅 Wi-Fi / 低电量」约束。
      return WebDavNetwork.allowsAutoDownload();
    }
    // 用户手动缓存的范围（哪怕被兜底插了一集）仍按手动策略：不受网络限制。
    if (job.manual) return true;
    if (job.urgentRelPath != null) {
      // 兜底并进了自动任务：只在用户开着的网络策略下跑。
      return WebDavNetwork.allowsAutoDownload();
    }
    return WebDavPrefs.autoCache && WebDavNetwork.allowsAutoDownload();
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
        _RunOutcome outcome;
        try {
          try {
            outcome = await _run(job);
          } catch (e) {
            // _run 自己的 try 没罩住的异常（挂监听/收尾）不能逃出 pump：
            // 否则任务既没 finish 也没出队，事件永远不落地。
            LogUtils.loge('WEBDAV', 'run job failed for ${job.bookPath}: $e');
            job.failedFiles++;
            outcome = _RunOutcome.done;
          }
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
          _queuePendingAuto(job);
        }
      }
    } finally {
      _pumping = false;
      _scheduleWake();
    }
  }

  /// 手动任务跑完后，把它期间被吞掉的自动预取补排一队。
  ///
  /// 自动预取每切一集都会来请求一次；手动范围/恢复任务在跑时只能记在
  /// [pendingAutoStart] 上。不补排的话，播放越过手动范围后就再没人下
  /// 「接下来几集」了。
  static void _queuePendingAuto(_DownloadJob job) {
    final start = job.pendingAutoStart;
    final ahead = job.pendingAutoAhead;
    job.pendingAutoStart = null;
    job.pendingAutoAhead = null;
    if (start == null || ahead == null) return;
    if (!WebDavPrefs.autoCache) return;
    downloadBook(
      config: job.config,
      bookPath: job.bookPath,
      bookName: job.bookName,
      files: job.files,
      priorityStartIndex: start,
      priority: true,
      autoAhead: ahead,
    );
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
    // 低电量/智能节能让路期间，队列里可能只剩「等节能结束」的自动任务。
    // 低电量有系统推送，但电量/热状态是决策点轮询的：隔一分钟自己再看一眼，
    // 不然电量回升/温度降下来以后没人叫醒队列。播放兜底任务也是受节能约束的。
    if (_queue.any((job) =>
        WebDavEnergySaver.blocking && (job.playbackRecovery || !job.manual))) {
      _wakeTimer = Timer(const Duration(seconds: 60), () {
        _wakeTimer = null;
        unawaited(_pump());
      });
      return;
    }
    final now = DateTime.now();
    Duration? next;
    for (final job in _queue) {
      final notBefore = job.notBefore;
      if (notBefore == null) continue;
      final remaining = notBefore.isAfter(now) ? notBefore.difference(now) : Duration.zero;
      if (next == null || remaining < next) next = remaining;
    }
    if (next == null) {
      // 没有退避计时：任务要么现在就能跑（_pump 会立刻处理），要么在等网络/
      // 低电量/用户设置变化——这些都有监听器主动 kick。不再保留 30 秒空转轮询。
      if (_queue.any(_isRunnable)) {
        _wakeTimer = Timer(Duration.zero, () {
          _wakeTimer = null;
          unawaited(_pump());
        });
      }
      return;
    }
    _wakeTimer = Timer(next, () {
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
      scopeKey: job.scopeKey,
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
    // 非权威列表（离线子集/截断）不写 expected：写成完整集合会把缺角冒充成整本。
    final expectedPaths = job.authoritative
        ? <String>[for (final entry in files) entry.relPathUnder(bookPath)]
        : null;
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
          if (meta != null &&
              _canSkipExisting(_sameAsListed(meta, entry), meta, entry) &&
              await target.exists()) {
            continue;
          }
          final expectedBytes = entry.contentLength ?? 0;
          final part = File('${target.path}$_partSuffix');
          if (expectedBytes > 0 &&
              await part.exists() &&
              _partVersionMatches(await _readPartMeta(part), entry, expectedBytes) == PartVersionState.match) {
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
      // 权威清单就是「这本书现在应该有哪些文件」：总数以它为准。旧清单更大的
      // total（服务器删集/换集之前的）必须收小，否则 expected.length != total
      // 会永远判不完整，整本缓存永远显示没下完。非权威任务不写 total/expected，
      // 这里的值只用于本地清单重写判断，沿用「只多不少」避免把已知总数改小。
      var total = files.length;
      if (!job.authoritative && (reconciled.total ?? 0) > total) total = reconciled.total!;
      // 清单需要重写（丢了、旧版的、对不上）而这一轮一个文件都没下：结束时补写一次。
      var manifestStale = !(reconciled.upToDate && total == reconciled.total);
      var filesSinceManifest = 0;
      var lastManifestWrite = DateTime.now();
      final api = WebDavApi(job.config);
      var done = 0;
      for (final entry in files) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = recorded[relPath];
        // 初始进度只算 valid（能证明同版本且文件存在）；stale/unknown 重下后由成功分支 +1。
        if (meta != null && _sameAsListed(meta, entry) == CacheFileVersionState.valid) done++;
      }
      _progress[job.key] = [done, files.length];
      if (!job.playbackRecovery) {
        _fire(WebDavCacheEvent(
          bookPath: bookPath,
          done: done,
          total: files.length,
          finished: false,
          scopeKey: job.scopeKey,
        ));
      }

      var consecutiveFailures = 0;
      // 播放恢复请求可能在开跑前就并进来了（比如当前集是最后一集，自动窗口
      // 的 order 为空）：先把它补进本轮，否则循环一次都不会跑，兜底永远下不到。
      final pendingUrgent = job.urgentRelPath;
      if (pendingUrgent != null) {
        final urgentIndex = files.indexWhere((entry) => entry.relPathUnder(bookPath) == pendingUrgent);
        if (urgentIndex >= 0 && !order.contains(urgentIndex)) order.insert(0, urgentIndex);
      }
      for (var cursor = 0; cursor < order.length; cursor++) {
        if (job.abortReason != null) break;
        // 播放恢复插队：用户正在等这一集出声，先把它挪到当前进度前面，
        // 但不改动任务的起点/手动范围（否则范围前面还没下的集会永远轮不到）。
        final urgent = job.urgentRelPath;
        if (urgent != null) {
          job.urgentRelPath = null;
          final urgentIndex = files.indexWhere((entry) => entry.relPathUnder(bookPath) == urgent);
          if (urgentIndex >= 0 && urgentIndex != order[cursor]) order.insert(cursor, urgentIndex);
        }
        final index = order[cursor];
        // 关掉自动缓存、或者在蜂窝下打开「仅 Wi-Fi」：每个文件前再确认一次，
        // 不能等整本书传完才生效。播放兜底任务也受这些策略约束。
        if (_policyBound(job) && !_isRunnable(job)) {
          // 电量/热状态是 60 秒轮询出来的，没有推送：在这里补记一次「节能让路」。
          if (WebDavEnergySaver.blocking) WebDavEnergySaver.noteAutoPaused();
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
        final wasCounted = wasRecorded &&
            _sameAsListed(recorded[relPath], entry) == CacheFileVersionState.valid;
        if (wasRecorded &&
            _canSkipExisting(_sameAsListed(recorded[relPath], entry), recorded[relPath], entry) &&
            await target.exists()) {
          continue;
        }
        // 播放优先：播放器正在载入/缓冲时，后台缓存先让路，别抢同一条链路。
        // 等待有上限（见 PlaybackIoGate），等待期间任务被取消或策略关闭就收尾。
        await PlaybackIoGate.waitUntilIdle(
          shouldAbort: () => job.abortReason != null || (_policyBound(job) && !_isRunnable(job)),
        );
        if (job.abortReason != null) break;
        if (_policyBound(job) && !_isRunnable(job)) {
          if (WebDavEnergySaver.blocking) WebDavEnergySaver.noteAutoPaused();
          job.abort(_AbortReason.interrupted);
          break;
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
        } else if (result == _FileResult.failedMissing) {
          // 单文件 404/403：记一笔跳过，继续下后面的集；服务器级的连续失败
          // 计数不动（一个文件缺失不该把整本轮次作废）。
          job.failedFiles++;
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
            'session': _sessionId,
            'edge_fp': await edgeFingerprint(target),
          };
          if (!wasCounted) done++;
          manifestStale = true;
          filesSinceManifest++;
          final now = DateTime.now();
          // 每下完一个文件就重写整份清单，大书是 O(n²) 的写盘；攒一批再写。
          if (filesSinceManifest >= 10 ||
              now.difference(lastManifestWrite) >= const Duration(seconds: 5)) {
            if (await dir.exists()) {
              final wrote = await _writeManifest(
                dir,
                bookPath,
                job.bookName,
                recorded,
                job.authoritative ? total : null,
                expected: expectedPaths ?? reconciled.expected,
              );
              // 清单真正写成功才清脏标记；失败保留旧文件，下次继续重试。
              if (wrote) {
                filesSinceManifest = 0;
                lastManifestWrite = now;
                manifestStale = false;
              }
            }
          }
        }
        _progress[job.key] = [done, files.length];
        if (!job.playbackRecovery) {
          _fire(WebDavCacheEvent(
            bookPath: bookPath,
            done: done,
            total: files.length,
            finished: false,
            failed: job.failedFiles,
            scopeKey: job.scopeKey,
          ));
        }
      }
      // 中断/取消时也尽量落一次清单（目录已经没了就跳过）：保住已下文件的 ETag，
      // 下次续传不用退回只比长度。
      if (manifestStale && recorded.isNotEmpty && await dir.exists()) {
        await _writeManifest(
          dir,
          bookPath,
          job.bookName,
          recorded,
          job.authoritative ? total : null,
          expected: expectedPaths ?? reconciled.expected,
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
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    if (start == null || end == null || (totalText != '*' && total == null)) return null;
    return (start, end, total);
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
      final strongEtag = _strongEtag(entry.etag);
      final validatorType = strongEtag.isNotEmpty
          ? 'etag'
          : (entry.lastModified.trim().isNotEmpty
              ? 'lm'
              : (entry.etag.trim().isNotEmpty ? 'weak' : 'none'));
      await _partMeta(part).writeAsString(
        jsonEncode({
          'v': 2,
          'session': session ?? _sessionId,
          'validatorType': validatorType,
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

  /// 残片是不是当前服务器版本的。
  ///
  /// 状态机（D9）：双方 ETag 相同=match；不同=restart；当前有而残片无=restart；
  /// 当前无而残片有=restart；双方都无验证器时只有同进程（session 相同）才 match，
  /// 跨进程 unknown（不可续传）。弱 ETag 不参与强匹配。
  static PartVersionState _partVersionMatches(Map<String, dynamic>? meta, WebDavEntry entry, int? expected) {
    if (meta == null) return PartVersionState.restart;
    final metaSize = meta['size'] is num ? (meta['size'] as num).toInt() : 0;
    if (expected != null && expected > 0 && metaSize != expected) return PartVersionState.restart;
    final metaEtag = _strongEtag(meta['etag']);
    final currentEtag = _strongEtag(entry.etag);
    if (currentEtag.isNotEmpty && metaEtag.isNotEmpty) {
      return currentEtag == metaEtag ? PartVersionState.match : PartVersionState.restart;
    }
    if (currentEtag.isNotEmpty || metaEtag.isNotEmpty) {
      // 一侧有强 ETag、另一侧没有：无法证明是同一版本，不能拼残片。
      return PartVersionState.restart;
    }
    final metaLm = meta['lm'] is String ? (meta['lm'] as String).trim() : '';
    final currentLm = entry.lastModified.trim();
    if (currentLm.isNotEmpty && metaLm.isNotEmpty) {
      return currentLm == metaLm ? PartVersionState.match : PartVersionState.restart;
    }
    if (currentLm.isNotEmpty || metaLm.isNotEmpty) return PartVersionState.restart;
    final session = meta['session'] is String ? meta['session'] as String : '';
    if (session.isNotEmpty && session == _sessionId) return PartVersionState.match;
    return PartVersionState.unknown;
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
    // 本次下载是否已经收尾：途中异步发起的空间复查可能晚到，不能在文件已经
    // 下完、任务已经在下一集时再对 job.abort()，那会把正常任务打成「中断」。
    var finished = false;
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
          if (_partVersionMatches(meta, entry, expectedSize) == PartVersionState.match) {
            // 上次其实已经下完、只是没来得及改名：版本校验通过后直接转正。
            await _promote(part, target);
            return _FileResult.ok;
          }
          LogUtils.logw('WEBDAV', 'part size matches but version unknown for ${entry.name}, restart');
          await _deletePart(part);
        } else {
          if (_partVersionMatches(meta, entry, expectedSize) != PartVersionState.match) {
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

      // 弱 ETag（W/"..."）不能当强 If-Range：合规服务器会忽略它回 200 重下，
      // 不合规服务器会拿它匹配到旧内容 → 前半旧后半新的损坏音频。
      final strongEtag = _strongEtag(entry.etag);
      final validator = strongEtag.isNotEmpty ? strongEtag : entry.lastModified.trim();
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
          // 标记为「单文件缺失」：这是这一个文件的问题，不是服务器故障，
          // 不该触发「连两个失败就收工」的保护把剩下的集全部搁置。
          await _deletePart(part);
          return _FileResult.failedMissing;
        }
        return _FileResult.interrupted;
      }
      // 公共 Wi-Fi 认证页/代理拦截页：200 但 Content-Type 是 HTML，绝不能
      // 当成音频转正缓存（否则会污染缓存完整性与后续离线播放）。
      final respContentType = (response.headers['content-type'] ?? '').toLowerCase();
      if (respContentType.contains('text/html') || respContentType.contains('application/xhtml')) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} reject Content-Type $respContentType');
        WebDavApi.closeBody(response);
        await _deletePart(part);
        return _FileResult.failed;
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
            // 服务器没给大小（预检按 0 算）或另有大文件在写时，20 秒前算出来的
            // 剩余空间可能已经不对：下载途中每 spaceCheckEvery 字节复查一次，
            // 不够就把任务停下（残片保留，下次续传），而不是写到磁盘满才报错。
            job.sinceSpaceCheck += chunk.length;
            if (job.sinceSpaceCheck >= spaceCheckEvery && job.abortReason == null) {
              job.sinceSpaceCheck = 0;
              final sub = subscription;
              StorageSpace.freeBytes().then((free) {
                // 复查晚到（这一集已经下完/转正）：不归这次下载管了，别再动 job。
                if (finished) return;
                if (free == null || free >= minFreeReserveBytes) return;
                if (job.abortReason != null) return;
                LogUtils.logw('WEBDAV', 'low storage during download: free=$free, pause ${entry.name}');
                if (job.manual && !job.storageWarned) {
                  job.storageWarned = true;
                  try {
                    onStorageLow?.call();
                  } catch (e) {
                    LogUtils.loge('WEBDAV', 'storage low callback failed: $e');
                  }
                }
                job.abort(_AbortReason.interrupted);
                unawaited(sub?.cancel());
                if (!streamEnded.isCompleted) streamEnded.complete();
              }, onError: (Object e) {
                // 磁盘空间查询失败不能变成未捕获异步异常；跳过本次复查即可，
                // 下载主流程另有长度/截断校验兜底。
                LogUtils.logw('WEBDAV', 'freeBytes recheck failed: $e');
              });
            }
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
          // 清缓存/删书已经把目录或残片删掉时绝不能转正：那会把刚删掉的文件
          // 写回来（目录没了 rename 也只会抛错）。
          if (await target.parent.exists() && await part.exists()) {
            await _promote(part, target);
          }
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
      finished = true;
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
  static Future<bool> _awaitActive(String bookPath, {String? dirName, String? scopeKey}) async {
    final active = _active;
    if (active == null) return true;
    final matchesPath = active.bookPath == bookPath || (dirName != null && bookDirName(active.bookPath) == dirName);
    if (!matchesPath) return true;
    if (scopeKey != null && active.scopeKey != scopeKey) return true;
    active.abort(_AbortReason.cancelled);
    try {
      await active.settled.future.timeout(abortWait);
      return true;
    } on TimeoutException {
      // 超时 ≠ 已停止：任务可能还握着文件句柄在写盘。此时继续删目录会形成
      // 「边删边写」竞态（甚至写到已删除的目录）。按失败处理，下次再清。
      LogUtils.logw('WEBDAV', 'delete deferred: active download ${active.bookPath} still running after ${abortWait.inSeconds}s');
      return false;
    }
  }

  /// 删掉一本书的缓存，连同它的下载任务。返回是否真的删干净了。
  ///
  /// 给了 [scopeKey] 只删这本书库名下的（外加没迁走的旧版平铺目录）；
  /// 没给（磁盘视角的调用方/测试）把这本书在各处的目录都清掉。
  static Future<bool> deleteBook(String bookPath, {String? scopeKey}) async {
    // 先停旁路写盘器：正在流播的这本书在删完后的下一个窗口会把目录重建回来。
    discardStreamWriter(bookPath, scopeKey);
    _dropQueued(bookPath, scopeKey: scopeKey);
    if (!await _awaitActive(bookPath, scopeKey: scopeKey)) return false;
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
    // 先停旁路写盘器：否则删除后下一个写盘窗口会把目录重建、书「复活」。
    discardStreamWriter(book.bookPath, book.scopeKey);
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
    if (!await _awaitActive('', dirName: dirName, scopeKey: inScope ? scopeName : null)) return false;
    return _removeDir(Directory(book.dirPath));
  }

  static const String _cacheSchemaKey = 'webdav_cache_schema_v';

  /// 缓存格式代数：改动缓存文件/清单结构（如 1.3.0 给文件名加 fsId 后缀、
  /// 清单字段增删）时 +1。启动时与 SP 里存的版本比对，不一致就把音频缓存
  /// 整树清掉——旧格式文件在新代码下轻则成孤儿、重则被误读。
  /// 封面目录不清（封面与格式无关，重刮要花配额）。
  static const int cacheSchemaVersion = 2;

  /// 启动时调用：代数升级 → 清音频缓存并记新版本。封面保留。
  static Future<void> invalidateOnSchemaChange() async {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final stored = prefs.getInt(_cacheSchemaKey);
    if (stored == cacheSchemaVersion) return;
    if (stored == null) {
      // 第一次引入代数键：存量缓存就是当前格式，只记账不清盘——升级不能
      // 把用户的离线缓存整树清空。
      await prefs.setInt(_cacheSchemaKey, cacheSchemaVersion);
      return;
    }
    LogUtils.log('WEBDAV', 'cache schema $stored -> $cacheSchemaVersion, clearing audio cache');
    cancelAllDownloads();
    for (final writer in _streamWriters.values.toList()) {
      unawaited(writer._discard());
    }
    _streamWriters.clear();
    final active = _active;
    if (active != null) {
      try {
        await active.settled.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      } catch (_) {}
    }
    try {
      // 只清音频缓存（各书库/书目录与根下散文件），封面目录保留——封面与
      // 缓存格式代数无关，重刮要花豆瓣/喜马拉雅配额。
      final root = await cacheRoot();
      if (await root.exists()) {
        await for (final entity in root.list(followLinks: false)) {
          if (entity is Directory) {
            if (_baseName(entity.path) == _coversDirName) continue;
            await _removeDir(entity);
          } else if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'schema cache clear failed: $e');
    }
    await prefs.setInt(_cacheSchemaKey, cacheSchemaVersion);
  }

  /// 清空全部缓存（含封面）。返回是否真的删干净了。
  static Future<bool> deleteAll() async {
    cancelAllDownloads();
    // 全部旁路写盘器先停（不然清空后正在流播的书立刻「复活」）。
    for (final writer in _streamWriters.values.toList()) {
      unawaited(writer._discard());
    }
    _streamWriters.clear();
    final active = _active;
    if (active != null) {
      try {
        await active.settled.future.timeout(abortWait);
      } on TimeoutException {
        LogUtils.logw('WEBDAV', 'deleteAll deferred: active download did not settle');
        return false;
      }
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
      await active.settled.future.timeout(abortWait, onTimeout: () {});
    }
    _wakeTimer?.cancel();
    _wakeTimer = null;
    // 停掉在册的旁路写盘器并清表：否则上一个用例的写盘器还挂着句柄/在册，
    // 下一个用例删缓存时会被它「复活」或互相串扰。
    for (final writer in _streamWriters.values.toList()) {
      unawaited(writer._discard());
    }
    _streamWriters.clear();
    WebDavNetwork.status.removeListener(_onNetworkChanged);
    WebDavEnergySaver.powerRevision.removeListener(_onEnergyChanged);
    _listeningNetwork = false;
    _queue.clear();
    _progress.clear();
    _scopeMigrations.clear();
    _cacheRootPath = null;
    _cacheRootPrepared = false;
    _eventBus = null;
    _playingKey = null;
    _lastLimitCheck = DateTime.fromMillisecondsSinceEpoch(0);
    retryDelays = _retryDelays;
    minFreeReserveBytes = 200 * 1024 * 1024;
  }

  // ------------------------------------------------------------ 边播边缓存

  /// 给「正在流式播放的这一集」建一个旁路写盘器：播放流里已经收到的字节
  /// 顺手写进缓存，不额外发请求、不重复耗流量。
  ///
  /// 返回 null 表示这一集不适合（服务器没给大小）；真正写盘前还会再确认
  /// 没有手动任务在同一集上跑、本地也还没有这一集。
  ///
  /// 在册的边播边缓存写盘器（按 书库+书+相对路径：整本书的每一集都可能同时
  /// 在播/预载，只按书做键会让装队列时后一集把前一集的写盘器顶掉）。
  /// 删除缓存前先停掉这本书的所有写盘器，否则写盘器下一个窗口会重建目录、
  /// 把刚删掉的书「复活」出来。
  static final Map<({String scope, String book, String rel}), WebDavStreamCacheWriter> _streamWriters = {};

  /// 停掉某本书（所有集）的旁路写盘器（删除该书缓存时用）。
  /// [scopeKey] 为 null 表示各书库下同路径书的写盘器都停。
  static void discardStreamWriter(String bookPath, String? scopeKey) {
    final keys = _streamWriters.keys
        .where((key) => key.book == bookPath && (scopeKey == null || key.scope == scopeKey))
        .toList();
    for (final key in keys) {
      final writer = _streamWriters.remove(key);
      if (writer != null) unawaited(writer._discard());
    }
  }

  static WebDavStreamCacheWriter? streamWriter({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
  }) {
    final size = entry.contentLength;
    if (size == null || size <= 0) return null;
    final scopeKey = WebDavApi(config).scopeKey;
    final key = (scope: scopeKey, book: bookPath, rel: entry.relPathUnder(bookPath));
    // 同一集旧写盘器先停：换队列/换集重建 source 时旧的可能还挂着句柄。
    final previous = _streamWriters.remove(key);
    if (previous != null) unawaited(previous._discard());
    final writer = WebDavStreamCacheWriter._(
      config,
      bookPath,
      bookName,
      entry,
      scopeKey,
    );
    _streamWriters[key] = writer;
    return writer;
  }

  /// 这一集是不是已经有手动任务会下它：有的话不要两边同时写同一份文件。
  /// 自动窗口永远从当前集之后开始，不会和「当前集」撞上。
  static bool _streamCacheAllowed(String bookPath, String scopeKey, String relPath) {
    bool covers(_DownloadJob job) {
      if (job.scopeKey != scopeKey || job.bookPath != bookPath) return false;
      final index = job.files.indexWhere((entry) => entry.relPathUnder(bookPath) == relPath);
      if (index < 0) return false;
      if (!job.manual) {
        // 自动窗口不会包含当前集；只有「当前集被服务器原地换过内容」时
        // （refreshPaths）它才会重下这一集，这时也不能两边同时写。
        return job.refreshPaths.contains(relPath);
      }
      final start = _clampIndex(job.priorityStartIndex, job.files.length);
      final limit = job.manualLimit;
      final end = limit == null || limit <= 0 ? job.files.length : math.min(start + limit, job.files.length);
      return index >= start && index < end;
    }

    final active = _active;
    if (active != null && covers(active)) return false;
    return !_queue.any(covers);
  }

  /// 同一本书目录里遗留的旁路残片（换书/中断留下的）清掉，只留当前这一份。
  static Future<void> _cleanupStaleStreamParts(Directory dir, {required String keepPath}) async {
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File || entity.path == keepPath) continue;
        if (!entity.path.endsWith(_streamPartSuffix)) continue;
        try {
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 旁路写满一整集：临时文件转正，并把这一集的版本记进清单。
  ///
  /// 清单里已有的 expected/total 原样保留：一集流式缓存不能把整本清单改小。
  static Future<void> _adoptStreamedFile({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
    required String scopeKey,
  }) async {
    try {
      final dir = await _bookDir(bookPath, scopeKey: scopeKey);
      final relPath = entry.relPathUnder(bookPath);
      final target = File(localFilePath(dir, relPath));
      final part = File('${target.path}$_streamPartSuffix');
      if (!await part.exists()) return;
      if (await target.exists()) {
        await part.delete();
        return;
      }
      await _promote(part, target);
      final manifest = await _readManifest(dir);
      final recorded = <String, Map<String, dynamic>>{
        for (final item in _filesOf(manifest).entries)
          item.key: item.value is Map ? Map<String, dynamic>.from(item.value as Map) : <String, dynamic>{},
      };
      recorded[relPath] = {
        'size': await target.length(),
        'at': DateTime.now().toIso8601String(),
        'listed': entry.contentLength,
        'etag': entry.etag,
        'lm': entry.lastModified,
        'session': _sessionId,
        'edge_fp': await edgeFingerprint(target),
      };
      final total = manifest?['total'];
      final rawExpected = manifest?['expected'];
      final expected = rawExpected is List
          ? <String>[
              for (final path in rawExpected)
                if (path is String && path.isNotEmpty) path,
            ]
          : null;
      // 流式缓存的这一集可能不在旧清单的 expected 里（服务器刚新增的一集）：
      // 补进期望集合，否则磁盘上有文件、离线播放列表和完整性却看不到它。
      if (expected != null && !expected.contains(relPath)) expected.add(relPath);
      final manifestName = manifest?['bookName'];
      final name = bookName.isNotEmpty ? bookName : (manifestName is String ? manifestName : '');
      await _writeManifest(dir, bookPath, name, recorded, total is int ? total : null, expected: expected);
      final done = expected == null ? recorded.length : expected.where(recorded.containsKey).length;
      final expectedCount = expected?.length ?? recorded.length;
      _fire(WebDavCacheEvent(
        bookPath: bookPath,
        done: done,
        total: math.max(total is int ? total : 0, expectedCount),
        finished: true,
        scopeKey: scopeKey,
      ));
      // 边播边缓存也占缓存上限：按正常规则淘汰旧书（当前这本受保护）。
      unawaited(_enforceCacheLimit(keepPath: bookPath, keepScope: scopeKey));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'adopt streamed file failed: $e');
    }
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

/// 边播边缓存的旁路写盘器：把播放流里已经收到的字节按顺序写进
/// `<文件>.streampart`，收满整份后交给 [WebDavCacheManager] 转正并写清单。
///
/// 不额外发请求，所以不会重复耗流量。只拼「从 0 开始连续」的数据：用户
/// 拖动跳段、同一集已有手动任务、或本地已经有这一集时直接放弃，不留残片。
class WebDavStreamCacheWriter {
  WebDavStreamCacheWriter._(
    this._config,
    this._bookPath,
    this._bookName,
    this._entry,
    this._scopeKey,
  ) : _expected = _entry.contentLength!;

  final WebDavConfig _config;
  final String _bookPath;
  final String _bookName;
  final WebDavEntry _entry;
  final String _scopeKey;
  final int _expected;

  String get _relPath => _entry.relPathUnder(_bookPath);

  /// 已经接收（排进写队列）到文件末尾的偏移。同步维护：播放器可能连着送
  /// 几块数据，不能等上一块写完再算偏移，否则会被误判成跳段。
  int _acceptedEnd = 0;
  int _written = 0;

  /// 已接收但还没落盘的字节：写盘跟不上网络时不能无限攒在内存里。
  int _pendingBytes = 0;
  static const int _maxPendingBytes = 32 * 1024 * 1024;

  /// 大文件边播边缓存时定期复查磁盘剩余：不能只在开头看一眼。
  int _sinceSpaceCheck = 0;
  static const int _spaceCheckEvery = 64 * 1024 * 1024;

  RandomAccessFile? _file;
  File? _part;
  Future<void> _chain = Future<void>.value();
  bool _dead = false;
  bool _finished = false;

  /// 本实例是否已经开写（首窗建新文件；后续窗口 pause 后续写，不再删重建）。
  bool _partStarted = false;

  /// 播放流送来一块数据（绝对偏移 + 字节）。同步返回，写盘按顺序排队。
  void accept(int offset, List<int> bytes) {
    if (_dead || _finished || bytes.isEmpty) return;
    if (offset > _acceptedEnd) {
      // 跳段（用户拖动/播放器跳读）：拼不出完整文件，直接放弃这一集。
      _dead = true;
      unawaited(_discard());
      return;
    }
    if (offset + bytes.length <= _acceptedEnd) return;
    final chunk = offset < _acceptedEnd ? bytes.sublist(_acceptedEnd - offset) : bytes;
    _acceptedEnd += chunk.length;
    _pendingBytes += chunk.length;
    if (_pendingBytes > _maxPendingBytes) {
      // 磁盘明显跟不上：别把整集攒在内存里，放弃这一集的旁路缓存。
      _dead = true;
      unawaited(_discard());
      return;
    }
    _chain = _chain.then((_) => _write(chunk)).catchError((Object e) {
      LogUtils.loge('WEBDAV', 'stream cache write failed: $e');
      _dead = true;
      return _discard();
    });
  }

  /// 一个窗口的流结束：关掉句柄，下个窗口再以追加方式接着写。
  Future<void> pause() async {
    try {
      await _chain;
    } catch (_) {}
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
  }

  Future<void> _write(List<int> chunk) async {
    if (_dead || _finished) return;
    if (_file == null) {
      final dir = await WebDavCacheManager._bookDir(_bookPath, scopeKey: _scopeKey);
      if (!await dir.exists()) await dir.create(recursive: true);
      if (!WebDavCacheManager._streamCacheAllowed(_bookPath, _scopeKey, _relPath)) {
        _dead = true;
        return;
      }
      final target = File(WebDavCacheManager.localFilePath(dir, _relPath));
      if (await target.exists()) {
        _dead = true;
        return;
      }
      // 大文件边播边缓存也要先看空间：别播到一半把磁盘写满。
      final free = await StorageSpace.freeBytes();
      if (free != null && free < _expected + WebDavCacheManager.minFreeReserveBytes) {
        _dead = true;
        return;
      }
      final part = File('${target.path}${WebDavCacheManager._streamPartSuffix}');
      if (_partStarted) {
        // 后续窗口续写：保留已写数据，追加打开并把计数对齐到已有长度。
        // ❗旧实现这里删掉重建+计数归零——8MB 窗口一切换就把前面写的全丢了，
        // >8MB 的集永远凑不满 _expected、永不转正。
        _written = await part.exists() ? await part.length() : 0;
      } else {
        await WebDavCacheManager._cleanupStaleStreamParts(dir, keepPath: part.path);
        if (await part.exists()) await part.delete();
        await part.create(recursive: true);
        _written = 0;
        _partStarted = true;
      }
      _part = part;
      _file = await part.open(mode: FileMode.append);
    }
    await _file!.writeFrom(chunk);
    _written += chunk.length;
    _pendingBytes -= chunk.length;
    // 大文件写了几十 MB 后复查一次剩余空间：写满磁盘会把缓存和 App 一起卡死。
    _sinceSpaceCheck += chunk.length;
    if (_sinceSpaceCheck >= _spaceCheckEvery) {
      _sinceSpaceCheck = 0;
      final free = await StorageSpace.freeBytes();
      if (free != null && free < WebDavCacheManager.minFreeReserveBytes) {
        await _discard();
        return;
      }
    }
    if (_written < _expected) return;
    _finished = true;
    // 这里不能 await pause()：pause 等的是包含本次 _write 的 _chain，会死锁。
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
    await WebDavCacheManager._adoptStreamedFile(
      config: _config,
      bookPath: _bookPath,
      bookName: _bookName,
      entry: _entry,
      scopeKey: _scopeKey,
    );
  }

  Future<void> _discard() async {
    _dead = true;
    // 只注销自己：换队列时 streamWriter() 会先停掉旧写盘器再登记新的，
    // 旧写盘器的异步 _discard 晚到一步，不能把新写盘器从注册表里抹掉——
    // 否则删除缓存时 discardStreamWriter 找不到它，新写盘器下个窗口会把
    // 刚删掉的目录重建回来。
    final key = (scope: _scopeKey, book: _bookPath, rel: _relPath);
    if (identical(WebDavCacheManager._streamWriters[key], this)) {
      WebDavCacheManager._streamWriters.remove(key);
    }
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
    final part = _part;
    _part = null;
    if (part != null) {
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
    }
  }
}
