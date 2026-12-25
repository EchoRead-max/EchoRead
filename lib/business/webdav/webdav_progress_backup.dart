import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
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
    return jsonEncode({
      'v': 1,
      'at': DateTime.now().toIso8601String(),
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
    });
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
      if (previous != null) await previous;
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
        return merge(data);
      });

  /// 恢复入口：与自动备份互斥（等在前面的操作收尾；合并期间挂占位任务——
  /// 暂停触发的自动备份会复用占位符空转，不会并发 dump+PUT 把半恢复状态
  /// 写回服务器）。备份页不要裸调 [merge]。
  static Future<WebDavRestoreResult> mergeExclusive(WebDavBackupData data) =>
      _exclusive(() => Future<WebDavRestoreResult>.sync(() => merge(data)));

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
    return result;
  }

  /// main() 里调一次：暂停播放时自动备份（一天最多一次，自动下载放行的网络）。
  static void init(AudioPlayer player) {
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
      if (WebDavNetwork.isOffline || !WebDavNetwork.allowsAutoDownload()) return;
      final config = WebDavStore.loadConfig();
      if (config == null) return;
      final last = SPUtils.prefs?.getInt(_lastKeyFor(WebDavApi.scopeKeyOf(config))) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - last < autoInterval.inMilliseconds) return;
      await backupNow(config);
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
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    for (final key in prefs.getKeys().where((key) => key.startsWith(_keyLastBackupAt)).toList()) {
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
  static void saveFavorites(List<String> favorites) {
    final value = jsonEncode(favorites);
    SPUtils.prefs?.setString(WebDavStore.scopedRecordKey(_keyFavorites), value);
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
  });

  final String at;
  final List<WebDavProgress> progress;
  final List<String> favorites;
  final List<WebDavBackupBook> books;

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
    return WebDavBackupData(
      at: at is String ? at : '',
      progress: progress,
      favorites: favorites,
      books: books,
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
  String at = '';

  bool get isEmpty => progressApplied == 0 && favoritesAdded == 0 && metaFilled == 0 && categoriesFilled == 0 && tagsFilled == 0;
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
    // PUT 的重定向自己跟（http 包只对 GET/HEAD 自动跟）；跳到别的来源不带密码，
    // HTTPS 绝不降到 HTTP。
    http.Response reply;
    try {
      reply = await _send(uri, origin, api, body);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'backup PUT failed: $e');
      return false;
    }
    for (var hop = 0; hop < 2 && _isRedirect(reply.statusCode); hop++) {
      final location = reply.headers['location'];
      if (location == null || location.isEmpty) break;
      final target = config.resolveLocation(location, uri);
      WebDavApi.ensureSafeRedirect(uri, target);
      uri = target;
      try {
        reply = await _send(uri, origin, api, body);
      } catch (e) {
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
