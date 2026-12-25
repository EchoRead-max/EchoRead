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
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_network.dart';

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

  /// 预取窗口：当前集之后 3 集。
  static const int windowCount = 3;

  /// 磁盘保底余量（与 WebDAV 缓存同口径 200MB）：低于它就不再预取。
  static const int minFreeReserveBytes = 200 * 1024 * 1024;

  /// 同一集连续失败两次就跳过（本会话内），窗口推进时自然换目标。
  static const int maxAttemptsPerFile = 2;

  /// 单集下载的请求保险丝：服务器反复返回截断/空区间时不能无限循环。
  static const int _maxDownloadRequests = 20;
  static const int _maxNoProgressRequests = 3;

  static const String _manifestName = 'manifest.json';

  /// 测试注入：缓存根目录。
  @visibleForTesting
  static String? rootOverride;

  Directory? _base;
  StreamSubscription<int?>? _indexSub;
  VoidCallback? _networkListener;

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
  final Map<String, Map<String, dynamic>> _manifests = <String, Map<String, dynamic>>{};

  Directory? get baseDir => _base;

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
  }

  void _ensureNetworkListener() {
    if (_networkListener != null) return;
    _networkListener = _onNetworkChanged;
    WebDavNetwork.status.addListener(_networkListener!);
  }

  /// 「仅 Wi-Fi + 蜂窝时让路、回 Wi-Fi 再冲」不能只停留在注释：
  /// 播放器可能一集播很久，期间没有换集事件，必须由网络变化触发一次。
  void _onNetworkChanged() {
    if (!WebDavNetwork.allowsAutoDownload()) return;
    // 网络恢复（或回到允许下载的 Wi-Fi）：清掉此前的失败计数，并把窗口里
    // 曾因失败超限被移出 _pending 的集重新补回，避免本会话永久漏缓存。
    _failures.clear();
    if (_pending.isEmpty) {
      if (_entries.isEmpty || _currentIndex < 0 || _currentIndex >= _entries.length || _folderPath.isEmpty) {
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
  }

  bool _manualAlive(_ManualTask task) => !task.cancelled && task.epoch == _manualEpoch;

  void _cancelManualTasksOf(String folderPath) {
    for (final task in _manualTasks) {
      if (task.folderPath == folderPath) {
        task.cancelled = true;
        // 目录正被清掉：收尾时绝不能把清单再写回去「复活」它。
        task.cleared = true;
      }
    }
  }

  /// 取消指定目录的在途手动缓存，不影响别的目录（页面「取消」按钮用）。
  void cancelManualCacheOf(String folderPath) => _cancelManualTasksOf(folderPath);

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
  }

  /// 手动缓存指定目录的音频（与自动预取不同：不受「仅 Wi-Fi」等自动下载
  /// 门控限制，用户主动发起就照做；只受磁盘余量保护）。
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
    if (_base == null || folderPath.isEmpty) return (done: 0, total: 0, failed: 0);
    final audios = entries
        .where((e) => !e.isDirectory && e.size > 0 && BaiduAudioFilter.isAudio(e.path))
        .toList();
    // 每批任务各领一个令牌：不能递增全局代数，否则会把另一个目录/单集的
    // 手动缓存一起打断。
    final task = _newManualTask(folderPath);
    var done = 0;
    var failed = 0;
    try {
      for (final entry in audios) {
        if (!_manualAlive(task)) break;
        if (shouldCancel?.call() ?? false) break;
        final ok = await _downloadOne(entry, manualTask: task);
        // 下载途中被取消：这一集不算失败，也不再回调进度（进度条停在原处）。
        if (!_manualAlive(task) || (shouldCancel?.call() ?? false)) break;
        if (ok) {
          done++;
        } else {
          failed++;
        }
        onProgress?.call(done + failed, audios.length);
      }
    } finally {
      _endManualTask(task);
    }
    return (done: done, total: audios.length, failed: failed);
  }

  /// 手动缓存单集（列表里的下载按钮）。
  Future<bool> cacheOne(String folderPath, BaiduEntry entry) async {
    final task = _newManualTask(folderPath);
    try {
      return await _downloadOne(entry, manualTask: task);
    } finally {
      _endManualTask(task);
    }
  }

  void _advanceWindow(int index) {
    if (_entries.isEmpty || index < 0 || index >= _entries.length) return;
    _currentIndex = index;
    _pending.clear();
    // 当前集也进缓存窗口（排最前）：「有播放就该有当前集的缓存记录」——
    // 只预取后续 3 集的话，正在听/听过的这一集永远没有缓存，用户在缓存
    // 弹层里看不到任何与播放对应的记录。已缓存的集 _downloadOne 会跳过。
    _pending.add(index);
    for (var i = 1; i <= windowCount; i++) {
      final target = index + i;
      if (target >= _entries.length) break;
      _pending.add(target);
    }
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
        if (entry.size <= 0 || (_failures[entry.fsId] ?? 0) >= maxAttemptsPerFile) {
          // 0 字节是服务器侧坏条目：跳过且不计失败（重试也不会好）。
          _pending.removeAt(0);
          continue;
        }
        // 播放优先：播放器起播/缓冲时缓存先让路（与 WebDAV 共用一条闸门）。
        // 等待期间窗口可能被换血/清空：只在队首没变时继续这一条。
        await PlaybackIoGate.waitUntilIdle(
          shouldAbort: () => !WebDavNetwork.allowsAutoDownload() || _pending.isEmpty,
        );
        if (!WebDavNetwork.allowsAutoDownload()) return;
        if (_pending.isEmpty) break;
        if (_pending.first != index) continue;
        if (index >= _entries.length) continue;
        // 等待期间可能换了书/换了清单但下标仍为 0：必须重新核对条目身份，
        // 否则会拿着旧书的 entry 往新书的目录里下。
        final current = _entries[index];
        if (current.fsId != entry.fsId || current.path != entry.path || current.size != entry.size) {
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
        // 下载挂起期间窗口可能已换血/清空：只移除「确实还是队首」的那条，
        // 否则会错删新窗口的首项（它从没被下过）或对空列表越界。
        if (_pending.isNotEmpty && _pending.first == index) {
          _pending.removeAt(0);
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
    final trimmed = safe.length > 24 ? safe.substring(0, 24) : safe;
    return '${WebDavApi.djb2Hex(folderPath)}_$trimmed';
  }

  Directory _folderDirOf(String folderPath) => Directory(
      '${_base!.path}${Platform.pathSeparator}${folderDirName(folderPath)}');

  Future<Map<String, dynamic>> _loadManifest(Directory dir, String folderPath) async {
    final cached = _manifests[dir.path];
    if (cached != null) return cached;
    try {
      final raw = await File('${dir.path}${Platform.pathSeparator}$_manifestName').readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        _manifests[dir.path] = decoded;
        return decoded;
      }
    } catch (_) {}
    // 目录元数据必须用「这份清单属于哪个目录」：手动缓存别的书时 _folderPath
    // 还停在正在播的书上，写进去会串目录（甚至空串）。
    final empty = <String, dynamic>{'v': 1, 'dir': folderPath, 'files': <String, dynamic>{}};
    _manifests[dir.path] = empty;
    return empty;
  }

  Future<void> _writeManifest(Directory dir, Map<String, dynamic> manifest) async {
    try {
      final target = File('${dir.path}${Platform.pathSeparator}$_manifestName');
      // tmp 唯一名：预取下载与清单登记可能并发，固定名会互相截断。
      final tmp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      await tmp.writeAsString(jsonEncode(manifest), flush: true);
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
      _manifests[dir.path] = manifest;
    } catch (e) {
      LogUtils.loge('BAIDU', 'cache manifest write failed: $e');
    }
  }

  /// 摘掉某一集的记录并落盘：清单因此变空就删掉文件并尝试删目录（避免留下
  /// 被「复活」出来的空目录）。只动这一集，不碰同目录其它集的元数据。
  ///
  /// 目录/清单已被 clearFolder 清掉时什么都不写——回写会把刚删掉的书复活。
  Future<void> _dropManifestEntry(
      Directory dir, String name, Map<String, dynamic> manifest) async {
    if (!await dir.exists()) {
      _manifests.remove(dir.path);
      return;
    }
    final target = File('${dir.path}${Platform.pathSeparator}$_manifestName');
    if (!await target.exists()) {
      _manifests.remove(dir.path);
      return;
    }
    final files = manifest['files'];
    if (files is Map<String, dynamic>) {
      files.remove(name);
      if (files.isNotEmpty) {
        await _writeManifest(dir, manifest);
        return;
      }
    }
    await _wipeManifest(dir);
  }

  /// 清掉整份清单并尽量删掉目录（只在目录确已不该存在时用）。
  Future<void> _wipeManifest(Directory dir) async {
    _manifests.remove(dir.path);
    try {
      await File('${dir.path}${Platform.pathSeparator}$_manifestName').delete();
    } catch (_) {}
    try {
      if (await dir.exists()) await dir.delete();
    } catch (_) {}
  }

  /// 这些条目里已有合格本地缓存的部分（保持原顺序）。离线冷启建临时队列用：
  /// 只把真能播的集放进播放器，没缓存的一律不进（否则整条队列请求都会失败）。
  Future<List<BaiduEntry>> cachedSubsetOf(String folderPath, List<BaiduEntry> entries) async {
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
      final manifest = await _loadManifest(dir, folderPath);
      final files = manifest['files'];
      if (files is! Map<String, dynamic>) return null;
      for (final e in files.entries) {
        final meta = e.value;
        if (meta is! Map<String, dynamic>) continue;
        if (meta['fs_id'] != fsId) continue;
        final file = File('${dir.path}${Platform.pathSeparator}${e.key}');
        if (!await file.exists()) return null;
        final size = meta['size'];
        if (size is int && size > 0 && await file.length() != size) return null;
        return file;
      }
      return null;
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
    LogUtils.log('BAIDU', 'cache schema $stored -> $cacheSchemaVersion, clearing');
    await clearAll();
    await prefs.setInt(_schemaKey, cacheSchemaVersion);
  }

  static Future<int> _dirSize(Directory dir) async {
    try {
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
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

  /// 目录里最新一个文件的修改时间：比目录 mtime 更贴近「这本书最近用过」，
  /// 也不受目录本身被 stat/清理等操作碰到的干扰。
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

  /// 一本书（文件夹）的缓存占用（字节）。
  Future<int> folderSize(String folderPath) async {
    final base = _base;
    if (base == null) return 0;
    return _dirSize(_folderDirOf(folderPath));
  }

  /// 一本书的每集缓存记录（清单驱动，按文件名排序）。缓存管理弹层用。
  Future<List<({String name, int size, String? at})>> cachedRecordsFor(
      String folderPath) async {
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
    records.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return records;
  }

  /// 全部网盘缓存占用（字节）。
  Future<int> totalSize() async {
    final base = _base;
    if (base == null) return 0;
    return _dirSize(base);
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
    _manifests.remove(dir.path);
    await _deleteDirBestEffort(dir);
    return freed;
  }

  /// 清掉全部网盘缓存（不影响 WebDAV 缓存半根毫毛——目录树本来就分开）。
  Future<int> clearAll() async {
    final base = _base;
    if (base == null) return 0;
    final freed = await _dirSize(base);
    clearPlaylist();
    _manualEpoch++;
    _manifests.clear();
    await for (final entity in base.list(followLinks: false)) {
      if (entity is Directory) await _deleteDirBestEffort(entity);
    }
    return freed;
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

  /// 预算淘汰：超预算时按目录修改时间从旧到新整本删（跳过正在播的书、
  /// 跳过正在手动缓存的目录——刚下完一集就被自己的预算淘汰掉是灾难）。
  /// 每次下载成功后顺手跑一遍，磁盘占用因此有上界，不需要用户操心。
  Future<void> enforceBudget() async {
    final base = _base;
    if (base == null) return;
    final budget = budgetOverrideForTesting ?? budgetBytes;
    final total = await _dirSize(base);
    if (total <= budget) return;
    final activeDirName = _folderPath.isEmpty ? '' : folderDirName(_folderPath);
    final manualDirNames = <String>{
      for (final task in _manualTasks)
        if (task.folderPath.isNotEmpty) folderDirName(task.folderPath),
    };
    final candidates = <(DateTime, Directory, int)>[];
    await for (final entity in base.list(followLinks: false)) {
      if (entity is! Directory) continue;
      // 不能用 entity.uri.pathSegments.last：目录 URI 带尾斜杠，last 恒为空，
      // 会把所有目录都当成「正在播的书」跳过（预算永远不淘汰）。
      final dirName = entity.path.split(Platform.pathSeparator).last;
      if (activeDirName.isNotEmpty && dirName == activeDirName) continue;
      if (manualDirNames.contains(dirName)) continue;
      DateTime modified;
      try {
        modified = await _lastTouched(entity);
      } catch (_) {
        continue;
      }
      candidates.add((modified, entity, await _dirSize(entity)));
    }
    candidates.sort((a, b) => a.$1.compareTo(b.$1));
    var current = total;
    for (final (_, dir, size) in candidates) {
      if (current <= budget) break;
      final dirName = dir.path.split(Platform.pathSeparator).last;
      LogUtils.log('BAIDU', 'budget evict: $dirName ($size bytes)');
      _manifests.remove(dir.path);
      await _deleteDirBestEffort(dir);
      current -= size;
    }
  }

  /// 缓存文件名：原名 + fsId 短后缀。同名折叠（`:`/`\`/大小写不敏感盘）与
  /// 服务器同名换文件都天然错开；名字只内部用，用户看不到。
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
  static String _partIdentity(BaiduEntry entry) => '${entry.fsId}:${entry.size}';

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
    while (_inflightDownloads[key] != null) {
      final inflight = _inflightDownloads[key]!;
      // 不沿用对方的成功/失败语义。用 while 循环在每次 await 醒来后重新检查
      // 登记表：若醒来时另一等待者已抢先开下，继续等它，绝不两个一起写 .part。
      try {
        await inflight;
      } catch (_) {}
      if (manualTask != null && !_manualAlive(manualTask)) return false;
    }
    // 从 while 退出到下面写入 _inflightDownloads[key] 之间没有任何 await，
    // 在同一事件循环微任务内原子占位。已有合格缓存由 _downloadEntry 自己跳过。
    final future =
        _downloadEntry(entry, folder: folder, dir: dir, name: name, task: manualTask);
    _inflightDownloads[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inflightDownloads[key], future)) _inflightDownloads.remove(key);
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

    // 磁盘余量守卫：别把缓存和 App 一起写死。
    final free = await StorageSpace.freeBytes();
    if (free != null && free < entry.size + minFreeReserveBytes) {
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
        resumable = saved == _partIdentity(entry) && savedLength < entry.size;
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
    var cancelledMidway = false;
    var networkGated = false;
    http.Client? client;
    try {
      client = http.Client();
      while (offset < entry.size) {
        if (++requests > _maxDownloadRequests) {
          LogUtils.loge('BAIDU', 'cache ${entry.name} 请求次数超限, 本轮放弃');
          return false;
        }
        final before = offset;
        final dlink = await _resolveDlink(entry.fsId);
        final response = await BaiduHttp.sendWithRedirects(
          client,
          Uri.parse(dlink),
          range: offset > 0 ? 'bytes=$offset-' : null,
        );
        if (response.statusCode == 403 || response.statusCode == 410) {
          await response.stream.drain<void>().catchError((_) {});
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
          LogUtils.logw('BAIDU', 'cache ${entry.name} 416 at offset=$offset, reset part');
          offset = 0;
          try {
            if (await part.exists()) await part.delete();
            if (await partMeta.exists()) await partMeta.delete();
          } catch (_) {}
          continue;
        }
        if (response.statusCode != 200 && response.statusCode != 206) {
          await response.stream.drain<void>().catchError((_) {});
          throw BaiduApiError('cache GET ${response.statusCode}: ${entry.name}');
        }
        final respCt = (response.headers['content-type'] ?? '').toLowerCase();
        if (respCt.contains('text/html') || respCt.contains('application/xhtml')) {
          // 公共 Wi-Fi 认证页：HTML 不能写进音频缓存。
          await response.stream.drain<void>().catchError((_) {});
          LogUtils.loge('BAIDU', 'cache ${entry.name} reject Content-Type $respCt');
          return false;
        }
        if (response.statusCode == 206) {
          // 206 必须自证起点/总长：错位的区间拼进去就是坏文件。
          final header = response.headers['content-range'];
          final match = header == null
              ? null
              : RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(header.trim());
          final start = match == null ? -1 : (int.tryParse(match.group(1)!) ?? -1);
          final totalText = match?.group(3);
          final total = totalText == null || totalText == '*' ? null : int.tryParse(totalText);
          if (start != offset || (total != null && total != entry.size)) {
            await response.stream.drain<void>().catchError((_) {});
            LogUtils.loge('BAIDU', 'cache ${entry.name} 206 区间不符(start=$start want=$offset total=$total size=${entry.size})');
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
            LogUtils.loge('BAIDU', 'cache ${entry.name} 200 长度不符($declared/${entry.size})');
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
        } finally {
          await sink.close();
        }
        if (networkGated) {
          LogUtils.log('BAIDU', 'cache ${entry.name} network gated mid-download, keep .part');
          return false;
        }
        if (cancelledMidway) {
          LogUtils.log('BAIDU', 'cache ${entry.name} cancelled');
          return false;
        }
        if (offset == before) {
          noProgress++;
          if (noProgress >= _maxNoProgressRequests) {
            LogUtils.loge('BAIDU', 'cache ${entry.name} 连续无进展, 本轮放弃');
            return false;
          }
        } else {
          noProgress = 0;
        }
      }
    } catch (e) {
      final detail = e is BaiduApiError ? e.message : '${e.runtimeType}';
      LogUtils.loge('BAIDU', 'cache download ${entry.name} failed: $detail');
      return false;
    } finally {
      client?.close();
    }

    if (!await part.exists() || await part.length() != entry.size) {
      LogUtils.loge('BAIDU', 'cache ${entry.name} 大小不符');
      return false;
    }
    // md5 完整性（百度自带，不花钱）：对不上就别让播放器播坏文件。
    final expectedMd5 = entry.md5;
    if (expectedMd5 != null && expectedMd5.isNotEmpty) {
      final digest = await md5Of(part);
      if (digest != expectedMd5.toLowerCase()) {
        LogUtils.loge('BAIDU', 'cache ${entry.name} md5 不符, 丢弃');
        try {
          await part.delete();
          await partMeta.delete();
        } catch (_) {}
        return false;
      }
    }
    // 收尾前校验代数与目录：期间清掉了这本书（clearPlaylist/clearFolder
    // 会 bump 代数）就丢弃残片——否则在途下载会把刚删掉的目录「复活」。
    // 手动缓存看自己的任务令牌，换书/换集不打断，只有清目录/取消才丢弃。
    if (task != null ? !_manualAlive(task) : (epoch != _epoch || folder != _folderPath)) {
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
    final files = manifest['files'] is Map<String, dynamic>
        ? manifest['files'] as Map<String, dynamic>
        : <String, dynamic>{};
    // 服务器同名换文件（fsId 变了）→ 旧缓存文件已无引用，顺手删掉，
    // 否则活动目录里的旧版本会一直占空间（预算淘汰会跳过正在播的书）。
    final replacedNames = <String>[];
    for (final item in files.entries) {
      final oldMeta = item.value;
      if (oldMeta is Map && oldMeta['name'] == entry.name && oldMeta['fs_id'] != entry.fsId) {
        replacedNames.add(item.key);
      }
    }
    for (final oldName in replacedNames) {
      files.remove(oldName);
      try {
        await File('${dir.path}${Platform.pathSeparator}$oldName').delete();
      } catch (_) {}
    }
    files[name] = <String, dynamic>{
      'fs_id': entry.fsId,
      'name': entry.name,
      'size': entry.size,
      if (entry.md5 != null) 'md5': entry.md5,
      'at': DateTime.now().toIso8601String(),
    };
    manifest['files'] = files;
    await _writeManifest(dir, manifest);
    // 收尾窗口竞态：上面的代数校验和 rename/清单落盘之间还有好几步异步 IO，
    // clearFolder 可能正好挤进来（bump 代数 + 删目录）。目录删到一半时清单 tmp
    // 刚好写进去会让目录删不掉，随后 tmp 改名成 manifest.json 就把刚清掉的
    // 书「复活」出一份清单。落盘后再核对一次：代数/令牌变了就把刚写的清掉。
    // 只摘这一集的记录，不能整份删——同目录可能还有别的集（甚至别的手动任务
    // 刚写进去）的元数据。
    if (task != null ? !_manualAlive(task) : epoch != _epoch) {
      try {
        await target.delete();
      } catch (_) {}
      if (task != null && task.cleared) {
        // 目录被 clearFolder 清掉了：清单一起清走，绝不回写（否则「复活」）。
        await _wipeManifest(dir);
      } else {
        // 只摘这一集的记录：同目录可能还有别的集（甚至别的手动任务刚写进去）
        // 的元数据，整份删掉会顺带丢掉它们。
        await _dropManifestEntry(dir, name, manifest);
      }
      return false;
    }
    LogUtils.log('BAIDU', 'cache ok: ${entry.name} (${(entry.size / 1024 / 1024).toStringAsFixed(1)}MB)');
    // 顺手做预算淘汰（fire-and-forget）：磁盘占用有上界，不靠用户记得清理。
    unawaited(enforceBudget().catchError((Object _) {}));
    return true;
  }

  Future<String> _resolveDlink(int fsId) async {
    // tokenProvider 每次被调都要重新取有效 token：API 层收到 111/401 会先
    // 忘掉 access_token 再重试，这里若把首次 token 固定进闭包，重试必然还是
    // 旧 token，缓存下载会直接失败（播放流源已用同样写法）。
    final api = BaiduPanApi(tokenProvider: () async {
      final token = await BaiduStore.validAccessToken();
      if (token == null) throw const BaiduAuthRequired();
      return token;
    });
    return api.downloadLink(fsId);
  }

  /// 清单里记着这集、fsId/大小对得上、文件也确实在盘上且长度一致。
  static Future<bool> _hasUsableCache(
      BaiduEntry entry, Directory dir, String name, Map<String, dynamic> manifest) async {
    final meta = _metaOf(manifest, name);
    if (meta == null) return false;
    if (meta['fs_id'] != entry.fsId) return false;
    if ((meta['size'] is int ? meta['size'] as int : -1) != entry.size) return false;
    final file = File('${dir.path}${Platform.pathSeparator}$name');
    return await file.exists() && await file.length() == entry.size;
  }

  static Map<String, dynamic>? _metaOf(Map<String, dynamic> manifest, String name) {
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
    return Isolate.run(() async => (await md5.bind(File(path).openRead()).last).toString());
  }

  static String md5OfBytes(List<int> bytes) => md5.convert(bytes).toString();

  /// 停掉换集监听（App 生命周期内通常不用；测试/热重载收尾用）。
  Future<void> dispose() async {
    await _indexSub?.cancel();
    _indexSub = null;
    _initFuture = null;
    _removeNetworkListener();
    _manifests.clear();
    clearPlaylist();
    _manualEpoch++;
  }

  void _removeNetworkListener() {
    final listener = _networkListener;
    if (listener != null) {
      WebDavNetwork.status.removeListener(listener);
      _networkListener = null;
    }
  }

  /// 单测复位。
  @visibleForTesting
  void resetForTesting() {
    clearPlaylist();
    _initFuture = null;
    _removeNetworkListener();
    _manifests.clear();
    _failures.clear();
    _pending.clear();
    _downloading.clear();
    _pumping = false;
    _manualEpoch++;
    _manualTasks.clear();
    _inflightDownloads.clear();
    budgetOverrideForTesting = null;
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
  Future<void> debugWaitIdle({Duration timeout = const Duration(seconds: 15)}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!_pumping && _pending.isEmpty && _downloading.isEmpty) return;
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
}
