import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/background/background_task_scheduler.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

/// 听书进度备份：把进度、置顶、分类标签、元数据写成一个 JSON 放在**书库根目录**
/// （`echoread-backup.json`）。换手机 / 重装 App 之后，登录同一台服务器就能把
/// 「听到哪了」找回来。
///
/// 备份文件跟着服务器走：备份写到哪台服务器，就从哪台服务器恢复（当前书库）。
/// 几百本书连元数据一起大约几百 KB，一天最多自动传一次。
///
/// 恢复口径（可预期、不打架）：
///   * 进度：同一本书按 `updatedAt` **较新的赢**，不会把新手机上的进度顶回旧位置；
///   * 置顶：并集（已有的不动，缺的补上）；
///   * 元数据 / 分类 / 标签：**只补缺**——本地有的不动，本地没有的用备份填。
///
/// 手动「备份到服务器」任何时候都可以做；自动备份（暂停播放后）只在自动下载
/// 放行的网络（Wi-Fi 或未开「仅 Wi-Fi」）下进行，且每天最多一次。
class WebDavProgressBackup {
  WebDavProgressBackup._();

  /// 备份文件名（放在书库根目录）。
  static const String fileName = 'echoread-backup.json';

  static const int maxBytes = 8 * 1024 * 1024;

  /// 自动备份的间隔：一天最多一次。
  static const Duration autoInterval = Duration(hours: 24);

  /// 传输口子（测试换成内存实现）。
  static WebDavBackupTransport transport = const WebDavHttpBackupTransport();

  // ------------------------------------------------------------ 对外

  /// 把当前书库的数据打包成备份 JSON。
  static String dump() {
    final progress = WebDavStore.loadAllProgress();
    final favorites = WebDavStore.loadFavorites();
    final books = <String>{
      ...favorites,
      for (final item in progress) item.bookPath,
    }..remove('/');
    final bookmarks = WebDavBookmarks.loadAll(knownBookPaths: books);
    final tombstones = WebDavBookmarks.loadTombstones();
    return jsonEncode({
      'v': 1,
      'at': DateTime.now().toIso8601String(),
      'device': deviceId(),
      'progress': [for (final item in progress) item.toJson()],
      'favorites': favorites,
      'books': [
        for (final path in books)
          {
            'p': path,
            'meta': WebDavMetadata.load(path)?.toJson(),
            'category': WebDavStore.categoryOf(path),
            'tags': WebDavStore.tagsOf(path),
          },
      ],
      'bookmarks': [for (final b in bookmarks) b.toJson()],
      'bookmarkTombstones': tombstones,
      'skipSettings': _collectSkipSettings(books),
    });
  }

  /// 收集当前书库的跳过片头片尾设置（按书键存；空设置不存）。
  static Map<String, dynamic> _collectSkipSettings(Iterable<String> knownBookPaths) {
    final result = <String, dynamic>{};
    final scope = WebDavStore.currentScopeKey;
    final prefix = scope.isEmpty ? 'webdav_skip_' : 'webdav_skip_${scope}_';
    final scopedPattern = RegExp(r'^webdav_skip_[0-9a-f]{8}_');
    final keys = SPUtils.prefs?.getKeys().toList() ?? <String>[];
    final candidates = <String>{
      ...knownBookPaths,
      for (final key in keys)
        if (key.startsWith(prefix) && !(scope.isEmpty && scopedPattern.hasMatch(key)))
          key.substring(prefix.length),
    };
    for (final bookKey in candidates) {
      if (bookKey.isEmpty || bookKey.length > 1024) continue;
      final settings = WebDavStore.loadSkip(bookKey);
      if (settings != null && !settings.isEmpty) result[bookKey] = settings.toJson();
    }
    return result;
  }

  /// 解析备份 JSON；坏了返回 null。
  static WebDavBackupData? parse(String body) => WebDavBackupData.parse(body);

  /// 备份到服务器。成功后记下这个书库自己的上次备份时间。
  ///
  /// 并发控制（BUG-12）：手动与自动撞车时共享同一次操作；恢复与备份互斥——
  /// 备份在跑时恢复会先等它收尾，避免与写盘并发读出半截状态。
  static Future<WebDavBackupResult>? _backupOp;

  /// 当前是否有备份在跑（界面可据此禁用按钮）。
  static bool get isBusy => _backupOp != null;

  static Future<WebDavBackupResult> backupNow(WebDavConfig config) {
    final pending = _backupOp;
    if (pending != null) return pending;
    // 先同步占位再跑：撞车的自动/手动备份直接复用同一个 future（同一次操作、
    // 同一个结果），不会各发一份 PUT。
    final op = _backupNow(config);
    _backupOp = op;
    return op.whenComplete(() {
      // 只有自己仍是当前占位时才清：期间可能被恢复入口换成新的占位，
      // 无条件置空会误放掉恢复的互斥锁。
      if (identical(_backupOp, op)) _backupOp = null;
    });
  }

  /// 备份/恢复互斥：**同步**占位（中间没有 await），后进来的调用一定看得见
  /// 前一个占位并在它收尾后才开跑。之前「先 await pending 再占位」的写法在
  /// 两个恢复同时进来时会双双越过等待、并发合并同一份进度。
  static Future<T> _exclusive<T>(Future<T> Function() body) async {
    final previous = _backupOp;
    final completer = Completer<WebDavBackupResult>();
    _backupOp = completer.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // 前一个备份/恢复抛了异常也不能把后面的操作永久卡死在这里：
          // 互斥锁的语义是「等它收尾」，不是「它失败就一起失败」。
        }
      }
      return await body();
    } finally {
      if (identical(_backupOp, completer.future)) _backupOp = null;
      if (!completer.isCompleted) {
        completer.complete(WebDavBackupResult.fail('webdav.backup_failed'));
      }
    }
  }

  static Future<WebDavBackupResult> _backupNow(WebDavConfig config) async {
    final body = dump();
    final books = WebDavBackupData.parse(body)?.books.length ?? 0;
    final ok = await transport.put(config, '/$fileName', body);
    if (ok) {
      // 等落盘：不 await 的话进程随后被杀，「上次备份时间」丢了会立刻再传一次。
      await SPUtils.prefs?.setInt(
        _lastKeyFor(WebDavApi.scopeKeyOf(config)),
        DateTime.now().millisecondsSinceEpoch,
      );
      return WebDavBackupResult.ok(books, body.length);
    }
    return WebDavBackupResult.fail('webdav.backup_failed_write');
  }

  /// 从服务器读备份并合并进当前书库。服务器上没有备份返回 null。
  static Future<WebDavRestoreResult?> restoreFrom(WebDavConfig config) => _exclusive(() async {
        final body = await transport.get(config, '/$fileName');
        if (body == null) return null;
        final data = WebDavBackupData.parse(body);
        if (data == null) return WebDavRestoreResult()..at = '';
        final result = merge(data);
        // 与 mergeExclusive 同口径：进度是排队异步写盘、置顶是异步写盘，返回前
        // 必须等真正落盘（且仍占着互斥锁），调用方/界面才能当恢复已完成。
        await WebDavStore.flushWrites();
        await _flushFavorites();
        await WebDavBookmarks.flushWrites();
        return result;
      });

  static const String deviceIndexFileName = 'echoread-backup-devices.json';
  static const String _keyDeviceId = 'webdav_backup_device_id';
  static final RegExp _safeDeviceIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  /// 本机在这台服务器上的持久随机设备标识：多设备各写各的备份文件，
  /// 互不覆盖别人的快照。首次生成后落在 SharedPreferences。
  static String deviceId() {
    final prefs = SPUtils.prefs;
    final existing = prefs?.getString(_keyDeviceId) ?? '';
    if (_safeDeviceIdPattern.hasMatch(existing)) return existing;
    final generated =
        'd${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}${math.Random().nextInt(1 << 32).toRadixString(36)}';
    unawaited(prefs?.setString(_keyDeviceId, generated) ?? Future<bool>.value(false));
    return generated;
  }

  static String deviceFileName([String? id]) => 'echoread-backup-${id ?? deviceId()}.json';

  /// 把当前书库快照写到本设备专属文件 `echoread-backup-<deviceId>.json`，
  /// 并尽力维护一份设备 ID 索引文件（供其他设备发现有哪些设备文件可读）。
  /// 从不覆盖主备份文件或其它设备文件，避免多设备互相顶掉。
  static Future<WebDavBackupResult> backupToDeviceFile(WebDavConfig config) => _exclusive(() async {
        final body = dump();
        final books = WebDavBackupData.parse(body)?.books.length ?? 0;
        final ok = await transport.put(config, '/${deviceFileName()}', body);
        if (!ok) return WebDavBackupResult.fail('webdav.backup_failed_write');

        final ids = <String>{deviceId()};
        final indexBody = await _safeGet(config, '/$deviceIndexFileName');
        if (indexBody != null) ids.addAll(_parseDeviceIds(indexBody));
        final list = ids.take(64).toList();
        await transport.put(
          config,
          '/$deviceIndexFileName',
          jsonEncode({'devices': list, 'at': DateTime.now().toIso8601String()}),
        );
        return WebDavBackupResult.ok(books, body.length);
      });

  /// 从服务器恢复主备份文件 + 索引中所有设备备份文件（各文件互不覆盖，恢复时
  /// 统一按「进度较新者赢、书签按墓碑合并」汇总）。任何一份文件缺失或损坏都跳过，
  /// 全部读不到时返回 null。
  static Future<WebDavRestoreResult?> restoreFromDevices(WebDavConfig config) => _exclusive(() async {
        final ids = <String>{deviceId()};
        final indexBody = await _safeGet(config, '/$deviceIndexFileName');
        if (indexBody != null) ids.addAll(_parseDeviceIds(indexBody));

        final bodies = <String>[];
        final mainBody = await _safeGet(config, '/$fileName');
        if (mainBody != null) bodies.add(mainBody);
        for (final id in ids) {
          final body = await _safeGet(config, '/${deviceFileName(id)}');
          if (body != null) bodies.add(body);
        }
        if (bodies.isEmpty) return null;

        final total = WebDavRestoreResult();
        for (final body in bodies) {
          final data = WebDavBackupData.parse(body);
          if (data == null) continue;
          if (total.at.isEmpty) total.at = data.at;
          final r = merge(data);
          total.progressApplied += r.progressApplied;
          total.progressKept += r.progressKept;
          total.favoritesAdded += r.favoritesAdded;
          total.metaFilled += r.metaFilled;
          total.categoriesFilled += r.categoriesFilled;
          total.tagsFilled += r.tagsFilled;
          total.bookmarksAdded += r.bookmarksAdded;
          total.bookmarksRemoved += r.bookmarksRemoved;
          total.skipSettingsAdded += r.skipSettingsAdded;
        }
        await WebDavStore.flushWrites();
        await _flushFavorites();
        await WebDavBookmarks.flushWrites();
        return total;
      });

  static List<String> _parseDeviceIds(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map || decoded['devices'] is! List) return const [];
      return [
        for (final item in decoded['devices'] as List)
          if (item is String && _safeDeviceIdPattern.hasMatch(item)) item,
      ];
    } catch (_) {
      return const [];
    }
  }

  static Future<String?> _safeGet(WebDavConfig config, String path) async {
    try {
      return await transport.get(config, path);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'backup GET $path failed: $e');
      return null;
    }
  }

  static Timer? _bookmarkSyncTimer;

  /// 书签增删后的防抖同步（默认 3 秒合并连续操作）：走本设备独立文件，不覆盖
  /// 共享主备份；开关关闭或非自动放行网络时静默跳过。
  static void scheduleBookmarkSync({Duration debounce = const Duration(seconds: 3)}) {
    _bookmarkSyncTimer?.cancel();
    _bookmarkSyncTimer = Timer(debounce, () {
      _bookmarkSyncTimer = null;
      unawaited(_runBookmarkSync());
    });
  }

  static Future<void> _runBookmarkSync() async {
    try {
      if (!WebDavPrefs.autoBackup || !WebDavNetwork.allowsAutoDownload()) return;
      final config = WebDavStore.loadConfig();
      if (config == null) return;
      await backupToDeviceFile(config);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'bookmark sync failed: $e');
    }
  }

  /// 恢复入口：与自动备份互斥（等在前面的操作收尾；合并期间挂占位任务——
  /// 暂停触发的自动备份会复用占位符空转，不会并发 dump+PUT 把半恢复状态
  /// 写回服务器）。备份页不要裸调 [merge]。
  static Future<WebDavRestoreResult> mergeExclusive(WebDavBackupData data) => _exclusive(() async {
        final result = merge(data);
        // merge 内部 saveProgress 走异步串行写盘：返回前必须等真正落盘，界面
        // 才能报成功；落盘期间继续占着占位，别让自动备份把半恢复状态 dump 出去。
        await WebDavStore.flushWrites();
        await _flushFavorites();
        await WebDavBookmarks.flushWrites();
        return result;
      });

  /// 合并一份备份数据进当前书库（口径见类注释）。
  static WebDavRestoreResult merge(WebDavBackupData data) {
    final result = WebDavRestoreResult()..at = data.at;
    // 进度：较新的赢。
    for (final incoming in data.progress) {
      final local = WebDavStore.loadProgress(incoming.bookPath);
      if (local == null || _newer(incoming.updatedAt, local.updatedAt)) {
        WebDavStore.saveProgress(incoming);
        result.progressApplied++;
      } else {
        result.progressKept++;
      }
    }
    // 置顶：并集，已有的不动。
    final favorites = WebDavStore.loadFavorites().toList();
    for (final book in data.favorites.reversed) {
      if (book == '/' || favorites.contains(book)) continue;
      favorites.insert(0, book);
      result.favoritesAdded++;
    }
    if (result.favoritesAdded > 0) {
      saveFavorites(favorites);
    }
    // 元数据 / 分类 / 标签：只补缺。
    for (final book in data.books) {
      final local = WebDavMetadata.load(book.path);
      if (local == null && book.meta != null) {
        WebDavMetadata.save(book.path, book.meta!);
        result.metaFilled++;
      }
      if ((WebDavStore.categoryOf(book.path) == null || WebDavStore.categoryOf(book.path)!.isEmpty) &&
          (book.category != null && book.category!.isNotEmpty)) {
        WebDavStore.setBookCategory(book.path, book.category);
        result.categoriesFilled++;
      }
      final localTags = WebDavStore.tagsOf(book.path);
      if (localTags.isEmpty && book.tags.isNotEmpty) {
        WebDavStore.setBookTags(book.path, book.tags);
        result.tagsFilled++;
      }
    }
    // 书签：按键去重 + 删除墓碑并集（已删的不复活，他机新加的合进来）。
    final bm = WebDavBookmarks.merge(
      incoming: data.bookmarks,
      incomingTombstones: data.bookmarkTombstones,
      localKnownBookPaths: favorites,
    );
    result.bookmarksAdded = bm.added;
    result.bookmarksRemoved = bm.removed;
    // 跳过设置：只补缺（本地没设置过这本书才填），避免顶掉本机偏好。
    for (final entry in data.skipSettings.entries) {
      if (WebDavStore.loadSkip(entry.key) == null) {
        WebDavStore.saveSkip(entry.key, entry.value);
        result.skipSettingsAdded++;
      }
    }
    return result;
  }

  /// main() 里调一次：暂停播放时自动备份（一天最多一次，自动下载放行的网络）。
  static void init(AudioPlayer player) {
    WebDavBookmarks.onLocalChange = () => scheduleBookmarkSync();
    _stateSub?.cancel();
    _wasPlaying = player.playing;
    _stateSub = player.playerStateStream.listen((state) {
      final playing = state.playing && state.processingState != ProcessingState.completed;
      final was = _wasPlaying;
      _wasPlaying = playing;
      // 只在「在播 -> 停」那一下触发；idle/loading/buffering 不算暂停。
      if (!was || playing) return;
      unawaited(_autoBackupOnce());
    });
  }

  static Future<void> _autoBackupOnce() async {
    if (_autoInFlight) return;
    _autoInFlight = true;
    try {
      await maybeAutoBackup();
    } finally {
      _autoInFlight = false;
    }
  }

  /// 自动备份：开关开着 + 自动下载放行的网络 + 距上次超过一天。任何失败都静默
  /// （这只是个后台保险，不该打扰听书）。
  static Future<void> maybeAutoBackup() async {
    try {
      if (!WebDavPrefs.autoBackup) return;
      final config = WebDavStore.loadConfig();
      if (config == null) return;
      final scope = WebDavApi.scopeKeyOf(config);
      final last = SPUtils.prefs?.getInt(_lastKeyFor(scope)) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - last < autoInterval.inMilliseconds) return;
      // 统一后台调度：节能 / 网络策略由调度器判断（条件不满足时延后、恢复后
      // 自动重试），并与自动缓存 / 体检 / 扫描全局互斥。
      await BackgroundTaskScheduler.instance.schedule(
        key: 'backup:$scope',
        kind: BackgroundTaskKind.backup,
        task: () async {
          // 延后执行期间用户可能换了书库或已经手动备份过：执行前再核对一次。
          final fresh = WebDavStore.loadConfig();
          if (fresh == null || WebDavApi.scopeKeyOf(fresh) != scope) return;
          final lastNow = SPUtils.prefs?.getInt(_lastKeyFor(scope)) ?? 0;
          if (DateTime.now().millisecondsSinceEpoch - lastNow < autoInterval.inMilliseconds) return;
          await backupNow(fresh);
        },
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'auto backup failed: $e');
    }
  }

  /// 上次备份的时间（本地记录，按当前书库；null = 还没备份过）。
  static DateTime? lastBackupAt() {
    final ms = SPUtils.prefs?.getInt(_lastKeyFor(WebDavStore.currentScopeKey)) ?? 0;
    return ms <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  @visibleForTesting
  static void resetForTesting() {
    transport = const WebDavHttpBackupTransport();
    // 互斥占位必须一起清：上一个用例失败/中途退出留下的 future 会让下一个
    // 用例的 backupNow 直接复用已完成结果，测试里表现为点击后一直 busy。
    _backupOp = null;
    _favoritesWrite = null;
    _bookmarkSyncTimer?.cancel();
    _bookmarkSyncTimer = null;
    WebDavBookmarks.onLocalChange = null;
    // 测试复位链级联调用调度器的 @visibleForTesting 复位口。
    // ignore: invalid_use_of_visible_for_testing_member
    BackgroundTaskScheduler.instance.resetForTesting();
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    for (final key in prefs.getKeys().where((key) => key.startsWith(_keyLastBackupAt) || key == _keyDeviceId).toList()) {
      prefs.remove(key);
    }
  }

  // ------------------------------------------------------------ 内部

  static const String _keyLastBackupAt = 'webdav_backup_last_at';

  /// 上次备份时间按书库隔离：切服务器后不能拿另一台的“昨天刚备份”挡住新书库。
  static String _lastKeyFor(String scopeKey) =>
      scopeKey.isEmpty ? _keyLastBackupAt : '${_keyLastBackupAt}_$scopeKey';

  static const String _keyFavorites = 'webdav_favorites';
  static StreamSubscription<PlayerState>? _stateSub;
  static bool _autoInFlight = false;
  static bool _wasPlaying = false;

  /// 写置顶列表（与 WebDavStore.toggleFavorite 同键同格式；Store 里没有逐项写
  /// 的公共接口，这里按同一把钥匙写同一份格式）。
  ///
  /// 写盘是异步的：把 future 记下来，[mergeExclusive] / [restoreFrom] 返回前
  /// 会等它完成——否则恢复刚报成功、进程随后被杀，置顶列表就丢了。
  static Future<void>? _favoritesWrite;

  static void saveFavorites(List<String> favorites) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final value = jsonEncode(favorites);
    try {
      _favoritesWrite = prefs.setString(WebDavStore.scopedRecordKey(_keyFavorites), value).then<void>(
        (ok) {
          if (!ok) LogUtils.loge('WEBDAV', 'save favorites returned false');
        },
        onError: (Object e) {
          LogUtils.loge('WEBDAV', 'save favorites failed: $e');
        },
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'save favorites failed: $e');
    }
  }

  static Future<void> _flushFavorites() async {
    final pending = _favoritesWrite;
    if (pending != null) await pending;
  }

  static bool _newer(String a, String b) {
    final da = DateTime.tryParse(a);
    final db = DateTime.tryParse(b);
    if (da != null && db != null) return da.isAfter(db);
    return a.compareTo(b) > 0;
  }
}

/// 一份解析过的备份数据。
class WebDavBackupData {
  const WebDavBackupData({
    required this.at,
    required this.progress,
    required this.favorites,
    required this.books,
    this.bookmarks = const <WebDavBookmark>[],
    this.bookmarkTombstones = const <String, int>{},
    this.skipSettings = const <String, WebDavSkipSettings>{},
  });

  final String at;
  final List<WebDavProgress> progress;
  final List<String> favorites;
  final List<WebDavBackupBook> books;
  final List<WebDavBookmark> bookmarks;
  final Map<String, int> bookmarkTombstones;
  final Map<String, WebDavSkipSettings> skipSettings;

  static WebDavBackupData? parse(String body) {
    if (body.isEmpty || body.length > WebDavProgressBackup.maxBytes) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final at = decoded['at'];
    final progress = <WebDavProgress>[];
    if (decoded['progress'] is List) {
      for (final item in decoded['progress'] as List) {
        if (item is! Map) continue;
        try {
          final parsed = WebDavProgress.fromJson(Map<String, dynamic>.from(item));
          final updated = DateTime.tryParse(parsed.updatedAt);
          final sane = parsed.bookPath.isNotEmpty &&
              parsed.bookPath != '/' &&
              parsed.fileIndex >= 0 &&
              parsed.fileCount > 0 &&
              parsed.fileIndex < parsed.fileCount &&
              parsed.positionInFile >= 0 &&
              parsed.positionInFile.isFinite &&
              parsed.fileDuration >= 0 &&
              updated != null &&
              (parsed.fileDuration <= 0 || parsed.positionInFile <= parsed.fileDuration + 5.0);
          if (sane) progress.add(parsed);
        } catch (_) {}
      }
    }
    final favorites = [
      for (final item in decoded['favorites'] is List ? decoded['favorites'] as List : const [])
        if (item is String && item.isNotEmpty) item,
    ];
    final books = <WebDavBackupBook>[];
    if (decoded['books'] is List) {
      for (final item in decoded['books'] as List) {
        if (item is! Map) continue;
        final path = item['p'];
        if (path is! String || path.isEmpty || path == '/') continue;
        books.add(WebDavBackupBook(
          path: path,
          meta: WebDavMeta.fromJson(item['meta']),
          category: item['category'] is String && (item['category'] as String).isNotEmpty ? item['category'] as String : null,
          tags: [
            for (final tag in item['tags'] is List ? item['tags'] as List : const [])
              if (tag is String && tag.trim().isNotEmpty) tag,
          ],
        ));
      }
    }
    final bookmarks = <WebDavBookmark>[];
    final bookmarkKeys = <String>{};
    if (decoded['bookmarks'] is List) {
      for (final item in decoded['bookmarks'] as List) {
        final parsed = WebDavBookmark.fromJson(item);
        if (parsed == null || parsed.bookPath == '/') continue;
        if (bookmarks.length >= 20000) break;
        if (bookmarkKeys.add(WebDavBookmarks.keyOf(parsed))) bookmarks.add(parsed);
      }
    }
    final tombstones = <String, int>{};
    if (decoded['bookmarkTombstones'] is Map) {
      (decoded['bookmarkTombstones'] as Map).forEach((key, value) {
        if (key is String && key.isNotEmpty && key.length <= 1200 && value is num && value > 0) {
          tombstones[key] = value.toInt();
        }
      });
    }
    final skipSettings = <String, WebDavSkipSettings>{};
    if (decoded['skipSettings'] is Map) {
      (decoded['skipSettings'] as Map).forEach((key, value) {
        if (key is! String || key.isEmpty || key.length > 1024) return;
        final settings = WebDavSkipSettings.fromJson(value);
        if (settings != null && !settings.isEmpty) skipSettings[key] = settings;
      });
    }
    return WebDavBackupData(
      at: at is String ? at : '',
      progress: progress,
      favorites: favorites,
      books: books,
      bookmarks: bookmarks,
      bookmarkTombstones: tombstones,
      skipSettings: skipSettings,
    );
  }
}

class WebDavBackupBook {
  const WebDavBackupBook({required this.path, this.meta, this.category, required this.tags});

  final String path;
  final WebDavMeta? meta;
  final String? category;
  final List<String> tags;
}

/// 备份结果。
class WebDavBackupResult {
  const WebDavBackupResult.ok(this.books, this.bytes)
      : ok = true,
        errorKey = null;

  const WebDavBackupResult.fail(this.errorKey)
      : ok = false,
        books = 0,
        bytes = 0;

  final bool ok;
  final int books;
  final int bytes;
  final String? errorKey;
}

/// 恢复结果（各分类实际落了多少）。
class WebDavRestoreResult {
  int progressApplied = 0;
  int progressKept = 0;
  int favoritesAdded = 0;
  int metaFilled = 0;
  int categoriesFilled = 0;
  int tagsFilled = 0;
  int bookmarksAdded = 0;
  int bookmarksRemoved = 0;
  int skipSettingsAdded = 0;
  String at = '';

  bool get isEmpty =>
      progressApplied == 0 &&
      favoritesAdded == 0 &&
      metaFilled == 0 &&
      categoriesFilled == 0 &&
      tagsFilled == 0 &&
      bookmarksAdded == 0 &&
      skipSettingsAdded == 0;
}

// ------------------------------------------------------------------ 传输

abstract class WebDavBackupTransport {
  const WebDavBackupTransport();

  Future<bool> put(WebDavConfig config, String path, String body);

  /// 服务器上没有（404）返回 null。
  Future<String?> get(WebDavConfig config, String path);
}

class WebDavHttpBackupTransport implements WebDavBackupTransport {
  const WebDavHttpBackupTransport();

  @override
  Future<bool> put(WebDavConfig config, String path, String body) async {
    final api = WebDavApi(config);
    final origin = config.uriFor('/');
    var uri = config.uriFor(path);
    // 这里直连 sharedClient（PUT 的重定向要自己跟），不经过 WebDavApi 的请求
    // 包装：明文 HTTP 的本机/局域网限制必须自己补上，不能只靠配置页拦。
    try {
      WebDavApi.ensureCleartextAllowed(uri);
    } on WebDavException catch (e) {
      LogUtils.loge('WEBDAV', 'backup PUT blocked: ${e.message}');
      return false;
    }
    // PUT 的重定向自己跟（http 包只对 GET/HEAD 自动跟）；跳到别的来源不带密码，
    // HTTPS 绝不降到 HTTP。
    http.Response reply;
    try {
      reply = await _send(uri, origin, api, body);
    } catch (e) {
      if (e is! WebDavException) WebDavNetwork.noteServerUnreachable();
      LogUtils.loge('WEBDAV', 'backup PUT failed: $e');
      return false;
    }
    for (var hop = 0; hop < 2 && _isRedirect(reply.statusCode); hop++) {
      final location = reply.headers['location'];
      if (location == null || location.isEmpty) break;
      final Uri target;
      try {
        target = config.resolveLocation(location, uri);
        WebDavApi.ensureSafeRedirect(uri, target);
      } catch (e) {
        // 不安全的重定向（跨域降级、公网明文、带凭据）必须当成上传失败，
        // 不能把异常抛出去把调用方的备份流程打断。
        LogUtils.loge('WEBDAV', 'backup PUT redirect rejected: $e');
        return false;
      }
      uri = target;
      try {
        reply = await _send(uri, origin, api, body);
      } catch (e) {
        if (e is! WebDavException) WebDavNetwork.noteServerUnreachable();
        LogUtils.loge('WEBDAV', 'backup PUT (redirect) failed: $e');
        return false;
      }
    }
    final status = reply.statusCode;
    final ok = status == 200 || status == 201 || status == 204;
    if (!ok) LogUtils.loge('WEBDAV', 'backup PUT status=$status');
    return ok;
  }

  Future<http.Response> _send(Uri uri, Uri origin, WebDavApi api, String body) async {
    final request = http.Request('PUT', uri)
      ..headers.addAll(_sameOrigin(uri, origin) ? api.authHeaders : const <String, String>{})
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..followRedirects = false
      ..body = body;
    final streamed = await WebDavApi.sharedClient.send(request).timeout(WebDavApi.timeout);
    // 能拿到响应头就说明服务器可达：刷新网络可达性，别让之前某次超时留下的
    // 「不可达」状态把缓存下载一直挡着。
    WebDavNetwork.noteServerReachable();
    try {
      return await http.Response.fromStream(streamed).timeout(WebDavApi.timeout);
    } finally {
      WebDavApi.closeBody(streamed);
    }
  }

  @override
  Future<String?> get(WebDavConfig config, String path) async {
    final api = WebDavApi(config);
    try {
      final response = await api.getWithRedirects(path);
      if (response.statusCode != 200) {
        WebDavApi.closeBody(response);
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(WebDavApi.timeout)) {
        builder.add(chunk);
        if (builder.length > WebDavProgressBackup.maxBytes) {
          WebDavApi.closeBody(response);
          return null;
        }
      }
      return utf8.decode(builder.takeBytes(), allowMalformed: true);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'backup GET failed: $e');
      return null;
    }
  }

  static bool _isRedirect(int status) => status == 301 || status == 302 || status == 307 || status == 308;

  static bool _sameOrigin(Uri a, Uri b) => a.scheme == b.scheme && a.host == b.host && a.port == b.port;
}
