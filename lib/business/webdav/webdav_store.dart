import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/widgets.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:path_provider/path_provider.dart';

/// WebDAV 的本地持久化：服务器配置、收听进度、最近播放、封面位置、书架扫描结果。
/// 全部走全局 SharedPreferences。
class WebDavStore {
  WebDavStore._();

  /// 配置发生过任何变化（保存/断开/迁移）。首屏网关监听它决定显示书架还是配置页。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static const String _keyConfig = 'webdav_config';
  static const String _progressPrefix = 'webdav_progress_';
  static const String _keyLastPlaying = 'webdav_last_playing';
  static const String _keyShelf = 'webdav_shelf';
  static const String _coverPrefix = 'webdav_cover_';
  static const String _keySleepStop = 'webdav_sleep_stop';

  /// 没勾「记住密码」时密码不落盘，但流媒体每次请求都要用它，所以本次运行期留在内存里。
  static String _sessionPassword = '';

  // ------------------------------------------------------------ 服务器配置

  static Future<bool> saveConfig(WebDavConfig config) async {
    revision.value++;
    var passwordStored = true;
    if (config.rememberPassword && config.password.isNotEmpty) {
      // 勾了记住密码：进安全存储（iOS 钥匙串），配置文件里只留空串。
      passwordStored = await SecureStore.write(SecureStore.webdavPassword, config.password);
    } else {
      // 不记住：连安全存储里的旧密码一起清掉，别留死凭据。
      await SecureStore.delete(SecureStore.webdavPassword);
    }
    if (config.password.isNotEmpty) {
      _sessionPassword = config.password;
    } else {
      // 没填密码（没勾「记住密码」）：只有服务器和账号都没换，才沿用本次运行期记住的那个。
      // 换了服务器还带旧密码过去，等于把密码发给了别人。
      final previous = loadConfig();
      final sameAccount = previous != null &&
          previous.scheme == config.scheme &&
          previous.displayHost == config.displayHost &&
          previous.rootPath == config.rootPath &&
          previous.username == config.username;
      if (!sameAccount) _sessionPassword = '';
    }
    await SPUtils.prefs?.setString(_keyConfig, jsonEncode(config.toJson()));
    return passwordStored;
  }

  /// 老版本把密码明文存在配置 JSON 里：搬进安全存储，配置文件里的密码清空。main() 里调一次。
  static Future<void> migrateLegacyPassword() async {
    final json = SPUtils.prefs?.getString(_keyConfig);
    if (json == null || json.isEmpty) return;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return;
      final password = (decoded['password'] ?? '') as String;
      if (password.isEmpty) return;
      if (decoded['rememberPassword'] == true) {
        // 钥匙串写失败（锁屏中迁移、磁盘满等）：明文留在配置 JSON 里，
        // 下次启动再试；这会儿就清掉等于把唯一一份密码弄丢。
        final stored = await SecureStore.write(SecureStore.webdavPassword, password);
        if (!stored) {
          LogUtils.loge('WEBDAV', 'migrate legacy password: secure store write failed, keep plaintext for retry');
          return;
        }
      }
      // 写进安全存储成功，或用户本来就没勾「记住密码」：配置 JSON 里的明文清空。
      decoded['password'] = '';
      await SPUtils.prefs?.setString(_keyConfig, jsonEncode(decoded));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate legacy config password failed: $e');
    }
  }

  static WebDavConfig? loadConfig() {
    final json = SPUtils.prefs?.getString(_keyConfig);
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      var config = WebDavConfig.fromJson(Map<String, dynamic>.from(decoded));
      if (config.host.trim().isEmpty) return null;
      if (config.password.isEmpty && config.rememberPassword) {
        final stored = SecureStore.read(SecureStore.webdavPassword);
        if (stored != null && stored.isNotEmpty) {
          config = WebDavConfig(
            scheme: config.scheme,
            host: config.host,
            port: config.port,
            rootPath: config.rootPath,
            username: config.username,
            password: stored,
            rememberPassword: true,
          );
        }
      }
      if (config.password.isEmpty && _sessionPassword.isNotEmpty) {
        config = WebDavConfig(
          scheme: config.scheme,
          host: config.host,
          port: config.port,
          rootPath: config.rootPath,
          username: config.username,
          password: _sessionPassword,
          rememberPassword: false,
        );
      }
      return config;
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearConfig() async {
    revision.value++;
    _sessionPassword = '';
    await SecureStore.delete(SecureStore.webdavPassword);
    SPUtils.prefs?.remove(_keyConfig);
  }

  // ---------------------------------------------------------------- 进度

  /// 排队的进度写盘（保序）。每笔写完才轮到下一笔，flushWrites 能等到全部落盘。
  static Future<void> _progressWrites = Future<void>.value();

  static void saveProgress(WebDavProgress progress) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = '$_progressPrefix${progress.bookPath}';
    final value = jsonEncode(progress.toJson());
    // fire-and-forget 改为链式排队：调用方照旧不同步等待，但退后台时能
    // 通过 [flushWrites] 把没写完的进度真正落盘再走。
    _progressWrites = _progressWrites.then((_) async {
      try {
        await prefs.setString(key, value);
      } catch (e) {
        LogUtils.loge('WEBDAV', 'save progress failed: $e');
      }
    });
  }

  /// 等所有排队的进度写盘完成（退后台/被系统回收前调用）。
  static Future<void> flushWrites() => _progressWrites;

  static WebDavProgress? loadProgress(String bookPath) {
    final json = SPUtils.prefs?.getString('$_progressPrefix$bookPath');
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      return WebDavProgress.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  static void clearProgress(String bookPath) {
    // 清除也挂进 saveProgress 同一条串行链：保证在既有排队写入之后执行，
    // 不会被随后才落盘的写入「复活」；flushWrites 同样能等到它完成。
    _progressWrites = _progressWrites.then((_) async {
      try {
        await SPUtils.prefs?.remove('$_progressPrefix$bookPath');
      } catch (e) {
        LogUtils.loge('WEBDAV', 'clear progress failed: $e');
      }
    });
  }

  /// 所有存过进度的书（新的在前）。「听完的书」用：`isFinished` 的就是听过的。
  static List<WebDavProgress> loadAllProgress() {
    final result = <WebDavProgress>[];
    for (final key in SPUtils.prefs?.getKeys() ?? const <String>{}) {
      if (!key.startsWith(_progressPrefix)) continue;
      final json = SPUtils.prefs?.getString(key);
      if (json == null || json.isEmpty) continue;
      try {
        final decoded = jsonDecode(json);
        if (decoded is! Map) continue;
        result.add(WebDavProgress.fromJson(Map<String, dynamic>.from(decoded)));
      } catch (_) {}
    }
    result.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return result;
  }

  // ------------------------------------------------------------ 置顶

  static const String _keyFavorites = 'webdav_favorites';

  /// 置顶的书，最新收藏的在前。书架最上面单独一个「置顶」分区。
  static List<String> loadFavorites() {
    final json = SPUtils.prefs?.getString(_keyFavorites);
    if (json == null || json.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List) return <String>[];
      return [for (final item in decoded) if (item is String && item.isNotEmpty) item];
    } catch (_) {
      return <String>[];
    }
  }

  /// 收藏/取消收藏。返回收藏后的状态（true=已置顶）。
  static bool toggleFavorite(String bookPath) {
    final favorites = loadFavorites();
    if (favorites.remove(bookPath)) {
      SPUtils.prefs?.setString(_keyFavorites, jsonEncode(favorites));
      return false;
    }
    favorites.insert(0, bookPath);
    SPUtils.prefs?.setString(_keyFavorites, jsonEncode(favorites));
    return true;
  }

  // ------------------------------------------------------------ 自定义封面

  /// 用户亲手选的封面。这是用户数据，放 Documents（不进系统可回收的缓存目录）。
  /// 书架/详情/通知栏的封面都以它为最高优先级。
  static Future<Directory> _customCoverDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}${Platform.pathSeparator}custom_covers');
  }

  static String _customCoverKey(String bookPath) => WebDavApi.djb2Hex(bookPath);

  static int _customCoverVersion(String bookPath) =>
      SPUtils.prefs?.getInt('webdav_custom_cover_rev_${WebDavApi.djb2Hex(bookPath)}') ?? 0;

  /// 当前自定义封面的版本号（BookCover 用它感知「刚换了封面」）。
  static int customCoverVersionOf(String bookPath) => _customCoverVersion(bookPath);

  /// 存用户选的封面。返回存下来的文件路径（失败 null）。
  static Future<String?> saveCustomCover(String bookPath, String sourcePath) async {
    try {
      final dir = await _customCoverDir();
      if (!await dir.exists()) await dir.create(recursive: true);
      final ext = sourcePath.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
      final key = _customCoverKey(bookPath);
      final target = File('${dir.path}${Platform.pathSeparator}$key.$ext');
      // 换了格式的话把旧的那份清掉，免得 load 时探到旧图。
      final other = File('${dir.path}${Platform.pathSeparator}$key.${ext == 'png' ? 'jpg' : 'png'}');
      if (await other.exists()) await other.delete();
      await File(sourcePath).copy(target.path);
      await SPUtils.prefs?.setInt('webdav_custom_cover_rev_${WebDavApi.djb2Hex(bookPath)}',
          _customCoverVersion(bookPath) + 1);
      return target.path;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'saveCustomCover failed: $e');
      return null;
    }
  }

  /// 用户自定义的封面文件；没设过返回 null。
  static Future<String?> loadCustomCover(String bookPath) async {
    final dir = await _customCoverDir();
    for (final ext in const ['png', 'jpg']) {
      final file = File('${dir.path}${Platform.pathSeparator}${_customCoverKey(bookPath)}.$ext');
      if (await file.exists()) return file.path;
    }
    return null;
  }

  static Future<void> clearCustomCover(String bookPath) async {
    try {
      final dir = await _customCoverDir();
      for (final ext in const ['png', 'jpg']) {
        final file = File('${dir.path}${Platform.pathSeparator}${_customCoverKey(bookPath)}.$ext');
        if (await file.exists()) await file.delete();
      }
      await SPUtils.prefs?.setInt('webdav_custom_cover_rev_${WebDavApi.djb2Hex(bookPath)}',
          _customCoverVersion(bookPath) + 1);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'clearCustomCover failed: $e');
    }
  }

  // ------------------------------------------------------------ 最近播放

  static void saveLastPlaying({required String bookPath, required String bookName}) {
    SPUtils.prefs?.setString(
      _keyLastPlaying,
      jsonEncode({
        'bookPath': bookPath,
        'bookName': bookName,
        'updatedAt': DateTime.now().toIso8601String(),
      }),
    );
  }

  /// 返回 `{bookPath, bookName}`；没有记录时为 null。
  static Map<String, String>? loadLastPlaying() {
    final json = SPUtils.prefs?.getString(_keyLastPlaying);
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      final bookPath = (decoded['bookPath'] ?? '') as String;
      if (bookPath.isEmpty) return null;
      return {
        'bookPath': bookPath,
        'bookName': (decoded['bookName'] ?? '') as String,
      };
    } catch (_) {
      return null;
    }
  }

  static void clearLastPlaying() {
    SPUtils.prefs?.remove(_keyLastPlaying);
  }

  // ------------------------------------------------------ 睡眠定时停止

  /// 睡眠定时停下时记一笔：停在哪儿、定时是从哪儿开始的。只有最近这一次。
  static void saveSleepStop(WebDavSleepStop stop) {
    SPUtils.prefs?.setString(_keySleepStop, jsonEncode(stop.toJson()));
  }

  static WebDavSleepStop? loadSleepStop() {
    final json = SPUtils.prefs?.getString(_keySleepStop);
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSleepStop.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  static void clearSleepStop() {
    SPUtils.prefs?.remove(_keySleepStop);
  }

  // ---------------------------------------------------------- 跳过片头片尾

  static const String _skipPrefix = 'webdav_skip_';

  /// 某本书的「跳过片头片尾」设置；没设置过返回 null。
  static WebDavSkipSettings? loadSkip(String bookKey) {
    final json = SPUtils.prefs?.getString('$_skipPrefix$bookKey');
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSkipSettings.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  /// 两个开关都关着时直接清掉这条记录，不留死数据。
  static void saveSkip(String bookKey, WebDavSkipSettings settings) {
    if (settings.isEmpty) {
      clearSkip(bookKey);
      return;
    }
    SPUtils.prefs?.setString('$_skipPrefix$bookKey', jsonEncode(settings.toJson()));
  }

  static void clearSkip(String bookKey) => SPUtils.prefs?.remove('$_skipPrefix$bookKey');

  // ---------------------------------------------------------- 封面位置

  /// 记住某本书目录里封面文件的路径，之后书架直接取图，不用再列一次目录。
  /// 已确认书目录里没有封面图时存这个值，免得每次都去列目录。
  static const String noCover = '-';

  static void saveCoverHref(String bookPath, String hrefPath) {
    SPUtils.prefs?.setString('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}', hrefPath);
  }

  static String? loadCoverHref(String bookPath) {
    final href = SPUtils.prefs?.getString('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}');
    return href == null || href.isEmpty ? null : href;
  }

  static void clearCoverHref(String bookPath) {
    SPUtils.prefs?.remove('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}');
  }

  // -------------------------------------------------------- 书架扫描结果

  static void saveShelf(String json) {
    SPUtils.prefs?.setString(_keyShelf, json);
  }

  static String? loadShelf() {
    final json = SPUtils.prefs?.getString(_keyShelf);
    return json == null || json.isEmpty ? null : json;
  }

  static void clearShelf() {
    SPUtils.prefs?.remove(_keyShelf);
  }

  // ---------------------------------------------------------- 分类与标签

  static const String _keyCustomCategories = 'webdav_custom_categories';
  static const String _keyBookCategoryMap = 'webdav_book_category_map';
  static const String _keyBookTagMap = 'webdav_book_tag_map';

  /// 9 个预设分类的稳定 key（显示名走 i18n `webdav.category_<key>`）。
  /// 存储里只落 key，语言切换时显示名自动跟随。
  static const List<String> presetCategoryKeys = <String>[
    'fantasy_cultivation',
    'urban_romance',
    'wuxia_xianxia',
    'mystery_detective',
    'history_military',
    'scifi_future',
    'horror_supernatural',
    'classic_literature',
    'others',
  ];

  /// 分类标识的显示名：预设 key 走 i18n，自定义分类名原样返回。
  static String categoryLabel(String id, BuildContext context) {
    if (presetCategoryKeys.contains(id)) {
      return 'webdav.category_$id'.tr();
    }
    return id;
  }

  /// 用户自己创建的自定义分类名（顺序保留）。
  static List<String> loadCustomCategories() {
    final names = SPUtils.prefs?.getStringList(_keyCustomCategories);
    return names == null ? <String>[] : List<String>.from(names);
  }

  /// 新建自定义分类：名称去空白后非空、且不与预设 key / 既有自定义重名。
  /// 成功返回 true，非法或已存在返回 false。
  static bool addCustomCategory(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    final existing = loadCustomCategories();
    if (presetCategoryKeys.contains(trimmed) || existing.contains(trimmed)) {
      return false;
    }
    existing.add(trimmed);
    SPUtils.prefs?.setStringList(_keyCustomCategories, existing);
    return true;
  }

  /// 分类/标签 map 里书的键：书路径的稳定 hash（Dart hashCode 每次启动不同，不能用）。
  static String _bookKey(String bookPath) => WebDavApi.djb2Hex(bookPath);

  static Map<String, String> _loadCategoryMap() {
    final json = SPUtils.prefs?.getString(_keyBookCategoryMap);
    if (json == null || json.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return <String, String>{};
      final result = <String, String>{};
      decoded.forEach((key, value) {
        if (key is String && value is String && value.isNotEmpty) {
          result[key] = value;
        }
      });
      return result;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load category map failed: $e');
      return <String, String>{};
    }
  }

  static void _saveCategoryMap(Map<String, String> map) {
    SPUtils.prefs?.setString(_keyBookCategoryMap, jsonEncode(map));
  }

  /// 书的分类标识（预设 key 或自定义名）；未分类返回 null。
  static String? categoryOf(String bookPath) {
    return _loadCategoryMap()[_bookKey(bookPath)];
  }

  /// 设置书的分类（单选）。[id] 传 null 清除分类（回到未分类）。
  static void setBookCategory(String bookPath, String? id) {
    final map = _loadCategoryMap();
    final key = _bookKey(bookPath);
    if (id == null || id.isEmpty) {
      map.remove(key);
    } else {
      map[key] = id;
    }
    _saveCategoryMap(map);
  }

  /// 书的自定义标签；没设过返回空列表。
  static List<String> tagsOf(String bookPath) {
    final json = SPUtils.prefs?.getString(_keyBookTagMap);
    if (json == null || json.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return <String>[];
      final value = decoded[_bookKey(bookPath)];
      if (value is! List) return <String>[];
      return [
        for (final item in value)
          if (item is String && item.trim().isNotEmpty) item
      ];
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load book tags failed: $e');
      return <String>[];
    }
  }

  /// 保存书的标签（空列表 = 清除标签）。
  static void setBookTags(String bookPath, List<String> tags) {
    final json = SPUtils.prefs?.getString(_keyBookTagMap);
    var map = <String, dynamic>{};
    if (json != null && json.isNotEmpty) {
      try {
        final decoded = jsonDecode(json);
        if (decoded is Map) map = Map<String, dynamic>.from(decoded);
      } catch (e) {
        LogUtils.loge('WEBDAV', 'parse tag map failed: $e');
      }
    }
    final key = _bookKey(bookPath);
    if (tags.isEmpty) {
      map.remove(key);
    } else {
      map[key] = tags;
    }
    SPUtils.prefs?.setString(_keyBookTagMap, jsonEncode(map));
  }
}
