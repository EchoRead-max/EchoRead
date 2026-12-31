import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/background/background_task_scheduler.dart';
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

part 'webdav_cache_manager_types.dart';
part 'webdav_cache_manager_paths.dart';
part 'webdav_cache_manager_integrity.dart';
part 'webdav_cache_manager_manifest.dart';
part 'webdav_cache_manager_stats.dart';
part 'webdav_cache_manager_covers.dart';
part 'webdav_cache_manager_downloads.dart';
part 'webdav_cache_manager_transfer.dart';
part 'webdav_cache_manager_delete.dart';
part 'webdav_cache_manager_stream.dart';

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

  /// 各书库旧目录迁移的执行记录：一个 scope 只迁一次，并发调用共用同一次。
  static final Map<String, Future<void>> _scopeMigrations = {};

  /// 清单读改写的每目录串行锁：下载任务/流播转正/指纹登记三个并发写者都是
  /// 「读整份 → 改 → 整份覆盖」，不串行的话，读在写前、写在读后的那一份会
  /// 把对方刚记的条目整份盖回旧快照（丢 size/etag/指纹，那集离线播放退回
  /// 网络重流）。持锁范围必须罩住整个读改写，不是只罩最后的写入。
  static final Map<String, Future<void>> _manifestLocks = <String, Future<void>>{};

  static int _tmpSeq = 0;

  // ---------------------------------------------------------------- 下载

  /// 自动缓存向前预取的集数（当前集正在流式播放，不重复下载）。
  static const int autoCacheAhead = 5;

  /// 正在播放的书（由 [WebDavPlayback] 更新）：容量淘汰时绝不删它。
  static String? _playingKey;

  /// 手动缓存因空间不足被暂停时通知界面（main 里接到 Toast）。
  static void Function()? onStorageLow;

  static DateTime _lastLimitCheck = DateTime.fromMillisecondsSinceEpoch(0);
  static bool _enforcingLimit = false;

  /// 断点残片的版本信息（sidecar）：记录下载时的 ETag / Last-Modified / 预期大小
  /// 和进程会话号。跨启动没有版本校验的残片一律不续传，避免拼接不同版本的音频。
  static const String _partMetaSuffix = '.meta';
  static final String _sessionId = DateTime.now().microsecondsSinceEpoch.toRadixString(16);

  static const String _cacheSchemaKey = 'webdav_cache_schema_v';

  /// 缓存格式代数：改动缓存文件/清单结构（如 1.3.0 给文件名加 fsId 后缀、
  /// 清单字段增删）时 +1。启动时与 SP 里存的版本比对，不一致就把音频缓存
  /// 整树清掉——旧格式文件在新代码下轻则成孤儿、重则被误读。
  /// 封面目录不清（封面与格式无关，重刮要花配额）。
  static const int cacheSchemaVersion = 2;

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
  // ---- 转发到 webdav_cache_manager_paths.dart（_WebDavCachePaths）
static String _join(String dir, String name) => _WebDavCachePaths._join(dir, name);
static String _baseName(String path) => _WebDavCachePaths._baseName(path);
static Future<Directory> cacheRoot() => _WebDavCachePaths.cacheRoot();
static String bookDirName(String bookPath) => _WebDavCachePaths.bookDirName(bookPath);
static Future<Directory> _bookDir(String bookPath, {String? scopeKey}) => _WebDavCachePaths._bookDir(bookPath, scopeKey: scopeKey);
static bool _isScopeDirName(String name) => _WebDavCachePaths._isScopeDirName(name);
static Future<void> _ensureScopeMigrated(String scopeKey) => _WebDavCachePaths._ensureScopeMigrated(scopeKey);
static Future<Directory?> existingBookDir(String bookPath, {String? scopeKey}) => _WebDavCachePaths.existingBookDir(bookPath, scopeKey: scopeKey);
static String localFilePath(Directory bookDir, String relPath) => _WebDavCachePaths.localFilePath(bookDir, relPath);
static Future<Map<String, int>> cachedFilesIn(Directory dir) => _WebDavCachePaths.cachedFilesIn(dir);

  // ---- 转发到 webdav_cache_manager_integrity.dart（_WebDavCacheIntegrity）
static Future<String> edgeFingerprint(File file) => _WebDavCacheIntegrity.edgeFingerprint(file);
static Future<List<({String relPath, int actualSize, int manifestSize, String reason})>> verifyIntegrity(
    String bookPath, {
    String? scopeKey,
    Set<String>? only,
  }) => _WebDavCacheIntegrity.verifyIntegrity(bookPath, scopeKey: scopeKey, only: only);
static Future<void> recordEdgeFingerprint(Directory dir, String relPath) => _WebDavCacheIntegrity.recordEdgeFingerprint(dir, relPath);
static Future<int> cachedFileCountOf(String bookPath, {String? scopeKey}) => _WebDavCacheIntegrity.cachedFileCountOf(bookPath, scopeKey: scopeKey);
static Future<({List<WebDavEntry> entries, WebDavCacheSummary summary})?> cacheSnapshot(
    String bookPath, {
    String? scopeKey,
  }) => _WebDavCacheIntegrity.cacheSnapshot(bookPath, scopeKey: scopeKey);
static Future<WebDavCacheSummary?> cacheSummaryOf(String bookPath, {String? scopeKey}) => _WebDavCacheIntegrity.cacheSummaryOf(bookPath, scopeKey: scopeKey);
static Future<WebDavCacheSummary?> cachedManifestCountOf(
    String bookPath, {
    String? scopeKey,
    bool verifyDisk = false,
  }) => _WebDavCacheIntegrity.cachedManifestCountOf(bookPath, scopeKey: scopeKey, verifyDisk: verifyDisk);
static Future<_Scan> _scan(Directory dir) => _WebDavCacheIntegrity._scan(dir);

  // ---- 转发到 webdav_cache_manager_manifest.dart（_WebDavCacheManifest）
static Future<Map<String, dynamic>?> _readManifest(Directory dir) => _WebDavCacheManifest._readManifest(dir);
static Future<bool> _writeManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> files,
    int? total, {
    required List<String>? expected,
  }) => _WebDavCacheManifest._writeManifest(dir, bookPath, bookName, files, total, expected: expected);
static Future<T> _withManifestLock<T>(String dirPath, Future<T> Function() action) => _WebDavCacheManifest._withManifestLock(dirPath, action);
static Future<bool> _mergeWriteManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> recorded,
    int? total, {
    required List<String>? expected,
  }) => _WebDavCacheManifest._mergeWriteManifest(dir, bookPath, bookName, recorded, total, expected: expected);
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
  ) => _WebDavCacheManifest._reconcile(dir, bookPath);
static Map<String, dynamic> _filesOf(Map<String, dynamic>? manifest) => _WebDavCacheManifest._filesOf(manifest);
static CacheFileVersionState _sameAsListed(Map<String, dynamic>? meta, WebDavEntry entry) => _WebDavCacheManifest._sameAsListed(meta, entry);
static String _strongEtag(Object? raw) => _WebDavCacheManifest._strongEtag(raw);
static bool _canSkipExisting(CacheFileVersionState state, Map<String, dynamic>? meta, WebDavEntry entry) => _WebDavCacheManifest._canSkipExisting(state, meta, entry);
static Future<List<WebDavEntry>> loadCachedEntries(String bookPath, {String? scopeKey}) => _WebDavCacheManifest.loadCachedEntries(bookPath, scopeKey: scopeKey);
static Future<({Map<String, int> files, Map<String, CacheFileVersionState> states})> localCacheSnapshot(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) => _WebDavCacheManifest.localCacheSnapshot(bookPath, playlist, scopeKey: scopeKey);
static Future<Set<String>> stalePathsFor(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) => _WebDavCacheManifest.stalePathsFor(bookPath, playlist, scopeKey: scopeKey);
static Future<void> discardCachedFiles(
    String bookPath,
    Iterable<String> relPaths, {
    String? scopeKey,
  }) => _WebDavCacheManifest.discardCachedFiles(bookPath, relPaths, scopeKey: scopeKey);

  // ---- 转发到 webdav_cache_manager_stats.dart（_WebDavCacheStats）
static List<WebDavDownloadProgress> activeDownloads() => _WebDavCacheStats.activeDownloads();
static bool isDownloading(String bookPath, {String? scopeKey}) => _WebDavCacheStats.isDownloading(bookPath, scopeKey: scopeKey);
static Future<List<WebDavCachedBook>> listCachedBooks() => _WebDavCacheStats.listCachedBooks();
static Future<({int audio, int system, int total})> cacheBytesBreakdown() => _WebDavCacheStats.cacheBytesBreakdown();
static Future<int> totalCacheBytes() => _WebDavCacheStats.totalCacheBytes();
static Future<int> audioCacheBytes() => _WebDavCacheStats.audioCacheBytes();
static Future<int> systemCacheBytes() => _WebDavCacheStats.systemCacheBytes();
static Future<bool> deleteSystemCache() => _WebDavCacheStats.deleteSystemCache();

  // ---- 转发到 webdav_cache_manager_covers.dart（_WebDavCacheCovers）
static Future<Directory> _coversRoot() => _WebDavCacheCovers._coversRoot();
static Future<File?> cachedCoverFile(String hrefPath, {String? scopeKey}) => _WebDavCacheCovers.cachedCoverFile(hrefPath, scopeKey: scopeKey);
static Future<File?> saveCoverBytes(String hrefPath, Uint8List bytes, {String? scopeKey}) => _WebDavCacheCovers.saveCoverBytes(hrefPath, bytes, scopeKey: scopeKey);

  // ---- 转发到 webdav_cache_manager_downloads.dart（_WebDavCacheDownloads）
static void notePlaying(String bookPath, String? scopeKey) => _WebDavCacheDownloads.notePlaying(bookPath, scopeKey);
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
    Set<String>? manualSelection,
    Set<String>? refreshPaths,
    Map<String, int>? knownCached,
    bool authoritativeList = true,
    bool playbackRecovery = false,
  }) => _WebDavCacheDownloads.downloadBook(config: config, bookPath: bookPath, bookName: bookName, files: files, manual: manual, priorityStartIndex: priorityStartIndex, priority: priority, autoAhead: autoAhead, limit: limit, manualSelection: manualSelection, refreshPaths: refreshPaths, knownCached: knownCached, authoritativeList: authoritativeList, playbackRecovery: playbackRecovery);
static void cancelDownload(String bookPath, {String? scopeKey}) => _WebDavCacheDownloads.cancelDownload(bookPath, scopeKey: scopeKey);
static void cancelAllDownloads() => _WebDavCacheDownloads.cancelAllDownloads();
static void _dropQueued(String bookPath, {String? scopeKey}) => _WebDavCacheDownloads._dropQueued(bookPath, scopeKey: scopeKey);
static void _removeProgressFor(String bookPath, {String? scopeKey}) => _WebDavCacheDownloads._removeProgressFor(bookPath, scopeKey: scopeKey);
static void kick() => _WebDavCacheDownloads.kick();
static void _onReachabilityChanged() => _WebDavCacheDownloads._onReachabilityChanged();
static void _onEnergyChanged() => _WebDavCacheDownloads._onEnergyChanged();
static void _onNetworkChanged() => _WebDavCacheDownloads._onNetworkChanged();
static bool _policyBound(_DownloadJob job) => _WebDavCacheDownloads._policyBound(job);
static bool _isRunnable(_DownloadJob job) => _WebDavCacheDownloads._isRunnable(job);
static Future<bool> enforceCacheLimit({bool force = false}) => _WebDavCacheDownloads.enforceCacheLimit(force: force);
static Future<bool> _enforceCacheLimit({String? keepPath, String? keepScope, bool force = false}) => _WebDavCacheDownloads._enforceCacheLimit(keepPath: keepPath, keepScope: keepScope, force: force);
static void _fire(WebDavCacheEvent event) => _WebDavCacheDownloads._fire(event);

  // ---- 转发到 webdav_cache_manager_transfer.dart（_WebDavCacheTransfer）
static Future<_RunOutcome> _run(_DownloadJob job) => _WebDavCacheTransfer._run(job);
static int _clampIndex(int index, int length) => _WebDavCacheTransfer._clampIndex(index, length);
static Future<void> _deletePart(File part) => _WebDavCacheTransfer._deletePart(part);
static Future<void> seedPartMetaForTesting(File part, WebDavEntry entry, {String? session}) => _WebDavCacheTransfer.seedPartMetaForTesting(part, entry, session: session);
static Future<void> _promote(File part, File target) => _WebDavCacheTransfer._promote(part, target);

  // ---- 转发到 webdav_cache_manager_delete.dart（_WebDavCacheDelete）
static Future<bool> _removeDir(Directory dir) => _WebDavCacheDelete._removeDir(dir);
static Future<bool> deleteBook(String bookPath, {String? scopeKey}) => _WebDavCacheDelete.deleteBook(bookPath, scopeKey: scopeKey);
static Future<bool> deleteCachedEpisode(String bookPath, String relPath, {String? scopeKey}) => _WebDavCacheDelete.deleteCachedEpisode(bookPath, relPath, scopeKey: scopeKey);
static Future<bool> deleteCachedBook(WebDavCachedBook book) => _WebDavCacheDelete.deleteCachedBook(book);
static Future<void> invalidateOnSchemaChange() => _WebDavCacheDelete.invalidateOnSchemaChange();
static Future<bool> deleteAll() => _WebDavCacheDelete.deleteAll();
static Future<void> cleanupFinishedIfEnabled({
    String? exceptBookPath,
    String? exceptScopeKey,
    bool launch = false,
  }) => _WebDavCacheDelete.cleanupFinishedIfEnabled(exceptBookPath: exceptBookPath, exceptScopeKey: exceptScopeKey, launch: launch);
static Future<void> resetForTesting() => _WebDavCacheDelete.resetForTesting();

  // ---- 转发到 webdav_cache_manager_stream.dart（_WebDavCacheStream）
static Future<void> discardStreamWriter(String bookPath, String? scopeKey) => _WebDavCacheStream.discardStreamWriter(bookPath, scopeKey);
static Future<void> _discardAllStreamWriters() => _WebDavCacheStream._discardAllStreamWriters();
static WebDavStreamCacheWriter? streamWriter({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
  }) => _WebDavCacheStream.streamWriter(config: config, bookPath: bookPath, bookName: bookName, entry: entry);
static bool _streamCacheAllowed(String bookPath, String scopeKey, String relPath) => _WebDavCacheStream._streamCacheAllowed(bookPath, scopeKey, relPath);
static Future<void> _cleanupStaleStreamParts(
    Directory dir, {
    required String keepPath,
    required String scopeKey,
    required String bookPath,
  }) => _WebDavCacheStream._cleanupStaleStreamParts(dir, keepPath: keepPath, scopeKey: scopeKey, bookPath: bookPath);
static Future<void> _adoptStreamedFile({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
    required String scopeKey,
  }) => _WebDavCacheStream._adoptStreamedFile(config: config, bookPath: bookPath, bookName: bookName, entry: entry, scopeKey: scopeKey);

}

