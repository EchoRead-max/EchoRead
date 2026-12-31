import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_http.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sort.dart' as name_sort;
import 'package:event_bus/event_bus.dart';

part 'baidu_cache_chunked.dart';

/// 网盘缓存变化事件（与 WebDavCacheEvent 同口径）：单集落盘后广播进度事件，
/// 手动任务收尾/清缓存后广播 finished；缓存管理页据此实时刷新。
class BaiduCacheEvent {
  final String folderPath;

  /// 刚落盘/变化的文件全路径；清整目录/全部缓存时为空。
  final String filePath;

  /// 一批下载/清理结束。
  final bool finished;

  const BaiduCacheEvent({
    required this.folderPath,
    this.filePath = '',
    this.finished = false,
  });
}

/// 百度网盘播放的自动缓存：播到第 i 集时后台预取 i+1..i+3（串行，不抢播放带宽）；
/// 播到已缓存的集直接读本地文件（断网也能连播、不吃流量、不吃 dlink 时效）。
///
/// 与 WebDAV 缓存完全隔离：独立目录 `Documents/baidu_cache/`、独立清单，
/// 不碰 WebDavCacheManager 的任何状态——网盘入口是纯播放旁路（boss 拍板），
/// 这里只服务「接下来要听的几集」，书架/进度体系仍然零关联。
///
/// 下载门控沿用全局习惯：仅 Wi-Fi 开着且在蜂窝/低电量/离线时让路
/// （[WebDavNetwork.allowsAutoDownload]，用户只认识这一个开关）。
class BaiduCacheManager {
  BaiduCacheManager._();

  static final BaiduCacheManager instance = BaiduCacheManager._();

  static EventBus? _eventBus;

  /// 由 main() 注入全局 EventBus（与 WebDavCacheManager 同口径，避免包依赖循环）。
  static void bindEventBus(EventBus bus) {
    _eventBus = bus;
  }

  static void _fire(BaiduCacheEvent event) {
    final bus = _eventBus;
    if (bus == null) return;
    try {
      bus.fire(event);
    } catch (_) {}
  }

  /// 预取窗口：当前集之后 3 集。
  static const int windowCount = 3;

  /// 磁盘保底余量（与 WebDAV 缓存同口径 200MB）：低于它就不再预取。
  static const int minFreeReserveBytes = 200 * 1024 * 1024;

  /// 同一集连续失败两次就跳过（本会话内），窗口推进时自然换目标。
  static const int maxAttemptsPerFile = 2;

  /// 单集下载的请求保险丝：服务器反复返回截断/空区间时不能无限循环。
  static const int _maxDownloadRequests = 20;
  static const int _maxNoProgressRequests = 3;

  /// 瞬时断流 / HTTP 429 / 5xx 的退避阶梯（参考 Storii TrackTransfer）：
  /// 保留 .part 从磁盘断点续传，最多退避重试 3 次（500ms / 1s / 2s）再判失败。
  static const List<Duration> downloadRetryDelays = <Duration>[
    Duration(milliseconds: 500),
    Duration(seconds: 1),
    Duration(seconds: 2),
  ];

  /// 测试注入：记录退避时长并立即返回，不必在单测里真等秒级延迟。
  @visibleForTesting
  static Future<void> Function(Duration duration)? downloadDelayForTesting;

  /// HTTP 客户端工厂（与 BaiduAudioSource.clientFactory 同口径，便于测试统计并发连接）。
  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  /// 大文件多连接分块下载阈值：达到该大小且从头下载时拆成多段并发拉取。
  /// 小文件保持单流，避免多一次握手与合并开销反而变慢。
  static int chunkedDownloadMinBytes = 8 * 1024 * 1024;

  /// 大文件分块并发段数（百度 CDN 单连接常被限速，3 段是速度与请求压力的折中）。
  static const int chunkedDownloadParts = 3;

  /// 把 [size] 字节均分成 [parts] 个闭区间 `[start, end]`（包含两端），余数从前向后各分 1 字节。
  /// 纯函数：不重叠、不留空洞，拼接后严格覆盖 `0 .. size-1`。
  static List<({int start, int end})> chunkRangesFor(
    int size, {
    int parts = chunkedDownloadParts,
  }) {
    if (size <= 0 || parts <= 0) return const [];
    final effectiveParts = size < parts ? size : parts;
    final base = size ~/ effectiveParts;
    final rem = size % effectiveParts;
    final ranges = <({int start, int end})>[];
    var cursor = 0;
    for (var i = 0; i < effectiveParts; i++) {
      final len = base + (i < rem ? 1 : 0);
      ranges.add((start: cursor, end: cursor + len - 1));
      cursor += len;
    }
    return ranges;
  }

  static Future<void> _downloadBackoff(int failureCount) {
    final index = failureCount <= 1
        ? 0
        : (failureCount - 1 < downloadRetryDelays.length
              ? failureCount - 1
              : downloadRetryDelays.length - 1);
    final delay = downloadRetryDelays[index];
    final custom = downloadDelayForTesting;
    return custom != null ? custom(delay) : Future<void>.delayed(delay);
  }

  static bool _isTransientDownloadError(Object e) =>
      e is SocketException ||
      e is TimeoutException ||
      e is HttpException ||
      e is http.ClientException;

  static const String _manifestName = 'manifest.json';

  /// 测试注入：缓存根目录。
  @visibleForTesting
  static String? rootOverride;

  Directory? _base;
  StreamSubscription<int?>? _indexSub;
  VoidCallback? _networkListener;
  VoidCallback? _lifecycleListener;

  // 当前播放列表快照（一个文件夹 = 一本书的队列）。
  String _folderPath = '';
  List<BaiduEntry> _entries = const [];
  int _currentIndex = -1;

  /// 待下载窗口（有序；_downloading 是正在下的那集）。
  final List<int> _pending = <int>[];
  final Set<int> _downloading = <int>{};
  bool _pumping = false;

  /// 本会话失败计数（按 fsId）。
  final Map<int, int> _failures = <int, int>{};

  /// 清单内存缓存：播放器每个 Range 请求都会查缓存；不能每次都读盘+解 JSON。
  final Map<String, Map<String, dynamic>> _manifests =
      <String, Map<String, dynamic>>{};

  /// fsId 二级索引（dir.path -> fsId -> (文件名, 大小)）：播放器每个 Range
  /// 请求都会查 cachedFileFor，避免每次 O(n) 扫整份清单 + stat。
  final Map<String, Map<int, ({String name, int size})>> _fsIdIndex = {};

  /// 清单串行写锁：setPlaylist / 下载收尾 / 删条目可能同时改同一份
  /// manifest.json，各自基于内存快照落盘会互相覆盖（丢已下好的集）。
  /// 所有「读-改-落盘」都在同一把锁内完成，落盘前重读当前清单。
  Future<void> _manifestLockTail = Future<void>.value();

  /// 预算淘汰串行锁：多个下载同时收尾时各自触发淘汰，串行化避免重复统计/重复删。
  Future<void> _budgetLockTail = Future<void>.value();

  /// 在途下载预估字节（key -> entry.size）：磁盘与预算判断都把在途量计入，
  /// 防多个并发任务各自检查时都看到空间够、同时写满磁盘。
  final Map<String, int> _inflightSizes = <String, int>{};

  /// 全局下载并发上限：自动预取 + 多个手动任务不能无限制开 HTTP 连接抢带宽。
  static const int maxConcurrentDownloads = 2;
  int _activeDownloads = 0;
  final List<Completer<void>> _downloadWaiters = <Completer<void>>[];

  /// 整集下载期间的 dlink 复用：一个 60MB 文件若分 30 段就打 30 次百度 API，
  /// 徒增频控风险；只在 403/410 时重解析（与 BaiduStreamAudioSource 一致）。
  final Map<String, String> _activeDlinks = <String, String>{};

  /// 最近一次写清单 usedAt 的时间（按目录）：换集节流，避免每次都写盘。
  final Map<String, DateTime> _usedAtWritten = <String, DateTime>{};

  /// 最近一次手动缓存失败原因（供 UI 给出可操作提示，而非一律「缓存失败」）。
  BaiduCacheFailure lastFailure = BaiduCacheFailure.none;

  Directory? get baseDir => _base;

  /// 串行执行清单读-改-写：避免两个任务各自读旧快照后互相覆盖。
  Future<T> _withManifestLock<T>(Future<T> Function() action) {
    final tail = _manifestLockTail;
    final next = Completer<void>();
    _manifestLockTail = next.future;
    return tail.catchError((Object _) {}).then((_) async {
      try {
        return await action();
      } finally {
        next.complete();
      }
    });
  }

  /// 串行执行预算淘汰。
  Future<T> _withBudgetLock<T>(Future<T> Function() action) {
    final tail = _budgetLockTail;
    final next = Completer<void>();
    _budgetLockTail = next.future;
    return tail.catchError((Object _) {}).then((_) async {
      try {
        return await action();
      } finally {
        next.complete();
      }
    });
  }

  Future<void> _acquireDownloadSlot() async {
    if (_activeDownloads < maxConcurrentDownloads) {
      _activeDownloads++;
      return;
    }
    final waiter = Completer<void>();
    _downloadWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseDownloadSlot() {
    if (_downloadWaiters.isNotEmpty) {
      _downloadWaiters.removeAt(0).complete();
    } else if (_activeDownloads > 0) {
      _activeDownloads--;
    }
  }

  /// 幂等初始化句柄：并发/重复调用 [init] 复用同一个 Future，
  /// 让 main 可以 `await` 它，避免冷启恢复先于 `_base` 就绪而把已有缓存当空。
  Future<void>? _initFuture;

  /// main() 里调用一次（需 await）：建目录 + 挂播放器索引监听（换集推进预取窗口；
  /// 切到非百度源时清空播放列表，不再预取）。
  Future<void> init(AudioPlayer player) {
    final running = _initFuture;
    if (running != null) return running;
    final future = _init(player);
    _initFuture = future;
    return future;
  }

  Future<void> _init(AudioPlayer player) async {
    try {
      final docs = await getApplicationDocumentsDirectory();
      _base = rootOverride == null
          ? Directory('${docs.path}${Platform.pathSeparator}baidu_cache')
          : Directory(rootOverride!);
      if (!await _base!.exists()) await _base!.create(recursive: true);
      // 有声书缓存不该进 iCloud/未加密备份。
      unawaited(StorageSpace.excludeFromBackup(_base!.path));
    } catch (e) {
      LogUtils.loge('BAIDU', 'cache dir init failed: $e');
    }
    _indexSub = player.currentIndexStream.listen((index) {
      if (index == null) return;
      if (_currentSourceIsBaidu(player)) {
        _advanceWindow(index);
      } else {
        clearPlaylist();
      }
    });
    _ensureNetworkListener();
    // 启动时清掉上次崩溃留下的 .part/.tmp/孤儿，并恢复未完成的手动缓存任务。
    // ❗必须先清完孤儿再恢复任务：否则孤儿清理（删 >24h 的 .part）会和续传
    // 任务同时操作同一个残片，把正在续传的文件删掉/拼坏。
    unawaited(_startupMaintenance());
  }

  Future<void> _startupMaintenance() async {
    try {
      // 孤儿清理会删文件/读清单，必须与下载收尾的清单读-改-写走同一把锁。
      await _withManifestLock(_cleanupOrphans);
    } catch (e) {
      LogUtils.loge('BAIDU', 'cleanup orphans failed: $e');
    }
    await _resumePersistedManualTasks();
  }

  void _ensureNetworkListener() {
    if (_networkListener == null) {
      _networkListener = _onNetworkChanged;
      WebDavNetwork.status.addListener(_networkListener!);
    }
    if (_lifecycleListener == null) {
      _lifecycleListener = () {
        // 退后台期间系统 Doze / 网络静默抖动未必触发 connectivity 回调；
        // 回到前台时补一次窗口推进（_pump 内部对 _downloading/_pending 去重，
        // 不会和仍在跑的任务重复拉同一文件）。
        if (!AppLifecycle.backgrounded) _onNetworkChanged();
      };
      AppLifecycle.notifier.addListener(_lifecycleListener!);
    }
  }

  /// 「仅 Wi-Fi + 蜂窝时让路、回 Wi-Fi 再冲」不能只停留在注释：
  /// 播放器可能一集播很久，期间没有换集事件，必须由网络变化触发一次。
  void _onNetworkChanged() {
    if (!WebDavNetwork.allowsAutoDownload()) return;
    // 网络恢复（或回到允许下载的 Wi-Fi）：清掉此前的失败计数，并把窗口里
    // 曾因失败超限被移出 _pending 的集重新补回，避免本会话永久漏缓存。
    _failures.clear();
    if (_pending.isEmpty) {
      if (_entries.isEmpty ||
          _currentIndex < 0 ||
          _currentIndex >= _entries.length ||
          _folderPath.isEmpty) {
        return;
      }
      _advanceWindow(_currentIndex);
      return;
    }
    unawaited(_pump());
  }

  static bool _currentSourceIsBaidu(AudioPlayer player) =>
      player.sequenceState.currentSource is BaiduStreamAudioSource;

  /// 点播/换集入口：登记整本书（文件夹）的队列并启动预取窗口。
  void setPlaylist({
    required String folderPath,
    required List<BaiduEntry> entries,
    required int startIndex,
  }) {
    _folderPath = folderPath;
    _entries = List.of(entries);
    _failures.clear();
    _advanceWindow(startIndex);
    // 清单的 dir / usedAt 落盘与下载收尾共用串行锁，避免双写互相覆盖。
    unawaited(_noteFolderUsed(folderPath));
  }

  /// 在清单里记下「这本书最近在听」：预算淘汰按 usedAt 排，而不是用文件
  /// mtime 近似（自动预取不断刷新 mtime 会让正在听的目录被误判为最旧/最新）。
  /// 5 分钟内同一目录只落盘一次；目录身份不对时立即修正。
  Future<void> _noteFolderUsed(String folderPath) async {
    if (folderPath.isEmpty || _base == null) return;
    final now = DateTime.now();
    final dir = _folderDirOf(folderPath);
    final last = _usedAtWritten[dir.path];
    if (last != null && now.difference(last) < const Duration(minutes: 5)) {
      // 目录身份不对（哈希碰撞/旧清单串目录）仍要立刻复核。
      final cached = _manifests[dir.path];
      if (cached != null && cached['dir'] == folderPath) return;
    }
    await _withManifestLock(() async {
      // 还没有任何已缓存集时别为记 usedAt 凭空造目录/空清单。
      if (!await dir.exists() ||
          !await File('${dir.path}${Platform.pathSeparator}$_manifestName')
              .exists()) {
        return;
      }
      final manifest = await _loadManifest(
        dir,
        folderPath,
        refreshFromDisk: true,
      );
      if (manifest['dir'] != folderPath) return;
      final current = _usedAtWritten[dir.path];
      if (current != null &&
          now.difference(current) < const Duration(minutes: 5)) {
        return;
      }
      manifest['dir'] = folderPath;
      manifest['usedAt'] = now.toIso8601String();
      await _writeManifestLocked(dir, manifest);
      _usedAtWritten[dir.path] = now;
    });
  }

  /// 正在缓存的书的目录（没在播百度源时为 null）。缓存管理弹层用它对准
  /// 「本书」的统计口径——按弹层打开时页面浏览的目录算是错的（用户从别处
  /// 打开弹层就显示 0，被当成「没有缓存」）。
  String? get playlistFolder => _folderPath.isEmpty ? null : _folderPath;

  /// 清理代数：clearPlaylist / clearFolder 时 +1。在途下载在收尾（rename/
  /// manifest）前校验代数与目录，不匹配就丢弃残片——否则清掉的书会被在途
  /// 下载连目录带文件「复活」出来。
  int _epoch = 0;

  /// 手动缓存全局代数：clearAll / dispose / cancelManualCache 时 +1，让所有
  /// 在途手动下载作废。换书/换集不递增；清单个目录只作废指向它的任务
  /// （[_cancelManualTasksOf]），不会连累别的目录正在下的手动缓存。
  int _manualEpoch = 0;

  /// 正在执行 clearAll（清空全部缓存）：期间任何手动任务都视为失效，
  /// 防止清空过程中新发起的任务/收尾窗口把目录或清单又写回来。
  bool _clearingAll = false;

  /// 在途手动任务：cacheEntries / cacheOne 各领一个，互不打断。
  final List<_ManualTask> _manualTasks = <_ManualTask>[];
  int _manualTaskSeq = 0;

  /// 同一目标文件只允许一个下载在途：手动缓存与自动预取可能同时命中同一集，
  /// 两个 sink 同时向同一个 .part 追加写必然拼出坏文件（md5 也必然不过）。
  final Map<String, Future<bool>> _inflightDownloads = <String, Future<bool>>{};

  _ManualTask _newManualTask(String folderPath) {
    final task = _ManualTask(++_manualTaskSeq, _manualEpoch, folderPath);
    _manualTasks.add(task);
    return task;
  }

  void _endManualTask(_ManualTask task) {
    _manualTasks.remove(task);
    if (!task.settled.isCompleted) task.settled.complete();
  }

  bool _manualAlive(_ManualTask task) =>
      !_clearingAll && !task.cancelled && task.epoch == _manualEpoch;

  void _cancelManualTasksOf(String folderPath) {
    for (final task in _manualTasks) {
      if (task.folderPath == folderPath) {
        // 立即关闭在途 HTTP 连接，取消不必等到 60s 活性超时。
        task.cancelNow();
        // 目录正被清掉：收尾时绝不能把清单再写回去「复活」它。
        task.cleared = true;
      }
    }
    unawaited(_clearManualTask(folderPath));
  }

  /// 取消指定目录的在途手动缓存，不影响别的目录（页面「取消」按钮用）。
  void cancelManualCacheOf(String folderPath) =>
      _cancelManualTasksOf(folderPath);

  /// 切走（播放 WebDAV/清空队列）时停掉预取；在途下载收尾时按代数丢弃。
  void clearPlaylist() {
    _epoch++;
    _folderPath = '';
    _entries = const [];
    _currentIndex = -1;
    _pending.clear();
  }

  /// 取消所有在途手动缓存（在途单集在下一个数据块/收尾处丢弃残片）。
  /// 只影响手动任务；自动预取由 clearPlaylist 控制。
  void cancelManualCache() {
    _manualEpoch++;
    for (final task in _manualTasks) {
      task.cancelNow();
    }
    unawaited(_clearAllManualTasks());
  }

  /// 手动缓存队列持久化：进程被杀/重启后能接着下完用户主动发起的任务。
  static const String _manualQueueKey = 'baidu_cache_manual_queue_v1';

  static Map<String, dynamic> _entryToJson(BaiduEntry e) => <String, dynamic>{
    'fs_id': e.fsId,
    'path': e.path,
    'name': e.name,
    'is_dir': e.isDirectory,
    'size': e.size,
    if (e.md5 != null) 'md5': e.md5,
  };

  static BaiduEntry _entryFromJson(Object? raw) {
    if (raw is! Map) {
      return const BaiduEntry(
        fsId: 0,
        path: '',
        name: '',
        isDirectory: false,
        size: 0,
      );
    }
    final fsId = raw['fs_id'];
    final size = raw['size'];
    return BaiduEntry(
      fsId: fsId is int ? fsId : int.tryParse('$fsId') ?? 0,
      path: raw['path'] is String ? raw['path'] as String : '',
      name: raw['name'] is String ? raw['name'] as String : '',
      isDirectory: raw['is_dir'] == true,
      size: size is int ? size : int.tryParse('$size') ?? 0,
      md5: raw['md5'] is String ? raw['md5'] as String : null,
    );
  }

  Future<void> _saveManualTask(
    String folderPath,
    List<BaiduEntry> remaining,
  ) async {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    try {
      final decoded = jsonDecode(prefs.getString(_manualQueueKey) ?? '{}');
      final map = decoded is Map<String, dynamic>
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
      if (remaining.isEmpty) {
        map.remove(folderPath);
      } else {
        map[folderPath] = [for (final e in remaining) _entryToJson(e)];
      }
      if (map.isEmpty) {
        await prefs.remove(_manualQueueKey);
      } else {
        await prefs.setString(_manualQueueKey, jsonEncode(map));
      }
    } catch (e) {
      LogUtils.logw('BAIDU', 'persist manual cache task failed: $e');
    }
  }

  Future<void> _clearManualTask(String folderPath) =>
      _saveManualTask(folderPath, const []);

  Future<void> _clearAllManualTasks() async {
    try {
      await SPUtils.prefs?.remove(_manualQueueKey);
    } catch (_) {}
  }

  /// 启动时恢复上次未完成的手动整目录/单集缓存（已有合格缓存会自动跳过）。
  Future<void> _resumePersistedManualTasks() async {
    final prefs = SPUtils.prefs;
    if (prefs == null || _base == null) return;
    Map<String, dynamic> saved;
    try {
      final decoded = jsonDecode(prefs.getString(_manualQueueKey) ?? '{}');
      if (decoded is! Map<String, dynamic> || decoded.isEmpty) return;
      saved = decoded;
    } catch (_) {
      await _clearAllManualTasks();
      return;
    }
    await _clearAllManualTasks();
    for (final e in saved.entries) {
      if (e.value is! List || (e.value as List).isEmpty) continue;
      final folder = e.key;
      final entries = [for (final item in e.value as List) _entryFromJson(item)]
          .where(
            (x) => x.fsId > 0 && x.size > 0 && BaiduAudioFilter.isAudio(x.path),
          )
          .toList();
      if (folder.isEmpty || entries.isEmpty) continue;
      LogUtils.log(
        'BAIDU',
        'resume manual cache: $folder (${entries.length} files)',
      );
      // 启动恢复是无人看守的后台任务：建目录/量空间这类预检 IO 抛出的异常没有
      // 调用方能接，会变成未处理的异步异常；在这里记一笔就行。
      unawaited(
        cacheEntries(folderPath: folder, entries: entries).then<void>(
          (_) {},
          onError: (Object e) => LogUtils.loge(
            'BAIDU',
            'resume manual cache failed for $folder: ${e.runtimeType}',
          ),
        ),
      );
    }
  }

  /// 手动缓存指定目录的音频（与自动预取不同：不受「仅 Wi-Fi」等自动下载
  /// 门控限制，用户主动发起就照做；只受磁盘余量与全局并发/播放闸门保护）。
  ///
  /// 串行下载，逐集复用断点续传 / 大小与 md5 校验 / 清单落盘；已缓存的集
  /// 自动跳过。返回成功与失败集数，[onProgress] 每完成一集回调一次，
  /// [shouldCancel] 返回 true 时在下一条前停止。
  Future<({int done, int total, int failed})> cacheEntries({
    required String folderPath,
    required List<BaiduEntry> entries,
    void Function(int done, int total)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    if (_base == null || folderPath.isEmpty) {
      return (done: 0, total: 0, failed: 0);
    }
    final audios = entries
        .where(
          (e) =>
              !e.isDirectory && e.size > 0 && BaiduAudioFilter.isAudio(e.path),
        )
        .toList();
    // 每批任务各领一个令牌：不能递增全局代数，否则会把另一个目录/单集的
    // 手动缓存一起打断。
    final task = _newManualTask(folderPath);
    lastFailure = BaiduCacheFailure.none;
    await _saveManualTask(folderPath, audios);
    var done = 0;
    var failed = 0;
    try {
      for (final entry in audios) {
        if (!_manualAlive(task)) break;
        if (shouldCancel?.call() ?? false) break;
        // 手动缓存同样让路播放起播/缓冲，避免整目录下载把正在听的流卡住。
        await PlaybackIoGate.waitUntilIdle(
          shouldAbort: () => !_manualAlive(task),
        );
        if (!_manualAlive(task) || (shouldCancel?.call() ?? false)) break;
        final ok = await _downloadOne(entry, manualTask: task);
        // 下载途中被取消：这一集不算失败，也不再回调进度（进度条停在原处）。
        if (!_manualAlive(task) || (shouldCancel?.call() ?? false)) break;
        if (ok) {
          done++;
        } else {
          failed++;
        }
        onProgress?.call(done + failed, audios.length);
        await _saveManualTask(folderPath, audios.skip(done + failed).toList());
      }
    } finally {
      _endManualTask(task);
      await _clearManualTask(folderPath);
      _fire(BaiduCacheEvent(folderPath: folderPath, finished: true));
    }
    return (done: done, total: audios.length, failed: failed);
  }

  /// 手动缓存单集（列表里的下载按钮）。
  Future<bool> cacheOne(String folderPath, BaiduEntry entry) async {
    final task = _newManualTask(folderPath);
    lastFailure = BaiduCacheFailure.none;
    await _saveManualTask(folderPath, [entry]);
    try {
      await PlaybackIoGate.waitUntilIdle(
        shouldAbort: () => !_manualAlive(task),
      );
      if (!_manualAlive(task)) return false;
      return await _downloadOne(entry, manualTask: task);
    } finally {
      _endManualTask(task);
      await _clearManualTask(folderPath);
      _fire(BaiduCacheEvent(folderPath: folderPath, finished: true));
    }
  }

  void _advanceWindow(int index) {
    if (_entries.isEmpty || index < 0 || index >= _entries.length) return;
    _currentIndex = index;
    // 只预取后续 3 集：当前集正在在线流播时再整集下载同一文件，等于同一集
    // 双份流量、两次 dlink 解析，还会抢播放带宽。当前集想离线留存可手动缓存。
    final nextWindow = <int>[
      for (var i = 1; i <= windowCount; i++)
        if (index + i < _entries.length) index + i,
    ];
    final wanted = nextWindow.toSet();
    // 重建窗口时保留仍在新窗口内、已在途的任务，避免快进/短集时反复打断
    // 导致一集都下不完；越界的队列项自然丢弃。
    final retained = <int>[];
    for (final i in _pending) {
      if (wanted.contains(i) && !retained.contains(i)) retained.add(i);
    }
    for (final i in nextWindow) {
      if (!retained.contains(i)) retained.add(i);
    }
    _pending
      ..clear()
      ..addAll(retained);
    unawaited(_noteFolderUsed(_folderPath));
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_pumping) return;
    final base = _base;
    if (base == null) return;
    _pumping = true;
    try {
      while (_pending.isNotEmpty) {
        // 门控按任务逐个查（与 WebDAV 口径一致）：Wi-Fi 起播、中途转蜂窝时
        // 不继续把剩下的集走蜂窝流量。窗口保留，条件恢复后由下一次触发再冲。
        if (!WebDavNetwork.allowsAutoDownload()) return;
        final index = _pending.first;
        if (index >= _entries.length) {
          _pending.removeAt(0);
          continue;
        }
        final entry = _entries[index];
        if (entry.size <= 0 ||
            (_failures[entry.fsId] ?? 0) >= maxAttemptsPerFile) {
          // 0 字节是服务器侧坏条目：跳过且不计失败（重试也不会好）。
          _pending.removeAt(0);
          continue;
        }
        // 播放优先：播放器起播/缓冲时缓存先让路（与 WebDAV 共用一条闸门）。
        // 等待期间窗口可能被换血/清空：只在队首没变时继续这一条。
        await PlaybackIoGate.waitUntilIdle(
          shouldAbort: () =>
              !WebDavNetwork.allowsAutoDownload() || _pending.isEmpty,
        );
        if (!WebDavNetwork.allowsAutoDownload()) return;
        if (_pending.isEmpty) break;
        if (_pending.first != index) continue;
        if (index >= _entries.length) continue;
        // 等待期间可能换了书/换了清单但下标仍为 0：必须重新核对条目身份，
        // 否则会拿着旧书的 entry 往新书的目录里下。
        final current = _entries[index];
        if (current.fsId != entry.fsId ||
            current.path != entry.path ||
            current.size != entry.size) {
          continue;
        }
        _downloading.add(index);
        try {
          bool ok;
          try {
            ok = await _downloadOne(entry);
          } catch (e) {
            // _downloadOne 收尾（md5 校验/改名/清单落盘）抛出的磁盘异常不能逃出
            // pump：否则未捕获异步异常 + 该条不移出队列，会被尾巴的补触发反复重下。
            LogUtils.loge('BAIDU', 'cache ${entry.name} unexpected: $e');
            ok = false;
          }
          if (!ok) {
            // 下载途中切到蜂窝/低电量等门控态：不计失败、不移出窗口，
            // 保留 .part，回 Wi-Fi 后由 _onNetworkChanged 接着续传。
            if (!WebDavNetwork.allowsAutoDownload()) return;
            _failures[entry.fsId] = (_failures[entry.fsId] ?? 0) + 1;
          }
        } finally {
          _downloading.remove(index);
        }
        // 下载挂起期间窗口可能已换血/清空：只移除「确实还是队首、且就是刚下的
        // 这一集」的那条。换书后 _advanceWindow 会重建出同样的下标：只比数字的
        // 话会把新书从未下过的首项错删掉，新书的第一集从此没人预取。
        if (_pending.isNotEmpty && _pending.first == index) {
          final head = _entries[index];
          if (head.fsId == entry.fsId && head.path == entry.path) {
            _pending.removeAt(0);
          }
        }
      }
    } finally {
      _pumping = false;
    }
    // 退出空档里换血的新窗口（setPlaylist 撞上「循环刚结束、标志未清」的
    // 瞬间会提前返回）：这里补触发一轮，否则窗口永远没人消费。
    if (_pending.isNotEmpty) unawaited(_pump());
  }

  static String folderDirName(String folderPath) {
    // 根目录直接放音频的场景：没有名字可取，用固定段（'/' 切完是空表，
    // 取 .last 会抛 StateError 把预取整个毒死）。
    final segments = folderPath.split('/').where((s) => s.isNotEmpty).toList();
    final display = segments.isEmpty ? '__root__' : segments.last;
    final safe = display.replaceAll(RegExp(r'[/\\:*?"<>|\x00]'), '_');
    // 别把代理对（emoji 等）从中间切开，否则落盘会报非法文件名（与 WebDAV 的
    // bookDirName 同口径）。
    var trimmed = safe;
    if (trimmed.length > 24) {
      final unit = trimmed.codeUnitAt(23);
      trimmed = trimmed.substring(
        0,
        unit >= 0xD800 && unit <= 0xDBFF ? 23 : 24,
      );
    }
    return '${WebDavApi.djb2Hex(folderPath)}_$trimmed';
  }

  Directory _folderDirOf(String folderPath) => Directory(
    '${_base!.path}${Platform.pathSeparator}${folderDirName(folderPath)}',
  );

  /// [refreshFromDisk] 用于所有「读-改-写」入口：落盘前必须重读磁盘最新
  /// 清单，避免两个任务基于各自的内存快照互相覆盖。
  Future<Map<String, dynamic>> _loadManifest(
    Directory dir,
    String folderPath, {
    bool refreshFromDisk = false,
  }) async {
    if (!refreshFromDisk) {
      final cached = _manifests[dir.path];
      if (cached != null) return cached;
    }
    final file = File('${dir.path}${Platform.pathSeparator}$_manifestName');
    Map<String, dynamic>? disk;
    var corrupt = false;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) {
        disk = decoded;
      } else {
        corrupt = true;
      }
    } on FormatException {
      corrupt = true;
    } catch (_) {}
    if (disk != null) {
      // 哈希碰撞/目录串了：这份清单不属于当前 folderPath，绝不把它当本书的。
      final owner = disk['dir'];
      if (owner is String && owner.isNotEmpty && owner != folderPath) {
        LogUtils.loge(
          'BAIDU',
          'cache folder hash collision: $owner != $folderPath',
        );
        return <String, dynamic>{
          'v': 1,
          'dir': folderPath,
          'files': <String, dynamic>{},
        };
      }
      disk['dir'] = folderPath;
      _manifests[dir.path] = disk;
      _indexManifest(dir.path, disk);
      return disk;
    }
    if (corrupt) {
      // 坏 JSON 不写回内存缓存（否则空快照会掩盖暂时读失败），也不删除文件，
      // 下次下载收尾用新清单覆盖它即可自愈。
      LogUtils.logw('BAIDU', 'cache manifest corrupt, ignoring empty snapshot');
      return <String, dynamic>{
        'v': 1,
        'dir': folderPath,
        'files': <String, dynamic>{},
      };
    }
    final cached = refreshFromDisk ? _manifests[dir.path] : null;
    if (cached != null) return cached;
    // 目录元数据必须用「这份清单属于哪个目录」：手动缓存别的书时 _folderPath
    // 还停在正在播的书上，写进去会串目录（甚至空串）。
    final empty = <String, dynamic>{
      'v': 1,
      'dir': folderPath,
      'files': <String, dynamic>{},
    };
    _manifests[dir.path] = empty;
    _indexManifest(dir.path, empty);
    return empty;
  }

  void _indexManifest(String dirPath, Map<String, dynamic> manifest) {
    final files = manifest['files'];
    final index = <int, ({String name, int size})>{};
    if (files is Map<String, dynamic>) {
      for (final e in files.entries) {
        final meta = e.value;
        if (meta is! Map<String, dynamic>) continue;
        final fsId = meta['fs_id'];
        final size = meta['size'];
        if (fsId is int && fsId > 0 && size is int && size > 0) {
          index[fsId] = (name: e.key, size: size);
        }
      }
    }
    _fsIdIndex[dirPath] = index;
  }

  /// 必须在 [_withManifestLock] 内调用。返回是否真正落盘成功（失败不能显示缓存成功）。
  Future<bool> _writeManifestLocked(
    Directory dir,
    Map<String, dynamic> manifest,
  ) async {
    File? tmp;
    File? backup;
    try {
      final target = File('${dir.path}${Platform.pathSeparator}$_manifestName');
      // tmp 唯一名：即使外部有残留写者也不会互相截断。
      tmp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      final encoded = jsonEncode(manifest);
      await tmp.writeAsString(encoded, flush: true);
      // 落盘前先校验临时文件可解析，防半写/坏 JSON 覆盖掉旧清单。
      final decoded = jsonDecode(await tmp.readAsString());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('manifest not object');
      }
      backup = File('${target.path}.bak');
      if (await target.exists()) {
        if (await backup.exists()) {
          try {
            await backup.delete();
          } catch (_) {}
        }
        await target.rename(backup.path);
      }
      try {
        await tmp.rename(target.path);
      } catch (e) {
        // 原子替换失败：恢复旧清单，不能落得两份都没有。
        if (await backup.exists() && !await target.exists()) {
          try {
            await backup.rename(target.path);
          } catch (_) {}
        }
        rethrow;
      }
      if (await backup.exists()) {
        try {
          await backup.delete();
        } catch (_) {}
      }
      _manifests[dir.path] = manifest;
      _indexManifest(dir.path, manifest);
      return true;
    } catch (e) {
      LogUtils.loge('BAIDU', 'cache manifest write failed: $e');
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return false;
    }
  }

  /// 清掉整份清单并尽量删掉目录（只在目录确已不该存在时用）。必须在锁内调用。
  Future<void> _wipeManifestLocked(Directory dir) async {
    _manifests.remove(dir.path);
    _fsIdIndex.remove(dir.path);
    try {
      await File('${dir.path}${Platform.pathSeparator}$_manifestName').delete();
    } catch (_) {}
    try {
      if (await dir.exists()) await dir.delete();
    } catch (_) {}
  }

  /// 这些条目里已有合格本地缓存的部分（保持原顺序）。离线冷启建临时队列用：
  /// 只把真能播的集放进播放器，没缓存的一律不进（否则整条队列请求都会失败）。
  Future<List<BaiduEntry>> cachedSubsetOf(
    String folderPath,
    List<BaiduEntry> entries,
  ) async {
    if (_base == null || folderPath.isEmpty) return const <BaiduEntry>[];
    final out = <BaiduEntry>[];
    for (final entry in entries) {
      if (entry.isDirectory) continue;
      if (await cachedFileFor(entry.fsId, entry.path) != null) out.add(entry);
    }
    return out;
  }

  /// 该集是否已有通过校验的本地缓存；有则返回文件。
  /// [folderPath] 从音频源自己的 path 推导（父目录），不依赖播放列表状态。
  Future<File?> cachedFileFor(int fsId, String filePath) async {
    final base = _base;
    if (base == null) return null;
    try {
      final folderPath = parentOf(filePath);
      final dir = _folderDirOf(folderPath);
      final hit = _fsIdIndex[dir.path]?[fsId];
      if (hit != null) {
        final file = File('${dir.path}${Platform.pathSeparator}${hit.name}');
        if (!await file.exists() || await file.length() != hit.size) {
          return null;
        }
        return file;
      }
      // 索引未命中：回退扫清单一次并重建索引（兼容旧内存态/外部改动）。
      final manifest = await _loadManifest(dir, folderPath);
      final files = manifest['files'];
      if (files is! Map<String, dynamic>) return null;
      _indexManifest(dir.path, manifest);
      final indexed = _fsIdIndex[dir.path]?[fsId];
      if (indexed == null) return null;
      final file = File('${dir.path}${Platform.pathSeparator}${indexed.name}');
      if (!await file.exists() || await file.length() != indexed.size) {
        return null;
      }
      return file;
    } catch (_) {
      return null;
    }
  }

  /// `/有声书/书一/01.mp3` → `/有声书/书一`（根下直接放文件 → '/'）。
  static String parentOf(String filePath) {
    final slash = filePath.lastIndexOf('/');
    return slash <= 0 ? '/' : filePath.substring(0, slash);
  }

  // ------------------------------------------------ 存储 management（清理/预算）

  /// 网盘缓存总预算：超过后按「最久没动过的书」整本淘汰（正在播的书永不淘汰）。
  static const int budgetBytes = 2 * 1024 * 1024 * 1024;

  /// 测试注入：把 2GB 预算缩小到可测规模。
  @visibleForTesting
  static int? budgetOverrideForTesting;

  /// 缓存格式代数：1.3.0 给文件名加 fsId 后缀、1.3.1 加 .part.meta sidecar。
  /// 启动比对 SP，升级 → 整树清掉（旧名文件已无引用，清掉省空间防误读）。
  static const int cacheSchemaVersion = 2;
  static const String _schemaKey = 'baidu_cache_schema_v';

  /// 启动时调用（instance：复用单例的 _base 与 clearAll）。
  Future<void> invalidateOnSchemaChange() async {
    final prefs = SPUtils.prefs;
    if (prefs == null || _base == null) return;
    final stored = prefs.getInt(_schemaKey);
    if (stored == cacheSchemaVersion) return;
    if (stored == null) {
      // 第一次引入代数键：存量缓存就是当前格式（1.3.2 起），只记账不清盘——
      // 升级不能把用户的离线缓存整树清空。
      await prefs.setInt(_schemaKey, cacheSchemaVersion);
      return;
    }
    LogUtils.log(
      'BAIDU',
      'cache schema $stored -> $cacheSchemaVersion, clearing',
    );
    await clearAll();
    await prefs.setInt(_schemaKey, cacheSchemaVersion);
  }

  static Future<int> _dirSize(Directory dir) async {
    try {
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          // manifest.json 是缓存元数据不是音频/残片，不计入占用与残片统计
          // （否则每本书凭空多出几百字节「残片」）。
          if (entity.path.split(Platform.pathSeparator).last == _manifestName) {
            continue;
          }
          try {
            total += await entity.length();
          } catch (_) {}
        } else if (entity is Directory) {
          total += await _dirSize(entity);
        }
      }
      return total;
    } on PathNotFoundException {
      // 遍历到一半目录被清掉（清理与在途下载竞态）：按 0 算，别让
      // fire-and-forget 的预算统计抛成未处理异步异常。
      return 0;
    }
  }

  /// 目录里最新一个文件的修改时间：清单没有 usedAt 时的回退口径（兼容旧缓存
  /// 与单测里手工构造的目录）。
  static Future<DateTime> _lastTouched(Directory dir) async {
    var latest = DateTime.fromMillisecondsSinceEpoch(0);
    if (!await dir.exists()) return latest;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      try {
        final modified = (await entity.stat()).modified;
        if (modified.isAfter(latest)) latest = modified;
      } catch (_) {}
    }
    return latest;
  }

  /// 这本书最近一次「在听」的时间：优先清单里持久化的 usedAt，没有才回退
  /// 文件 mtime。自动预取会不断写新文件刷新 mtime，不能用它判断哪本书更旧。
  Future<DateTime> _lastUsedOf(Directory dir) async {
    try {
      final decoded = jsonDecode(
        await File('${dir.path}${Platform.pathSeparator}$_manifestName')
            .readAsString(),
      );
      if (decoded is Map<String, dynamic>) {
        final usedAt = DateTime.tryParse(decoded['usedAt'] as String? ?? '');
        if (usedAt != null) return usedAt;
      }
    } catch (_) {}
    return _lastTouched(dir);
  }

  /// 在途下载已占用/即将占用的字节数。
  int _inflightTotal() {
    var total = 0;
    for (final value in _inflightSizes.values) {
      total += value;
    }
    return total;
  }

  /// 一本书（文件夹）的缓存占用（字节）。
  Future<int> folderSize(String folderPath) async {
    final base = _base;
    if (base == null) return 0;
    return _dirSize(_folderDirOf(folderPath));
  }

  /// 一本书的每集缓存记录（清单驱动，按文件名排序）。缓存管理弹层用。
  Future<List<({String name, int size, String? at})>> cachedRecordsFor(
    String folderPath,
  ) async {
    final base = _base;
    if (base == null) return const [];
    final manifest = await _loadManifest(_folderDirOf(folderPath), folderPath);
    final files = manifest['files'];
    if (files is! Map<String, dynamic>) return const [];
    final records = <({String name, int size, String? at})>[];
    for (final e in files.entries) {
      final meta = e.value;
      if (meta is! Map<String, dynamic>) continue;
      records.add((
        name: (meta['name'] as String?) ?? e.key,
        size: meta['size'] is int ? meta['size'] as int : 0,
        at: meta['at'] as String?,
      ));
    }
    records.sort((a, b) => name_sort.compareNames(a.name, b.name));
    return records;
  }

  /// 清单里的每一集还原成可装载队列的 [BaiduEntry]（只保留文件确实在盘上、
  /// 大小与清单一致的集，按文件名排序，与 [cachedRecordsFor] 同序）。
  ///
  /// 缓存管理弹层用它展开逐集点播；[BaiduStreamAudioSource.request] 会优先
  /// 按 fsId 命中本地文件，所以这些条目断网也能直接播。
  Future<List<BaiduEntry>> cachedEntriesFor(String folderPath) async {
    final base = _base;
    if (base == null || folderPath.isEmpty) return const <BaiduEntry>[];
    final dir = _folderDirOf(folderPath);
    final manifest = await _loadManifest(dir, folderPath);
    final files = manifest['files'];
    if (files is! Map<String, dynamic>) return const <BaiduEntry>[];
    final out = <BaiduEntry>[];
    for (final e in files.entries) {
      final meta = e.value;
      if (meta is! Map<String, dynamic>) continue;
      final fsId = meta['fs_id'];
      final size = meta['size'];
      final name = (meta['name'] as String?) ?? e.key;
      if (fsId is! int ||
          fsId <= 0 ||
          size is! int ||
          size <= 0 ||
          name.isEmpty) {
        continue;
      }
      final file = File('${dir.path}${Platform.pathSeparator}${e.key}');
      if (!await file.exists() || await file.length() != size) continue;
      final savedPath = meta['path'];
      final path = savedPath is String && savedPath.startsWith('/')
          ? savedPath
          : _joinNetdiskPath(folderPath, name);
      if (!BaiduAudioFilter.isAudio(path)) continue;
      out.add(
        BaiduEntry(
          fsId: fsId,
          path: path,
          name: name,
          isDirectory: false,
          size: size,
          md5: meta['md5'] as String?,
        ),
      );
    }
    // 与在线目录 BaiduPanApi.list 同口径自然排序（第2集在第10集之前），
    // 离线缓存页/离线回退队列不能和在线队列顺序漂移。
    out.sort((a, b) => name_sort.compareNames(a.name, b.name));
    return out;
  }

  static String _joinNetdiskPath(String folderPath, String name) =>
      folderPath.endsWith('/') ? '$folderPath$name' : '$folderPath/$name';

  /// 已有本地缓存的网盘目录（按路径排序），供统一缓存窗口列出网盘分区。
  /// 清单里的 `dir` 字段是权威目录路径，不受目录短名截断/同名折叠影响。
  Future<List<String>> cachedFolders() async {
    final base = _base;
    if (base == null || !await base.exists()) return const <String>[];
    final out = <String>[];
    await for (final e in base.list(followLinks: false)) {
      if (e is! Directory) continue;
      // 直接读清单，不给残留/临时目录凭空造空清单缓存。
      Map<String, dynamic>? manifest;
      try {
        final decoded = jsonDecode(
          await File('${e.path}${Platform.pathSeparator}$_manifestName')
              .readAsString(),
        );
        if (decoded is Map<String, dynamic>) manifest = decoded;
      } catch (_) {}
      final dir = manifest?['dir'];
      if (dir is String &&
          dir.isNotEmpty &&
          !out.contains(dir) &&
          (await cachedEntriesFor(dir)).isNotEmpty) {
        out.add(dir);
      }
    }
    out.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return out;
  }

  /// 缓存页一次扫盘同时拿到总占用 / 有效缓存 / 目录列表：旧版分别调用
  /// totalSize/validCacheSize/cachedFolders 会把目录与清单重复遍历 3 遍以上。
  Future<({int totalBytes, int validBytes, List<String> folders})>
  cacheOverview() async {
    final base = _base;
    if (base == null || !await base.exists()) {
      return (totalBytes: 0, validBytes: 0, folders: const <String>[]);
    }
    var total = 0;
    var valid = 0;
    final folders = <String>{};
    try {
      await for (final entity in base.list(followLinks: false)) {
        if (entity is! Directory) {
          if (entity is File) {
            try {
              total += await entity.length();
            } catch (_) {}
          }
          continue;
        }
        // 一次递归列目录：既算整目录占用，也记录文件真实长度供清单校验，
        // 避免对每个已缓存集再做一次 exists()+length() 系统调用。
        final lengths = <String, int>{};
        try {
          await for (final f in entity.list(
            recursive: true,
            followLinks: false,
          )) {
            if (f is! File) continue;
            final rel = f.path.substring(entity.path.length + 1);
            if (rel == _manifestName) continue;
            int len;
            try {
              len = await f.length();
            } catch (_) {
              continue;
            }
            total += len;
            lengths[rel] = len;
          }
        } catch (_) {}
        Map<String, dynamic>? manifest;
        try {
          final decoded = jsonDecode(
            await File('${entity.path}${Platform.pathSeparator}$_manifestName')
                .readAsString(),
          );
          if (decoded is Map<String, dynamic>) manifest = decoded;
        } catch (_) {}
        final dir = manifest?['dir'];
        final files = manifest?['files'];
        if (dir is! String || dir.isEmpty || files is! Map<String, dynamic>) {
          continue;
        }
        var hasValidAudio = false;
        for (final e in files.entries) {
          final meta = e.value;
          if (meta is! Map<String, dynamic>) continue;
          final fsId = meta['fs_id'];
          final size = meta['size'];
          final name = meta['name'];
          if (fsId is! int ||
              fsId <= 0 ||
              size is! int ||
              size <= 0 ||
              name is! String ||
              name.isEmpty) {
            continue;
          }
          if (lengths[e.key] != size) continue;
          final savedPath = meta['path'];
          final path = savedPath is String && savedPath.startsWith('/')
              ? savedPath
              : _joinNetdiskPath(dir, name);
          if (!BaiduAudioFilter.isAudio(path)) continue;
          valid += size;
          hasValidAudio = true;
        }
        if (hasValidAudio) folders.add(dir);
      }
    } catch (_) {}
    final list = folders.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return (totalBytes: total, validBytes: valid, folders: list);
  }

  /// 全部网盘缓存占用（字节，含 .part/.tmp/孤儿）。
  Future<int> totalSize() async {
    final base = _base;
    if (base == null) return 0;
    return _dirSize(base);
  }

  /// 有效缓存占用（字节）：只算清单里登记、文件确实在盘且长度一致的集，
  /// 排除 .part/.tmp/孤儿。统一缓存窗口用它展示「真正可离线点播」的容量。
  Future<int> validCacheSize() async {
    final base = _base;
    if (base == null || !await base.exists()) return 0;
    var total = 0;
    await for (final entity in base.list(followLinks: false)) {
      if (entity is! Directory) continue;
      Map<String, dynamic>? manifest;
      try {
        final decoded = jsonDecode(
          await File('${entity.path}${Platform.pathSeparator}$_manifestName')
              .readAsString(),
        );
        if (decoded is Map<String, dynamic>) manifest = decoded;
      } catch (_) {}
      final files = manifest?['files'];
      if (files is! Map<String, dynamic>) continue;
      for (final e in files.entries) {
        final meta = e.value;
        if (meta is! Map<String, dynamic>) continue;
        final size = meta['size'];
        if (size is! int || size <= 0) continue;
        try {
          final file = File('${entity.path}${Platform.pathSeparator}${e.key}');
          if (await file.exists() && await file.length() == size) total += size;
        } catch (_) {}
      }
    }
    return total;
  }

  /// 残片/孤儿占用（字节）：totalSize - validCacheSize，下限 0。
  Future<int> fragmentSize() async {
    final all = await totalSize();
    final valid = await validCacheSize();
    return all > valid ? all - valid : 0;
  }

  /// 当前生效的百度缓存预算：
  /// - 用户没设书架缓存上限（0 = 不限）时 = [budgetBytes]（2GB）；
  /// - 设了上限后 = min(2GB, 上限 - 当前书架缓存占用)，让两套缓存合计有上界，
  ///   不再「互不知情地各存各的」。
  Future<int> effectiveBudgetBytes() async {
    final override = budgetOverrideForTesting;
    if (override != null) return override;
    final limitMb = WebDavPrefs.cacheLimitMb;
    if (limitMb <= 0) return budgetBytes;
    final shared = limitMb * 1024 * 1024;
    try {
      // 一次扫盘拿书架缓存总占用（音频+系统），不再分别扫两遍。
      final shelf = (await WebDavCacheManager.cacheBytesBreakdown()).total;
      final left = shared - shelf;
      if (left <= 0) return 0;
      return left < budgetBytes ? left : budgetBytes;
    } catch (_) {
      return budgetBytes;
    }
  }

  /// 清掉一本书的缓存。清的是正在播的书时同步停掉预取；正在被本地伺服的
  /// 文件在 Windows 上删不掉（句柄占用），跳过它们、其余照删。
  Future<int> clearFolder(String folderPath) async {
    final base = _base;
    if (base == null) return 0;
    final dir = _folderDirOf(folderPath);
    final freed = await _dirSize(dir);
    // 在途下载只指向 _folderPath（正在播的书），清它时 clearPlaylist 里
    // bump 代数就够了；清别的书不存在「在途下载指向被清目录」的竞态。
    if (_folderPath == folderPath) clearPlaylist();
    // 清目录时同步取消指向该目录的在途手动缓存（避免下载完把目录「复活」），
    // 但不动别的目录的手动任务。
    _cancelManualTasksOf(folderPath);
    await _withManifestLock(() async {
      _manifests.remove(dir.path);
      _fsIdIndex.remove(dir.path);
      _usedAtWritten.remove(dir.path);
      await _deleteDirBestEffort(dir);
    });
    _fire(BaiduCacheEvent(folderPath: folderPath, finished: true));
    return freed;
  }

  /// 清掉全部网盘缓存（不影响 WebDAV 缓存半根毫毛——目录树本来就分开）。
  /// 根目录的残留 .part/.tmp/孤儿也一并清掉，避免「已清空却仍显示占用」。
  Future<int> clearAll() async {
    final base = _base;
    if (base == null) return 0;
    final freed = await _dirSize(base);
    clearPlaylist();
    _manualEpoch++;
    // 清空期间新发起/在途的手动任务一律失效：只置 cancelled 不够，任务若已走到
    // rename 之后、准备提交清单，会在目录删完后把清单/目录「写回来」（清空后
    // 仍占空间、缓存复活）。
    _clearingAll = true;
    final tasks = List<_ManualTask>.of(_manualTasks);
    for (final task in tasks) {
      task.cleared = true;
      task.cancelNow();
    }
    try {
      // 等在途手动任务真正收尾（关连接、退出写盘/清单提交）再删目录。
      for (final task in tasks) {
        try {
          await task.settled.future.timeout(
            const Duration(seconds: 10),
            onTimeout: () {},
          );
        } catch (_) {}
      }
      // 清 map 与删目录必须和下载收尾的清单读-改-写走同一把串行锁：否则
      // 一个正持有锁的收尾任务会在 clearAll 之后重新落盘清单并重建目录。
      await _withManifestLock(() async {
        _manifests.clear();
        _fsIdIndex.clear();
        _usedAtWritten.clear();
        if (!await base.exists()) return;
        await for (final entity in base.list(followLinks: false)) {
          if (entity is Directory) {
            await _deleteDirBestEffort(entity);
          } else if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      });
    } finally {
      _clearingAll = false;
    }
    _fire(const BaiduCacheEvent(folderPath: '', finished: true));
    return freed;
  }

  /// 缓存文件名：原名 + fsId 短后缀。同名折叠（`:`/`\`/大小写不敏感盘）与
  /// 服务器同名换文件都天然错开；名字只内部用，用户看不到。
  /// 启动时清理崩溃残留：超过 24h 的 .part/.part.meta/.tmp 与根目录散文件、
  /// 超过 7 天且不在清单里的孤儿文件。只在 init 时跑一次，避免误删正在写的
  /// 残片；正常收尾的 .part 由下载自己清。
  Future<void> _cleanupOrphans() async {
    final base = _base;
    if (base == null || !await base.exists()) return;
    final now = DateTime.now();
    const partMaxAge = Duration(hours: 24);
    const orphanMaxAge = Duration(days: 7);
    try {
      await for (final e in base.list(followLinks: false)) {
        if (e is File) {
          try {
            if (now.difference((await e.stat()).modified) > partMaxAge) {
              await e.delete();
            }
          } catch (_) {}
          continue;
        }
        if (e is! Directory) continue;
        Map<String, dynamic>? manifest;
        try {
          final decoded = jsonDecode(
            await File(
              '${e.path}${Platform.pathSeparator}$BaiduCacheManager._manifestName',
            ).readAsString(),
          );
          if (decoded is Map<String, dynamic>) manifest = decoded;
        } catch (_) {}
        final files = manifest?['files'];
        final referenced = <String>{};
        if (files is Map<String, dynamic>) {
          for (final item in files.entries) {
            final meta = item.value;
            if (meta is Map &&
                (meta['size'] is int ? meta['size'] as int : 0) > 0) {
              referenced.add(item.key);
            }
          }
        }
        await for (final child in e.list(followLinks: false)) {
          if (child is! File) continue;
          final name = child.path.split(Platform.pathSeparator).last;
          final isFragment =
              name.endsWith('.part') ||
              name.endsWith('.part.meta') ||
              name.endsWith('.tmp') ||
              name.contains('.part.seg');
          try {
            final age = now.difference((await child.stat()).modified);
            if (isFragment) {
              if (age > partMaxAge) await child.delete();
            } else if (name != BaiduCacheManager._manifestName &&
                !referenced.contains(name) &&
                age > orphanMaxAge) {
              await child.delete();
            }
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static Future<void> _deleteDirBestEffort(Directory dir) async {
    if (!await dir.exists()) return;
    // 先删子项再删目录：有文件被占用时目录删不掉，但内容已清走、占用自然释放。
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        } else if (entity is Directory) {
          await _deleteDirBestEffort(entity);
        }
      }
      await dir.delete();
    } catch (_) {
      // 目录本身删不掉（里面有被占用的文件）：内容已尽力清了。
    }
  }

  /// 预算淘汰：串行化执行；超预算时按「最近在听时间」从旧到新整本删
  /// （跳过正在播的书、跳过正在手动缓存的目录——刚下完一集就被自己的预算
  /// 淘汰掉是灾难）。在途下载字节与 WebDAV 缓存占用一起计入预算，磁盘因此
  /// 有上界，不需要用户操心。
  Future<void> enforceBudget() => _withBudgetLock(() async {
    final base = _base;
    if (base == null) return;
    final budget = await effectiveBudgetBytes();
    final disk = await BaiduCacheManager._dirSize(base);
    var current = disk + _inflightTotal();
    if (current <= budget) return;
    final activeDirName = _folderPath.isEmpty
        ? ''
        : BaiduCacheManager.folderDirName(_folderPath);
    final manualDirNames = <String>{
      for (final task in _manualTasks)
        if (task.folderPath.isNotEmpty)
          BaiduCacheManager.folderDirName(task.folderPath),
    };
    final candidates = <(DateTime, Directory, int)>[];
    await for (final entity in base.list(followLinks: false)) {
      if (entity is! Directory) continue;
      // 不能用 entity.uri.pathSegments.last：目录 URI 带尾斜杠，last 恒为空，
      // 会把所有目录都当成「正在播的书」跳过（预算永远不淘汰）。
      final dirName = entity.path.split(Platform.pathSeparator).last;
      if (activeDirName.isNotEmpty && dirName == activeDirName) continue;
      if (manualDirNames.contains(dirName)) continue;
      try {
        candidates.add((
          await _lastUsedOf(entity),
          entity,
          await BaiduCacheManager._dirSize(entity),
        ));
      } catch (_) {
        continue;
      }
    }
    candidates.sort((a, b) => a.$1.compareTo(b.$1));
    var evicted = false;
    for (final (_, dir, size) in candidates) {
      if (current <= budget) break;
      final dirName = dir.path.split(Platform.pathSeparator).last;
      LogUtils.log('BAIDU', 'budget evict: $dirName ($size bytes)');
      await _withManifestLock(() async {
        _manifests.remove(dir.path);
        _fsIdIndex.remove(dir.path);
        _usedAtWritten.remove(dir.path);
        await _deleteDirBestEffort(dir);
      });
      current -= size;
      evicted = true;
    }
    // 预算淘汰删了整本缓存：通知缓存页/目录页刷新，不留下不存在的缓存条目。
    if (evicted) {
      BaiduCacheManager._fire(
        const BaiduCacheEvent(folderPath: '', finished: true),
      );
    }
  });

  static String cacheFileName(BaiduEntry entry) {
    final safe = entry.name.replaceAll(RegExp(r'[/\\:\x00]'), '_').trim();
    final stem = safe.isEmpty ? 'file' : safe;
    final fsTag = entry.fsId.toRadixString(36);
    final dot = stem.lastIndexOf('.');
    if (dot > 0 && dot < stem.length - 1) {
      return '${stem.substring(0, dot)}.$fsTag${stem.substring(dot)}';
    }
    return '$stem.$fsTag';
  }

  /// 残片版本 sidecar：续传前核对 fsId+size，服务器换过文件就作废残片
  /// （否则旧版本残片 + 新版本字节会拼出坏文件）。
  static String _partIdentity(BaiduEntry entry) =>
      '${entry.fsId}:${entry.size}';

  /// 删除大文件分块下载留下的段临时文件（`<name>.part.segN`）。
  ///
  /// 校验不过（大小或 md5 不符）时必须一起清掉：段文件里存的就是坏字节，
  /// 留着会被下次重试直接复用（段已满长度 → 不再请求网络），拼出同样的坏
  /// 文件，只能等孤儿清理（24h）才恢复。
  static Future<void> _deleteChunkSegments(File part) async {
    for (var i = 0; i < chunkedDownloadParts; i++) {
      final f = File('${part.path}.seg$i');
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  /// 下载一集到缓存。返回是否成功（含「已经有合格缓存」）。
  ///
  /// [manualTask] 非空表示手动缓存：目标目录与取消令牌都跟着任务走，与播放
  /// 队列 / 自动预取代数解耦（换书/换集不打断手动缓存）。
  Future<bool> _downloadOne(BaiduEntry entry, {_ManualTask? manualTask}) async {
    final base = _base;
    if (base == null) return false;
    if (entry.size <= 0) return false;
    // 已经被取消/清目录的任务：直接返回，别再去建目录（会「复活」空目录）。
    if (manualTask != null && !_manualAlive(manualTask)) return false;
    final folder = manualTask?.folderPath ?? _folderPath;
    // 清空后 pump 尾巴里进入的下载没有目标目录（_folderPath 已清）：
    // 不挡住的话 folderDirName('') 会造出伪 __root__ 目录。
    if (folder.isEmpty) return false;
    final dir = _folderDirOf(folder);
    final name = cacheFileName(entry);
    final key = '${dir.path}${Platform.pathSeparator}$name';
    // 同一目标已有下载在途（自动预取与手动缓存撞上同一集）：等它结束，
    // 绝不并发向同一个 .part 追加写——双写必然拼出坏文件。
    // 全局并发槽同样在占位前获取；拿槽期间若别人抢先占位则回到等待循环。
    while (true) {
      while (_inflightDownloads[key] != null) {
        final inflight = _inflightDownloads[key]!;
        // 不沿用对方的成功/失败语义。用 while 循环在每次 await 醒来后重新检查
        // 登记表：若醒来时另一等待者已抢先开下，继续等它，绝不两个一起写 .part。
        try {
          await inflight;
        } catch (_) {}
        if (manualTask != null && !_manualAlive(manualTask)) return false;
      }
      await _acquireDownloadSlot();
      if (_inflightDownloads[key] != null) {
        _releaseDownloadSlot();
        continue;
      }
      break;
    }
    // 从 while 退出到下面写入 _inflightDownloads[key] 之间没有任何 await，
    // 在同一事件循环微任务内原子占位。已有合格缓存由 _downloadEntry 自己跳过。
    final future = _downloadEntry(
      entry,
      folder: folder,
      dir: dir,
      name: name,
      task: manualTask,
    );
    _inflightDownloads[key] = future;
    _inflightSizes[key] = entry.size;
    try {
      return await future;
    } finally {
      _inflightSizes.remove(key);
      _releaseDownloadSlot();
      if (identical(_inflightDownloads[key], future)) {
        _inflightDownloads.remove(key);
      }
    }
  }

  /// [_downloadOne] 的实际下载体：目录/文件名为已解析值，[task] 非空即手动缓存。
  Future<bool> _downloadEntry(
    BaiduEntry entry, {
    required String folder,
    required Directory dir,
    required String name,
    _ManualTask? task,
  }) async {
    // 记住下载开始时的代数与目录：收尾前校验，期间清掉了就丢弃。
    final epoch = task?.epoch ?? _epoch;
    if (task != null && !_manualAlive(task)) return false;
    if (!await dir.exists()) await dir.create(recursive: true);
    final target = File('${dir.path}${Platform.pathSeparator}$name');
    final manifest = await _loadManifest(dir, folder);

    // 已有同 fsId+同大小的合格缓存：跳过。
    if (await _hasUsableCache(entry, dir, name, manifest)) return true;

    // 磁盘余量守卫：本集已由 _downloadOne 登记在 _inflightSizes，连同其它在途
    // 下载一起算，别让多个并发任务各自判断都「够用」而写满磁盘。
    final free = await StorageSpace.freeBytes();
    if (free != null && free < minFreeReserveBytes + _inflightTotal()) {
      lastFailure = BaiduCacheFailure.diskLow;
      LogUtils.logw('BAIDU', 'cache skip ${entry.name}: 磁盘余量不足');
      return false;
    }

    final part = File('${target.path}.part');
    final partMeta = File('${part.path}.meta');
    var offset = 0;
    if (await part.exists()) {
      var resumable = false;
      try {
        final saved = await partMeta.readAsString();
        final savedLength = await part.length();
        // savedLength == entry.size 表示上次下满但崩溃/中断在改名前：保留 offset，
        // 下方 while (offset < entry.size) 直接跳过下载进入 md5 校验与转正，不白重下。
        resumable = saved == _partIdentity(entry) && savedLength <= entry.size;
      } catch (_) {}
      if (!resumable) {
        try {
          await part.delete();
        } catch (_) {}
        try {
          await partMeta.delete();
        } catch (_) {}
      } else {
        offset = await part.length();
      }
    }

    var reResolves = 0;
    var requests = 0;
    var noProgress = 0;
    var transientFailures = 0;
    var cancelledMidway = false;
    var networkGated = false;
    // 整集复用同一条 dlink：只有 403/410 才重解析，防大文件分段下载把
    // 百度 API 打爆（60MB / 2MB 一段 = 30 次 API），与播放流源同口径。
    final dlinkKey = '${dir.path}|$name|${entry.fsId}';
    String? dlink = _activeDlinks[dlinkKey];
    http.Client? client;
    try {
      client = clientFactory();
      // 取消时直接关闭连接，不必等 60s 活性超时。
      if (task != null) task.activeClient = client;
      // 大文件从头下载走多连接分段并发（小文件/断点续传沿用原单流路径）。
      if (offset == 0 && entry.size >= chunkedDownloadMinBytes) {
        final chunked = await _downloadChunkedToPart(
          entry,
          part: part,
          partMeta: partMeta,
          dlinkKey: dlinkKey,
          initialDlink: dlink,
          task: task,
        );
        if (chunked == false) return false;
        if (chunked == true) offset = entry.size;
        // chunked == null：服务器忽略 Range 不支持分段，清掉段残片后回退下面单流。
      }
      while (offset < entry.size) {
        if (++requests > _maxDownloadRequests) {
          LogUtils.loge('BAIDU', 'cache ${entry.name} 请求次数超限, 本轮放弃');
          lastFailure = BaiduCacheFailure.network;
          return false;
        }
        final before = offset;
        dlink ??= await _resolveDlink(entry.fsId);
        _activeDlinks[dlinkKey] = dlink;
        http.StreamedResponse response;
        try {
          response = await BaiduHttp.sendWithRedirects(
            client,
            Uri.parse(dlink),
            range: offset > 0 ? 'bytes=$offset-' : null,
          );
        } on BaiduAuthRequired {
          rethrow;
        } catch (e) {
          // 取消时 activeClient 被强制 close 可能抛出非 SocketException 的异常：
          // 先判取消令牌，确保用户取消永远归为 cancelled 而不是 unknown/network。
          if (task != null && !_manualAlive(task)) {
            lastFailure = BaiduCacheFailure.cancelled;
            return false;
          }
          if (!_isTransientDownloadError(e)) rethrow;
          transientFailures++;
          if (transientFailures > downloadRetryDelays.length) rethrow;
          LogUtils.logw(
            'BAIDU',
            'cache ${entry.name} 连接异常(${e.runtimeType})，第 $transientFailures 次退避重试',
          );
          await _downloadBackoff(transientFailures);
          continue;
        }
        if (response.statusCode == 429 || response.statusCode >= 500) {
          // 限频/节点抖动：保留 .part 与 offset，退避后从原断点续传。
          await response.stream.drain<void>().catchError((_) {});
          if (task != null && !_manualAlive(task)) {
            lastFailure = BaiduCacheFailure.cancelled;
            return false;
          }
          transientFailures++;
          if (transientFailures > downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            LogUtils.loge(
              'BAIDU',
              'cache ${entry.name} HTTP ${response.statusCode} 退避重试后仍失败',
            );
            return false;
          }
          LogUtils.logw(
            'BAIDU',
            'cache ${entry.name} HTTP ${response.statusCode}，第 $transientFailures 次退避重试',
          );
          await _downloadBackoff(transientFailures);
          continue;
        }
        if (response.statusCode == 403 || response.statusCode == 410) {
          await response.stream.drain<void>().catchError((_) {});
          _activeDlinks.remove(dlinkKey);
          dlink = null;
          reResolves++;
          if (reResolves >= 2) throw BaiduApiError('dlink 反复失效: ${entry.name}');
          continue;
        }
        if (response.statusCode == 416) {
          // 残片起点越界（服务器文件变短/残片异常）：清掉残片从头重下一次。
          await response.stream.drain<void>().catchError((_) {});
          if (offset == 0) {
            throw BaiduApiError('cache GET 416 at offset 0: ${entry.name}');
          }
          LogUtils.logw(
            'BAIDU',
            'cache ${entry.name} 416 at offset=$offset, reset part',
          );
          offset = 0;
          try {
            if (await part.exists()) await part.delete();
            if (await partMeta.exists()) await partMeta.delete();
          } catch (_) {}
          continue;
        }
        if (response.statusCode != 200 && response.statusCode != 206) {
          await response.stream.drain<void>().catchError((_) {});
          throw BaiduApiError(
            'cache GET ${response.statusCode}: ${entry.name}',
          );
        }
        final respCt = (response.headers['content-type'] ?? '').toLowerCase();
        if (respCt.contains('text/html') ||
            respCt.contains('application/xhtml')) {
          // 公共 Wi-Fi 认证页：HTML 不能写进音频缓存。
          await response.stream.drain<void>().catchError((_) {});
          LogUtils.loge(
            'BAIDU',
            'cache ${entry.name} reject Content-Type $respCt',
          );
          lastFailure = BaiduCacheFailure.network;
          return false;
        }
        if (response.statusCode == 206) {
          // 206 必须自证起点/总长：错位的区间拼进去就是坏文件。
          final header = response.headers['content-range'];
          final match = header == null
              ? null
              : RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$')
                    .firstMatch(header.trim());
          final start = match == null
              ? -1
              : (int.tryParse(match.group(1)!) ?? -1);
          final totalText = match?.group(3);
          final total = totalText == null || totalText == '*'
              ? null
              : int.tryParse(totalText);
          if (start != offset || (total != null && total != entry.size)) {
            await response.stream.drain<void>().catchError((_) {});
            LogUtils.loge(
              'BAIDU',
              'cache ${entry.name} 206 区间不符(start=$start want=$offset total=$total size=${entry.size})',
            );
            offset = 0;
            try {
              if (await part.exists()) await part.delete();
              if (await partMeta.exists()) await partMeta.delete();
            } catch (_) {}
            continue;
          }
        } else {
          // 200 忽略 Range：残片作废，从头下。长度和目录对不上就别浪费磁盘。
          final declared = response.contentLength;
          if (declared != null && declared != entry.size) {
            await response.stream.drain<void>().catchError((_) {});
            LogUtils.loge(
              'BAIDU',
              'cache ${entry.name} 200 长度不符($declared/${entry.size})',
            );
            try {
              if (await part.exists()) await part.delete();
              if (await partMeta.exists()) await partMeta.delete();
            } catch (_) {}
            return false;
          }
          if (offset > 0) {
            offset = 0;
            try {
              if (await part.exists()) await part.delete();
            } catch (_) {}
          }
        }
        if (offset == 0) {
          await partMeta.writeAsString(_partIdentity(entry), flush: true);
        }
        final sink = part.openWrite(mode: FileMode.append);
        var streamFailed = false;
        try {
          // 活性超时：连接在但 60 秒不出一字节就断开重试（否则 pump 永久挂起）。
          final guarded = response.stream.timeout(
            const Duration(seconds: 60),
            onTimeout: (sink2) {
              sink2.addError(TimeoutException('下载停滞'));
              sink2.close();
            },
          );
          await for (final chunk in guarded) {
            // 取消/清目录后立刻停：大文件不能等下载完才在收尾处丢弃。
            // 残片保留，下次可以续传。
            if (task != null && !_manualAlive(task)) {
              cancelledMidway = true;
              break;
            }
            // 自动预取（非手动任务）：下载途中切到蜂窝/低电量立即停流，
            // 不能等整集下完才在收尾检查门控（那样流量已经花完了）。
            if (task == null && !WebDavNetwork.allowsAutoDownload()) {
              networkGated = true;
              break;
            }
            offset += chunk.length;
            sink.add(chunk);
          }
          await sink.flush();
        } catch (e) {
          if (task != null && !_manualAlive(task)) {
            lastFailure = BaiduCacheFailure.cancelled;
            streamFailed = false;
            cancelledMidway = true;
          } else if (!_isTransientDownloadError(e)) {
            rethrow;
          } else {
            streamFailed = true;
          }
        } finally {
          await sink.close();
        }
        if (streamFailed) {
          // 以磁盘实际落盘字节数重对齐 offset（IOSink 异常时内存 offset 可能
          // 超前于已写入字节），下一轮按真实残片长度发 Range 续传。
          try {
            offset = await part.length();
          } catch (_) {}
          if (task != null && !_manualAlive(task)) {
            lastFailure = BaiduCacheFailure.cancelled;
            LogUtils.log(
              'BAIDU',
              'cache ${entry.name} cancelled during stream',
            );
            return false;
          }
          if (task == null && !WebDavNetwork.allowsAutoDownload()) {
            lastFailure = BaiduCacheFailure.network;
            LogUtils.log(
              'BAIDU',
              'cache ${entry.name} stream cut after network loss, keep .part',
            );
            return false;
          }
          transientFailures++;
          if (transientFailures > downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            LogUtils.loge('BAIDU', 'cache ${entry.name} 断流退避重试后仍失败');
            return false;
          }
          LogUtils.logw(
            'BAIDU',
            'cache ${entry.name} 断流，第 $transientFailures 次退避续传（offset=$offset）',
          );
          await _downloadBackoff(transientFailures);
          continue;
        }
        if (networkGated) {
          lastFailure = BaiduCacheFailure.network;
          LogUtils.log(
            'BAIDU',
            'cache ${entry.name} network gated mid-download, keep .part',
          );
          return false;
        }
        if (cancelledMidway) {
          lastFailure = BaiduCacheFailure.cancelled;
          LogUtils.log('BAIDU', 'cache ${entry.name} cancelled');
          return false;
        }
        if (offset == before) {
          noProgress++;
          if (noProgress >= _maxNoProgressRequests) {
            lastFailure = BaiduCacheFailure.network;
            LogUtils.loge('BAIDU', 'cache ${entry.name} 连续无进展, 本轮放弃');
            return false;
          }
          // 空区间/零字节响应别立刻热循环打服务器，先小退避再试。
          await _downloadBackoff(noProgress);
        } else {
          noProgress = 0;
          transientFailures = 0;
        }
      }
    } catch (e) {
      lastFailure = e is BaiduAuthRequired
          ? BaiduCacheFailure.authExpired
          : (e is SocketException ||
                    e is TimeoutException ||
                    e is http.ClientException
                ? BaiduCacheFailure.network
                : BaiduCacheFailure.unknown);
      final detail = e is BaiduApiError ? e.message : '${e.runtimeType}';
      LogUtils.loge('BAIDU', 'cache download ${entry.name} failed: $detail');
      return false;
    } finally {
      _activeDlinks.remove(dlinkKey);
      if (task != null) {
        task.activeClient = null;
        task.extraActiveClients.clear();
      }
      client?.close();
    }

    if (!await part.exists() || await part.length() != entry.size) {
      lastFailure = BaiduCacheFailure.unknown;
      LogUtils.loge('BAIDU', 'cache ${entry.name} 大小不符');
      // 大小都不对：这份残片（含分块段文件）一律丢弃。留着会让下次重试把同样
      // 的坏字节再拼一遍，永远过不了校验。
      try {
        if (await part.exists()) await part.delete();
        await partMeta.delete();
      } catch (_) {}
      await BaiduCacheManager._deleteChunkSegments(part);
      return false;
    }
    // md5 完整性（百度自带，不花钱）：对不上就别让播放器播坏文件。
    final expectedMd5 = entry.md5;
    if (expectedMd5 != null && expectedMd5.isNotEmpty) {
      final digest = await md5Of(part);
      if (digest != expectedMd5.toLowerCase()) {
        lastFailure = BaiduCacheFailure.checksum;
        LogUtils.loge('BAIDU', 'cache ${entry.name} md5 不符, 丢弃');
        try {
          await part.delete();
          await partMeta.delete();
        } catch (_) {}
        // 分块下载的段文件同样要清：它们就是坏字节的来源，不清的话下次重试
        // 会直接复用满长度的段文件，拼出同样的坏文件，md5 永远不过。
        await BaiduCacheManager._deleteChunkSegments(part);
        return false;
      }
    }
    // 收尾前校验代数与目录：期间清掉了这本书（clearPlaylist/clearFolder
    // 会 bump 代数）就丢弃残片——否则在途下载会把刚删掉的目录「复活」。
    // 手动缓存看自己的任务令牌，换书/换集不打断，只有清目录/取消才丢弃。
    if (task != null
        ? !_manualAlive(task)
        : (epoch != _epoch || folder != _folderPath)) {
      if (task == null) {
        // 自动预取：换书/清队列后这份残片属于旧窗口，作废。
        try {
          await part.delete();
          await partMeta.delete();
        } catch (_) {}
      }
      // 手动取消保留 .part：与数据块中途取消一致，下次可续传
      // （目录被清掉时文件本来就不在了）。
      return false;
    }
    try {
      await part.rename(target.path);
    } on FileSystemException {
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
    }
    // 转正后立刻删 sidecar：Windows 上 rename 后立刻 delete 偶发
    // 「另一进程正在使用」，重试一次（等一个事件循环）通常就好。
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await partMeta.delete();
        break;
      } catch (_) {
        if (attempt == 0) await Future<void>.delayed(Duration.zero);
      }
    }
    // 清单读-改-写全程在串行锁内，落盘前重读最新清单：杜绝 setPlaylist 与
    // 多个下载收尾各自基于旧快照落盘互相覆盖（丢已下好的集）。
    var committed = false;
    await _withManifestLock(() async {
      final live = await _loadManifest(dir, folder, refreshFromDisk: true);
      if (live['dir'] != folder) {
        // 哈希碰撞/串目录：绝不把这一集写进别人的清单。
        lastFailure = BaiduCacheFailure.hashCollision;
        LogUtils.loge(
          'BAIDU',
          'cache $name refused: manifest owner=${live['dir']}',
        );
        try {
          await target.delete();
        } catch (_) {}
        return;
      }
      final files = live['files'] is Map<String, dynamic>
          ? live['files'] as Map<String, dynamic>
          : <String, dynamic>{};
      // 服务器同名换文件（fsId 变了）→ 旧缓存文件已无引用，顺手删掉，
      // 否则活动目录里的旧版本会一直占空间（预算淘汰会跳过正在播的书）。
      final replacedNames = <String>[];
      for (final item in files.entries) {
        final oldMeta = item.value;
        if (oldMeta is Map &&
            oldMeta['name'] == entry.name &&
            oldMeta['fs_id'] != entry.fsId) {
          replacedNames.add(item.key);
        }
      }
      for (final oldName in replacedNames) {
        files.remove(oldName);
        try {
          await File('${dir.path}${Platform.pathSeparator}$oldName').delete();
        } catch (_) {}
      }
      final now = DateTime.now().toIso8601String();
      files[name] = <String, dynamic>{
        'fs_id': entry.fsId,
        'name': entry.name,
        // 还原可点播条目时保留网盘全路径；旧清单没这个字段，按目录+文件名兜底。
        'path': entry.path,
        'size': entry.size,
        if (entry.md5 != null) 'md5': entry.md5,
        'at': now,
      };
      live['files'] = files;
      live['usedAt'] = now;
      // 收尾窗口竞态：rename/清单落盘之间 clearFolder 可能挤进来删目录，
      // 落盘前再核对一次代数/令牌，变了就只摘这一集，不回写整份清单。
      if (task != null ? !_manualAlive(task) : epoch != _epoch) {
        try {
          await target.delete();
        } catch (_) {}
        if (task != null && task.cleared) {
          await _wipeManifestLocked(dir);
        } else {
          files.remove(name);
          if (files.isEmpty) {
            await _wipeManifestLocked(dir);
          } else {
            await _writeManifestLocked(dir, live);
          }
        }
        return;
      }
      final wroteManifest = await _writeManifestLocked(dir, live);
      if (wroteManifest) {
        _usedAtWritten[dir.path] = DateTime.now();
        committed = true;
      } else {
        // 清单没落盘不能报告缓存成功：删掉已转正文件，避免留下无法识别的孤儿缓存。
        try {
          await target.delete();
        } catch (_) {}
      }
    });
    if (!committed) return false;
    LogUtils.log(
      'BAIDU',
      'cache ok: ${entry.name} (${(entry.size / 1024 / 1024).toStringAsFixed(1)}MB)',
    );
    // 单集落盘成功立刻广播：缓存页/目录页无需手动下拉即可看到新缓存。
    _fire(BaiduCacheEvent(folderPath: folder, filePath: entry.path));
    // 顺手做预算淘汰（fire-and-forget）：串行锁保证并发收尾不会重复扫描/重复删。
    unawaited(enforceBudget().catchError((Object _) {}));
    return true;
  }

  Future<String> _resolveDlink(int fsId) async {
    // tokenProvider 每次被调都要重新取有效 token：API 层收到 111/401 会先
    // 忘掉 access_token 再重试，这里若把首次 token 固定进闭包，重试必然还是
    // 旧 token，缓存下载会直接失败（播放流源已用同样写法）。
    final api = BaiduPanApi(
      tokenProvider: () async {
        final token = await BaiduStore.validAccessToken();
        if (token == null) throw const BaiduAuthRequired();
        return token;
      },
    );
    try {
      return await api.downloadLink(fsId);
    } on BaiduAuthRequired {
      // 授权过期要通知播放侧统一入口，让 UI 显示「需重新登录」而不是笼统
      // 「缓存失败」，并在重新授权后恢复播放。
      BaiduStore.noteAuthRequired();
      rethrow;
    }
  }

  /// 清单里记着这集、fsId/大小对得上、文件也确实在盘上且长度一致。
  static Future<bool> _hasUsableCache(
    BaiduEntry entry,
    Directory dir,
    String name,
    Map<String, dynamic> manifest,
  ) async {
    final meta = _metaOf(manifest, name);
    if (meta == null) return false;
    if (meta['fs_id'] != entry.fsId) return false;
    if ((meta['size'] is int ? meta['size'] as int : -1) != entry.size) {
      return false;
    }
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    if (!await file.exists() || await file.length() != entry.size) return false;
    final expectedMd5 = entry.md5;
    if (expectedMd5 != null && expectedMd5.isNotEmpty) {
      try {
        final digest = await md5Of(file);
        if (digest != expectedMd5.toLowerCase()) return false;
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static Map<String, dynamic>? _metaOf(
    Map<String, dynamic> manifest,
    String name,
  ) {
    final files = manifest['files'];
    if (files is Map<String, dynamic>) {
      final meta = files[name];
      if (meta is Map<String, dynamic>) return meta;
    }
    return null;
  }

  static Future<String> md5Of(File file) {
    // 大文件 MD5 放到独立 isolate：摘要计算与文件读取事件不再占 UI isolate，
    // 整目录缓存完成时不会掉帧；仍按流读取，不整文件进内存。
    final path = file.path;
    return Isolate.run(
      () async => (await md5.bind(File(path).openRead()).last).toString(),
    );
  }

  static String md5OfBytes(List<int> bytes) => md5.convert(bytes).toString();

  /// 停掉换集监听（App 生命周期内通常不用；测试/热重载收尾用）。
  Future<void> dispose() async {
    await _indexSub?.cancel();
    _indexSub = null;
    _initFuture = null;
    _removeNetworkListener();
    cancelManualCache();
    _manifests.clear();
    _fsIdIndex.clear();
    _usedAtWritten.clear();
    clearPlaylist();
    _manualEpoch++;
  }

  void _removeNetworkListener() {
    final listener = _networkListener;
    if (listener != null) {
      WebDavNetwork.status.removeListener(listener);
      _networkListener = null;
    }
    final lifecycle = _lifecycleListener;
    if (lifecycle != null) {
      AppLifecycle.notifier.removeListener(lifecycle);
      _lifecycleListener = null;
    }
  }

  /// 单测复位。
  @visibleForTesting
  void resetForTesting() {
    clearPlaylist();
    _initFuture = null;
    _removeNetworkListener();
    _manifests.clear();
    _fsIdIndex.clear();
    _usedAtWritten.clear();
    _failures.clear();
    _pending.clear();
    _downloading.clear();
    _pumping = false;
    _manualEpoch++;
    for (final task in _manualTasks) {
      task.cancelNow();
      if (!task.settled.isCompleted) task.settled.complete();
    }
    _manualTasks.clear();
    _inflightDownloads.clear();
    _inflightSizes.clear();
    _activeDlinks.clear();
    _activeDownloads = 0;
    for (final waiter in _downloadWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _downloadWaiters.clear();
    lastFailure = BaiduCacheFailure.none;
    unawaited(_clearAllManualTasks());
    budgetOverrideForTesting = null;
    downloadDelayForTesting = null;
    clientFactory = http.Client.new;
    chunkedDownloadMinBytes = 8 * 1024 * 1024;
  }

  /// 门控当前是否拦截自动缓存（仅 Wi-Fi+蜂窝 / 低电量 / 离线）。缓存弹层
  /// 据此提示「为什么没有缓存记录」——蜂窝下播放能正常流播（播放不受门控），
  /// 预取却全部让路，用户侧表现为「有播放、零缓存」且无任何提示。
  bool get gateBlockedNow => !WebDavNetwork.allowsAutoDownload();

  /// 单测：只建目录不挂播放器（AudioPlayer 在纯 dart 测试里起不来）。
  @visibleForTesting
  Future<void> debugInitForTesting(String root) async {
    _base = Directory(root);
    if (!await _base!.exists()) await _base!.create(recursive: true);
    _ensureNetworkListener();
  }

  /// 单测等待下载全部收尾（pump 空闲）：测试要在测量/清理前调用，
  /// 否则后台还在写盘，断言和 stat 都是竞态。
  @visibleForTesting
  Future<void> debugWaitIdle({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!_pumping &&
          _pending.isEmpty &&
          _downloading.isEmpty &&
          _inflightSizes.isEmpty &&
          _activeDownloads == 0) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// 窗口推进可见性（日志/测试）。
  int get currentIndex => _currentIndex;

  /// 当前待取窗口（测试）。
  List<int> pendingSnapshot() => List.of(_pending);
}

/// 一次手动缓存任务（整目录或单集）：[epoch] 是创建时的全局代数，
/// [cancelled] 由「清掉这个目录」或「取消全部」置位。任务之间互不打断。
class _ManualTask {
  _ManualTask(this.id, this.epoch, this.folderPath);

  final int id;
  final int epoch;
  final String folderPath;
  bool cancelled = false;

  /// 由 clearFolder 置位：这个目录已被用户清掉，收尾时连清单都不能回写。
  bool cleared = false;

  /// 当前在途 HTTP 客户端：取消时立即 close，不必等 60s 活性超时。
  http.Client? activeClient;

  /// 多连接分块下载时的其余分段客户端：取消时一并 close。
  final List<http.Client> extraActiveClients = <http.Client>[];

  /// 任务真正收尾（_endManualTask）时完成：clearAll 靠它等在途任务退出写盘/
  /// 清单提交后再删目录，避免删完又被任务写回来。
  final Completer<void> settled = Completer<void>();

  void cancelNow() {
    cancelled = true;
    activeClient?.close();
    for (final client in extraActiveClients) {
      try {
        client.close();
      } catch (_) {}
    }
  }
}

/// 单集缓存失败原因（供 UI 给出可操作提示，而不是一律「缓存失败」）。
enum BaiduCacheFailure {
  none,
  diskLow,
  authExpired,
  network,
  checksum,
  hashCollision,
  cancelled,
  unknown,
}
