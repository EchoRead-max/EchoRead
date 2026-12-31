import 'dart:async';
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

  /// 上一次 [saveConfig] 是否没能把旧密码从安全存储里清掉。界面据此提示，
  /// 不能只显示「已保存」而把旧凭据留在系统里。
  static bool lastCredentialCleanupFailed = false;

  /// 上一次 [saveConfig] 是否因为新密码写不进安全存储而放弃。这时配置没写
  /// （[lastConfigWriteFailed] 也为 true）；单独标出来是为了让界面把原因说准：
  /// 是钥匙串不可用，不是本机存储写不进去。
  static bool lastCredentialWriteFailed = false;

  /// 上一次 [saveConfig] 的配置 JSON 是否写盘失败。失败时不能通知界面「已保存」。
  static bool lastConfigWriteFailed = false;

  /// 上一次 [clearConfig] 是否没能把配置从本机存储里删掉。
  static bool lastConfigDeleteFailed = false;

  // ------------------------------------------------------------ 书库身份

  /// 当前配置的书库隔离键（服务器/端口/根路径/账号，见 [WebDavApi.scopeKeyOf]）。
  /// 没有配置时为 `''`，对应旧版本没有隔离的数据。
  ///
  /// 按配置原文缓存：配置一换（保存/断开/迁移），下次访问自动失效。
  static String _scopeRaw = '\u0000';
  static String _scopeValue = '';

  static String get currentScopeKey {
    final raw = SPUtils.prefs?.getString(_keyConfig) ?? '';
    if (raw == _scopeRaw) return _scopeValue;
    _scopeRaw = raw;
    _scopeValue = '';
    if (raw.isEmpty) return '';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final config = WebDavConfig.fromJson(Map<String, dynamic>.from(decoded));
        if (config.host.trim().isNotEmpty) {
          _scopeValue = WebDavApi.scopeKeyOf(config);
        }
      }
    } catch (_) {
      _scopeValue = '';
    }
    return _scopeValue;
  }

  /// 按书库隔离的键：`prefix + scope + '_' + key`。没有配置时保持旧键名。
  static String _scopedKey(String prefix, String key, [String? scope]) {
    final resolved = scope ?? currentScopeKey;
    return resolved.isEmpty ? '$prefix$key' : '$prefix${resolved}_$key';
  }

  /// 单条记录的键（书架、收藏、最近播放……）。
  static String _recordKey(String base, [String? scope]) {
    final resolved = scope ?? currentScopeKey;
    return resolved.isEmpty ? base : '${base}_$resolved';
  }

  /// key 是否已经带书库前缀（8 位十六进制 + 下划线）。书路径以 `/` 开头，
  /// 不会和这个形状撞上。
  static bool _hasScopePrefix(String key, String prefix) {
    if (!key.startsWith(prefix)) return false;
    final rest = key.substring(prefix.length);
    if (rest.length < 10 || rest[8] != '_') return false;
    for (var i = 0; i < 8; i++) {
      final c = rest.codeUnitAt(i);
      final isDigit = c >= 0x30 && c <= 0x39;
      final isLowerHex = c >= 0x61 && c <= 0x66;
      if (!isDigit && !isLowerHex) return false;
    }
    return true;
  }

  /// 先读隔离后的记录，读不到再兼容旧版本没隔离的那份，并搬到当前书库。
  ///
  /// 搬迁后删旧键：旧数据无法判断属于哪台服务器，只能归给当前配置；
  /// 留着的话，以后换服务器还会被当成新服务器自己的进度。
  static String? _readWithLegacy(String legacyKey, String scopedKey) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return null;
    final value = prefs.getString(scopedKey);
    if (value != null && value.isNotEmpty) return value;
    if (scopedKey == legacyKey) return null;
    final legacy = prefs.getString(legacyKey);
    if (legacy == null || legacy.isEmpty) return null;
    unawaited(_migrateValue(scopedKey, legacy, legacyKey));
    return legacy;
  }

  static Future<void> _migrateValue(String target, String value, String legacyKey) async {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    try {
      // 目标已经有非空数据：只清理旧键。目标为空串也视为没写过，必须重写。
      final existing = prefs.getString(target);
      if (existing == null || existing.isEmpty) {
        final wrote = await prefs.setString(target, value);
        if (!wrote) {
          // 新数据没落盘就删旧键 = 直接丢记录。留着旧键，下次再迁。
          LogUtils.loge('WEBDAV', 'migrate $legacyKey: write target failed, keep legacy');
          return;
        }
      }
      await prefs.remove(legacyKey);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate $legacyKey failed: $e');
    }
  }

  // ------------------------------------------------ 供书签/元数据/统计模块复用

  /// 单条记录的键（当前书库）：`base + '_' + scope`。没有配置时就是旧键名。
  static String scopedRecordKey(String baseKey) => _recordKey(baseKey);

  static Future<void> _persistString(String key, String value, String what) async {
    try {
      final ok = await SPUtils.prefs?.setString(key, value) ?? false;
      if (!ok) LogUtils.loge('WEBDAV', 'persist $what failed');
    } catch (e) {
      LogUtils.loge('WEBDAV', 'persist $what failed: $e');
    }
  }

  /// 读单条记录：先读当前书库，读不到再兼容旧版无隔离数据并搬过来。
  static String? readScopedRecord(String baseKey) => _readWithLegacy(baseKey, _recordKey(baseKey));

  /// 显式按某个书库读记录（不迁移旧数据）。切换服务器时结算旧段用：
  /// 此时 currentScopeKey 已经是新书库，读旧段必须指定旧 scope。
  static String? readScopedRecordAt(String baseKey, String scopeKey) =>
      SPUtils.prefs?.getString(_recordKey(baseKey, scopeKey));

  /// 显式写到某个书库（不删除旧版无隔离键）。切换服务器时结算旧段用。
  static void writeScopedRecordAt(String baseKey, String value, String scopeKey) {
    unawaited(_persistString(_recordKey(baseKey, scopeKey), value, baseKey));
  }

  static void writeScopedRecord(String baseKey, String value) {
    unawaited(_persistString(_recordKey(baseKey), value, baseKey));
  }

  static void removeScopedRecord(String baseKey) => _removeRecord(baseKey);

  /// bool 型记录（「自动匹配过了」这类标记），同样按书库隔离。
  static bool readScopedFlag(String baseKey) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return false;
    final key = _recordKey(baseKey);
    final value = prefs.getBool(key);
    if (value != null) return value;
    if (key == baseKey) return false;
    final legacy = prefs.getBool(baseKey) ?? false;
    if (legacy) {
      unawaited(prefs.setBool(key, true).then((ok) {
        if (ok) prefs.remove(baseKey);
      }, onError: (Object e) {
        // 迁移写失败不能变成未捕获异步异常：旧键还在，下次读仍能回退。
        LogUtils.loge('WEBDAV', 'migrate scoped flag failed: $e');
      }));
    }
    return legacy;
  }

  static void writeScopedFlag(String baseKey, bool value) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = _recordKey(baseKey);
    unawaited(prefs.setBool(key, value).then((ok) {
      if (ok && key != baseKey) prefs.remove(baseKey);
    }, onError: (Object e) {
      LogUtils.loge('WEBDAV', 'write scoped flag failed: $e');
    }));
  }

  // ------------------------------------------------------------ 服务器配置

  /// 测试用：替换配置 JSON 的写盘实现（模拟磁盘写失败）。
  @visibleForTesting
  static Future<bool> Function(String key, String value)? configWriteOverride;

  /// 测试用：替换配置 JSON 的删除实现（模拟删除失败）。
  @visibleForTesting
  static Future<bool> Function(String key)? configRemoveOverride;

  static Future<bool> _writeConfigJson(String value) async {
    final override = configWriteOverride;
    if (override != null) return override(_keyConfig, value);
    return SPUtils.prefs?.setString(_keyConfig, value) ?? false;
  }

  static Future<bool> _removeConfigJson() async {
    final override = configRemoveOverride;
    if (override != null) return override(_keyConfig);
    return SPUtils.prefs?.remove(_keyConfig) ?? false;
  }

  /// 把安全存储里的密码恢复到旧值（配置写失败时回滚用）。
  static Future<void> _restoreCredential(String? previous) async {
    try {
      final restored = previous == null || previous.isEmpty
          ? await SecureStore.delete(SecureStore.webdavPassword)
          : await SecureStore.write(SecureStore.webdavPassword, previous);
      if (!restored) LogUtils.loge('WEBDAV', 'restore previous credential failed');
    } catch (e) {
      LogUtils.loge('WEBDAV', 'restore previous credential failed: $e');
    }
  }

  /// 保存配置与密码作为一个事务（D14）：
  /// * 新密码进安全存储成功后才写配置；
  /// * 凭据写失败时不写配置；
  /// * 配置写失败时把安全存储与内存会话密码回滚到旧值；
  /// * revision 只在配置真正写成功后递增。
  static Future<bool> saveConfig(WebDavConfig config) async {
    // 先读旧配置：判断「没填密码时能不能沿用会话密码」必须看保存前的账号。
    final previous = _decodeConfig();
    // 旧凭据（安全存储里的密码）和旧会话密码：失败时回滚到这两个值。
    final previousCredential = SecureStore.read(SecureStore.webdavPassword);
    final previousSessionPassword = _sessionPassword;
    // 服务器/账号是否没变：决定「没填密码时能不能沿用会话密码」。
    final sameAccount = previous != null &&
        previous.scheme == config.scheme &&
        previous.displayHost == config.displayHost &&
        previous.rootPath == config.rootPath &&
        previous.username == config.username;
    lastCredentialCleanupFailed = false;
    lastCredentialWriteFailed = false;
    lastConfigWriteFailed = false;

    final wantsStoredPassword = config.rememberPassword && config.password.isNotEmpty;
    if (wantsStoredPassword) {
      // 勾了记住密码：进安全存储（iOS 钥匙串），配置文件里只留空串。
      final passwordStored = await SecureStore.write(SecureStore.webdavPassword, config.password);
      if (!passwordStored) {
        // 新密码没写进安全存储：配置也不能写，否则会留下「勾了记住密码但
        // 重启后没有密码」的坏配置。把缓存里的凭据恢复成旧值后放弃本次保存。
        await _restoreCredential(previousCredential);
        lastCredentialWriteFailed = true;
        lastConfigWriteFailed = true;
        LogUtils.loge('WEBDAV', 'save secure credential failed, config not written');
        return false;
      }
    } else {
      // 不记住：连安全存储里的旧密码一起清掉，别留死凭据。
      // 清不掉时仍写配置（用户明确关掉了记住密码），但要如实标记，界面不能
      // 显示「已保存」。配置里 rememberPassword 为 false，旧密码不会被读出来。
      final cleared = await SecureStore.delete(SecureStore.webdavPassword);
      if (!cleared) {
        // 旧密码没删掉，而新配置又要求「记住密码」但没填新密码：一旦落盘，
        // loadConfig 会把旧服务器的密码读出来发给新服务器。宁可保存失败，
        // 也不能把凭据串给另一台服务器。
        if (config.rememberPassword && config.password.isEmpty && !sameAccount) {
          lastConfigWriteFailed = true;
          LogUtils.loge('WEBDAV', 'old credential undeletable and new account has no password, config not written');
          return false;
        }
        lastCredentialCleanupFailed = true;
        LogUtils.loge('WEBDAV', 'old secure credential could not be removed');
      }
    }
    if (config.password.isNotEmpty) {
      _sessionPassword = config.password;
    } else if (!sameAccount) {
      // 没填密码（没勾「记住密码」）：只有服务器和账号都没换，才沿用本次运行期记住的那个。
      // 换了服务器还带旧密码过去，等于把密码发给了别人。
      _sessionPassword = '';
    }
    final wroteConfig = await _writeConfigJson(jsonEncode(config.toJson()));
    if (!wroteConfig) {
      // 配置没落盘：安全存储和会话密码都回滚到旧值，旧配置才能继续用。
      lastConfigWriteFailed = true;
      _sessionPassword = previousSessionPassword;
      await _restoreCredential(previousCredential);
      LogUtils.loge('WEBDAV', 'save config to preferences failed');
      return false;
    }
    // 配置真正落盘之后再通知界面：首屏网关收到通知会立刻 loadConfig()。
    // 先通知后写盘时，首次配置会读到空配置，界面停在配置页且不会再收到通知。
    revision.value++;
    // 走到这里配置一定落盘了；密码没写进安全存储的情况在上面已经 return false。
    return true;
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
      final cleared = await SPUtils.prefs?.setString(_keyConfig, jsonEncode(decoded)) ?? false;
      if (!cleared) {
        LogUtils.loge('WEBDAV', 'migrate legacy password: clear plaintext failed, retry next launch');
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate legacy config password failed: $e');
    }
  }

  /// 只读配置 JSON，不合并安全存储/会话密码。判断账号是否变化时用它。
  static WebDavConfig? _decodeConfig() {
    final json = SPUtils.prefs?.getString(_keyConfig);
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      final config = WebDavConfig.fromJson(Map<String, dynamic>.from(decoded));
      if (config.host.trim().isEmpty) return null;
      return config;
    } catch (_) {
      return null;
    }
  }

  static WebDavConfig? loadConfig() {
    var config = _decodeConfig();
    if (config == null) return null;
    // 存储里的配置可能来自旧版本或被写坏：用和表单同一套规则再验一遍，
    // 非法就当作没配置（首屏回配置页），别让 Uri 构造在运行期抛异常。
    final checked = WebDavConfig.fromInput(
      scheme: config.scheme,
      host: config.host,
      port: config.port > 0 ? '${config.port}' : '',
      rootPath: config.rootPath,
      username: config.username,
      password: config.password,
      rememberPassword: config.rememberPassword,
    ).config;
    if (checked == null) {
      LogUtils.loge('WEBDAV', 'stored config invalid, ask user to reconfigure');
      return null;
    }
    config = checked;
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
  }

  /// 断开连接。返回密码是否真的从安全存储里清除；配置一定会被删掉。
  ///
  /// 先删配置、成功后再清安全存储和会话密码（D14）：配置删除失败时旧配置
  /// 和本次会话密码都必须保留，下次启动还能继续用旧服务器。
  static Future<bool> clearConfig() async {
    lastConfigDeleteFailed = false;
    lastCredentialCleanupFailed = false;
    // 先删配置再通知：和 saveConfig 同理，不能让界面在删除完成前读到旧配置。
    final configRemoved = await _removeConfigJson();
    if (!configRemoved) {
      // 配置还在盘上：不能清密码、不能通知界面「已断开」，否则下次启动又连回旧服务器。
      lastConfigDeleteFailed = true;
      LogUtils.loge('WEBDAV', 'clear config from preferences failed');
      return false;
    }
    _sessionPassword = '';
    final passwordCleared = await SecureStore.delete(SecureStore.webdavPassword);
    if (!passwordCleared) {
      // 配置已经断开，但钥匙串/Keystore 里的旧密码可能还在：如实返回 false。
      lastCredentialCleanupFailed = true;
      LogUtils.loge('WEBDAV', 'clear secure credential failed');
    }
    revision.value++;
    return passwordCleared;
  }

  // ---------------------------------------------------------------- 进度

  /// 排队的进度写盘（保序）。每笔写完才轮到下一笔，flushWrites 能等到全部落盘。
  static Future<void> _progressWrites = Future<void>.value();

  /// 最近一次进度写盘是否失败（返回 false 或抛异常）。用于日志/诊断，
  /// 不能把「flushWrites 完成」当成「一定写成功」。
  static bool lastProgressWriteFailed = false;

  static void saveProgress(WebDavProgress progress, {String? scopeKey}) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = _scopedKey(_progressPrefix, progress.bookPath, scopeKey);
    final value = jsonEncode(progress.toJson());
    // fire-and-forget 改为链式排队：调用方照旧不同步等待，但退后台时能
    // 通过 [flushWrites] 把没写完的进度真正落盘再走。
    _progressWrites = _progressWrites.then((_) async {
      try {
        final wrote = await prefs.setString(key, value);
        lastProgressWriteFailed = !wrote;
        if (!wrote) LogUtils.loge('WEBDAV', 'save progress returned false for $key');
      } catch (e) {
        lastProgressWriteFailed = true;
        LogUtils.loge('WEBDAV', 'save progress failed: $e');
      }
    });
  }

  /// 等所有排队的进度写盘完成（退后台/被系统回收前调用）。
  static Future<void> flushWrites() => _progressWrites;

  static WebDavProgress? loadProgress(String bookPath, {String? scopeKey}) {
    final current = currentScopeKey;
    final scope = scopeKey ?? current;
    final key = _scopedKey(_progressPrefix, bookPath, scope);
    var json = SPUtils.prefs?.getString(key);
    // 只对「当前配置」做旧数据兼容：显式按别的书库读时绝不串读。
    if ((json == null || json.isEmpty) && scope == current) {
      json = _readWithLegacy('$_progressPrefix$bookPath', key);
    }
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      return WebDavProgress.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  static void clearProgress(String bookPath, {String? scopeKey}) {
    final current = currentScopeKey;
    final scope = scopeKey ?? current;
    final key = _scopedKey(_progressPrefix, bookPath, scope);
    // 清除也挂进 saveProgress 同一条串行链：保证在既有排队写入之后执行，
    // 不会被随后才落盘的写入「复活」；flushWrites 同样能等到它完成。
    _progressWrites = _progressWrites.then((_) async {
      try {
        final prefs = SPUtils.prefs;
        final removed = await prefs?.remove(key) ?? false;
        if (!removed) LogUtils.loge('WEBDAV', 'clear progress returned false for $key');
        if (scope == current) {
          final legacy = '$_progressPrefix$bookPath';
          if (legacy != key) await prefs?.remove(legacy);
        }
      } catch (e) {
        LogUtils.loge('WEBDAV', 'clear progress failed: $e');
      }
    });
  }

  /// 所有存过进度的书（新的在前）。「听完的书」用：`isFinished` 的就是听过的。
  static List<WebDavProgress> loadAllProgress({String? scopeKey}) {
    final current = currentScopeKey;
    final scope = scopeKey ?? current;
    final scopedPrefix = scope.isEmpty ? null : '$_progressPrefix${scope}_';
    final result = <WebDavProgress>[];
    for (final key in (SPUtils.prefs?.getKeys() ?? const <String>{}).toList()) {
      if (!key.startsWith(_progressPrefix)) continue;
      final isScoped = _hasScopePrefix(key, _progressPrefix);
      if (isScoped) {
        if (scopedPrefix == null || !key.startsWith(scopedPrefix)) continue;
      } else if (scope != current) {
        // 查别的书库时，旧格式数据不知道该属于谁，不能算进去。
        continue;
      }
      final json = SPUtils.prefs?.getString(key);
      if (json == null || json.isEmpty) continue;
      try {
        final decoded = jsonDecode(json);
        if (decoded is! Map) continue;
        result.add(WebDavProgress.fromJson(Map<String, dynamic>.from(decoded)));
        // 当前书库的旧格式数据：顺手搬进隔离命名空间，以后换服务器不会串读。
        if (!isScoped && scope.isNotEmpty) {
          final bookPath = key.substring(_progressPrefix.length);
          unawaited(_migrateValue(_scopedKey(_progressPrefix, bookPath, scope), json, key));
        }
      } catch (_) {}
    }
    result.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return result;
  }

  // ------------------------------------------------------------ 置顶

  static const String _keyFavorites = 'webdav_favorites';

  /// 置顶的书，最新收藏的在前。书架最上面单独一个「置顶」分区。
  static List<String> loadFavorites() {
    final json = _readWithLegacy(_keyFavorites, _recordKey(_keyFavorites));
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
    final key = _recordKey(_keyFavorites);
    final added = !favorites.remove(bookPath);
    if (added) favorites.insert(0, bookPath);
    // 走统一的持久化口子：写盘失败会记日志，且不会把异常抛成未捕获异步错误。
    unawaited(_persistString(key, jsonEncode(favorites), _keyFavorites));
    return added;
  }

  // ------------------------------------------------------------ 自定义封面

  /// 用户亲手选的封面。这是用户数据，放 Documents（不进系统可回收的缓存目录）。
  /// 书架/详情/通知栏的封面都以它为最高优先级。
  ///
  /// 按书库分目录：两台服务器都有 /Books/三国演义 时，各自的封面不会互相覆盖。
  static Future<Directory> _customCoverBaseDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}${Platform.pathSeparator}custom_covers');
  }

  static Future<Directory> _customCoverDir([String? scopeKey]) async {
    final base = await _customCoverBaseDir();
    final scope = scopeKey ?? currentScopeKey;
    return scope.isEmpty ? base : Directory('${base.path}${Platform.pathSeparator}$scope');
  }

  static String _customCoverKey(String bookPath) => WebDavApi.djb2Hex(bookPath);

  static String _customCoverRevKey(String bookPath, [String? scopeKey]) =>
      _scopedKey('webdav_custom_cover_rev_', _customCoverKey(bookPath), scopeKey);

  static int _customCoverVersion(String bookPath, [String? scopeKey]) =>
      SPUtils.prefs?.getInt(_customCoverRevKey(bookPath, scopeKey)) ?? 0;

  /// 当前自定义封面的版本号（BookCover 用它感知「刚换了封面」）。
  static int customCoverVersionOf(String bookPath, {String? scopeKey}) =>
      _customCoverVersion(bookPath, scopeKey);

  static String _customCoverAutoKey(String bookPath, [String? scopeKey]) =>
      _scopedKey('webdav_custom_cover_auto_', _customCoverKey(bookPath), scopeKey);

  /// 这份自定义封面是不是「自动生成的矢量书封兜底」（区别于用户亲手挑的图）。
  /// 自动矢量图只是美化过的占位，不能挡住书目录里真正的封面。
  static bool isAutoCustomCover(String bookPath, {String? scopeKey}) =>
      SPUtils.prefs?.getBool(_customCoverAutoKey(bookPath, scopeKey)) ?? false;

  /// 存自定义封面。返回存下来的文件路径（失败 null）。
  /// [scopeKey] 不传时写当前书库；非当前书库的书必须显式传，否则读时按它自己的
  /// 书库目录去找（loadCustomCover），会读不到这份封面。
  /// [autoGenerated] 仅自动矢量书封兜底传 true；用户手动选图走默认 false 并清除自动标记。
  static Future<String?> saveCustomCover(
    String bookPath,
    String sourcePath, {
    String? scopeKey,
    bool autoGenerated = false,
  }) async {
    try {
      final dir = await _customCoverDir(scopeKey);
      if (!await dir.exists()) await dir.create(recursive: true);
      final ext = sourcePath.toLowerCase().endsWith('.png') ? 'png' : 'jpg';
      final key = _customCoverKey(bookPath);
      final target = File('${dir.path}${Platform.pathSeparator}$key.$ext');
      // 换了格式的话把旧的那份清掉，免得 load 时探到旧图。
      final other = File('${dir.path}${Platform.pathSeparator}$key.${ext == 'png' ? 'jpg' : 'png'}');
      if (await other.exists()) await other.delete();
      // 原子落盘（tmp+rename）：直接 copy 覆盖写到一半被杀会留下半截图，
      // loadCustomCover 只看 exists()，坏图会被当有效封面用。
      final tmp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
      await File(sourcePath).copy(tmp.path);
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
      // 旧版没有书库子目录：搬到当前书库后把旧图删掉，免得以后串到别的服务器。
      final legacyDir = await _customCoverBaseDir();
      if (legacyDir.path != dir.path) {
        for (final oldExt in const ['png', 'jpg']) {
          final legacy = File('${legacyDir.path}${Platform.pathSeparator}$key.$oldExt');
          if (await legacy.exists()) await legacy.delete();
        }
      }
      await SPUtils.prefs?.setInt(_customCoverRevKey(bookPath, scopeKey), _customCoverVersion(bookPath, scopeKey) + 1);
      if (autoGenerated) {
        await SPUtils.prefs?.setBool(_customCoverAutoKey(bookPath, scopeKey), true);
      } else {
        await SPUtils.prefs?.remove(_customCoverAutoKey(bookPath, scopeKey));
      }
      return target.path;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'saveCustomCover failed: $e');
      return null;
    }
  }

  /// 用户自定义的封面文件；没设过返回 null。
  static Future<String?> loadCustomCover(String bookPath, {String? scopeKey}) async {
    try {
      final key = _customCoverKey(bookPath);
      final dir = await _customCoverDir(scopeKey);
      for (final ext in const ['png', 'jpg']) {
        final file = File('${dir.path}${Platform.pathSeparator}$key.$ext');
        if (await file.exists()) return file.path;
      }
      // 旧版封面平铺在 custom_covers 下：兼容读一次（仅当前书库）。
      if (scopeKey != null && scopeKey != currentScopeKey) return null;
      final legacyDir = await _customCoverBaseDir();
      if (legacyDir.path == dir.path) return null;
      for (final ext in const ['png', 'jpg']) {
        final file = File('${legacyDir.path}${Platform.pathSeparator}$key.$ext');
        if (await file.exists()) return file.path;
      }
      return null;
    } catch (e) {
      // 目录解析失败（平台通道未就绪等）不能拖垮播放/书架：按没有自定义封面处理。
      LogUtils.loge('WEBDAV', 'loadCustomCover failed: $e');
      return null;
    }
  }

  static Future<void> clearCustomCover(String bookPath, {String? scopeKey}) async {
    try {
      final key = _customCoverKey(bookPath);
      final dirs = <Directory>[await _customCoverDir(scopeKey)];
      final legacyDir = await _customCoverBaseDir();
      if (legacyDir.path != dirs.first.path) dirs.add(legacyDir);
      for (final dir in dirs) {
        for (final ext in const ['png', 'jpg']) {
          final file = File('${dir.path}${Platform.pathSeparator}$key.$ext');
          if (await file.exists()) await file.delete();
        }
      }
      await SPUtils.prefs?.setInt(_customCoverRevKey(bookPath, scopeKey), _customCoverVersion(bookPath, scopeKey) + 1);
      await SPUtils.prefs?.remove(_customCoverAutoKey(bookPath, scopeKey));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'clearCustomCover failed: $e');
    }
  }

  // ------------------------------------------------------------ 最近播放

  static void _removeRecord(String base) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    prefs.remove(_recordKey(base));
    prefs.remove(base);
  }

  static void saveLastPlaying({required String bookPath, required String bookName}) {
    // 百度网盘也有自己的「上次在听」记录（baidu_last_playing）：两侧互斥，
    // 最后播放的源说了算。不清掉旧记录的话，先听百度再听 WebDAV，重启会
    // 被 main 的百度分流抢先恢复成百度那本旧书。
    unawaited(SPUtils.prefs?.remove('baidu_last_playing'));
    unawaited(_persistString(
      _recordKey(_keyLastPlaying),
      jsonEncode({
        'bookPath': bookPath,
        'bookName': bookName,
        'updatedAt': DateTime.now().toIso8601String(),
      }),
      _keyLastPlaying,
    ));
  }

  /// 返回 `{bookPath, bookName}`；没有记录时为 null。
  static Map<String, String>? loadLastPlaying() {
    final json = _readWithLegacy(_keyLastPlaying, _recordKey(_keyLastPlaying));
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
    _removeRecord(_keyLastPlaying);
  }

  // ------------------------------------------------------ 睡眠定时停止

  /// 睡眠定时停下时记一笔：停在哪儿、定时是从哪儿开始的。只有最近这一次。
  static void saveSleepStop(WebDavSleepStop stop) {
    unawaited(_persistString(_recordKey(_keySleepStop), jsonEncode(stop.toJson()), _keySleepStop));
  }

  static WebDavSleepStop? loadSleepStop() {
    final json = _readWithLegacy(_keySleepStop, _recordKey(_keySleepStop));
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSleepStop.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  static void clearSleepStop() {
    _removeRecord(_keySleepStop);
  }

  // ---------------------------------------------------------- 跳过片头片尾

  static const String _skipPrefix = 'webdav_skip_';

  /// 「跳过片头片尾」设置的版本号。播放器每集读一次设置，改完设置要立刻失效。
  static int skipSettingsRevision = 0;

  /// 某本书的「跳过片头片尾」设置；没设置过返回 null。
  /// [scopeKey] 不传时按当前书库；播上一台服务器的书时要显式传它的书库。
  static WebDavSkipSettings? loadSkip(String bookKey, {String? scopeKey}) {
    final legacyKey = '$_skipPrefix$bookKey';
    final key = _scopedKey(_skipPrefix, bookKey, scopeKey);
    // 显式查别的书库时不能回退旧版平铺键：那份数据只可能属于当前书库，
    // 串过去会覆盖/迁移错服务器的跳过设置（与 loadProgress 同口径）。
    final explicitOther = scopeKey != null && scopeKey != currentScopeKey;
    final json = explicitOther ? SPUtils.prefs?.getString(key) : _readWithLegacy(legacyKey, key);
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSkipSettings.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  /// 两个开关都关着时直接清掉这条记录，不留死数据。
  static void saveSkip(String bookKey, WebDavSkipSettings settings, {String? scopeKey}) {
    if (settings.isEmpty) {
      clearSkip(bookKey, scopeKey: scopeKey);
      return;
    }
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final legacyKey = '$_skipPrefix$bookKey';
    final key = _scopedKey(_skipPrefix, bookKey, scopeKey);
    prefs.setString(key, jsonEncode(settings.toJson()));
    // 只迁移/清理当前书库的旧键：显式写别的书库时不能顺手删掉当前书库的旧设置；
    // 当前书库没有隔离键时 key 本身就是旧键，不能刚写完又删掉。
    if (key != legacyKey && (scopeKey == null || scopeKey == currentScopeKey)) prefs.remove(legacyKey);
    skipSettingsRevision++;
  }

  static void clearSkip(String bookKey, {String? scopeKey}) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = _scopedKey(_skipPrefix, bookKey, scopeKey);
    prefs.remove(key);
    if (scopeKey == null || scopeKey == currentScopeKey) prefs.remove('$_skipPrefix$bookKey');
    skipSettingsRevision++;
  }

  // ---------------------------------------------------------- 封面位置

  /// 记住某本书目录里封面文件的路径，之后书架直接取图，不用再列一次目录。
  /// 已确认书目录里没有封面图时存这个值，免得每次都去列目录。
  static const String noCover = '-';

  static String _coverHrefKey(String bookPath, [String? scopeKey]) =>
      _scopedKey(_coverPrefix, WebDavApi.djb2Hex(bookPath), scopeKey);

  static String _legacyCoverHrefKey(String bookPath) =>
      '$_coverPrefix${WebDavApi.djb2Hex(bookPath)}';

  /// `noCover` 负缓存有效期：目录里现在没封面不代表永远没有（用户可能刚往
  /// NAS 里传了 cover.jpg）。过期后下次用到自动重新列一次目录。
  static const Duration noCoverRetryInterval = Duration(hours: 6);

  static String _coverHrefAtKey(String bookPath, [String? scopeKey]) =>
      _scopedKey('webdav_cover_at_', WebDavApi.djb2Hex(bookPath), scopeKey);

  static void saveCoverHref(String bookPath, String hrefPath, {String? scopeKey}) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = _coverHrefKey(bookPath, scopeKey);
    final legacy = _legacyCoverHrefKey(bookPath);
    prefs.setString(key, hrefPath);
    prefs.setInt(_coverHrefAtKey(bookPath, scopeKey), DateTime.now().millisecondsSinceEpoch);
    if (key != legacy && (scopeKey == null || scopeKey == currentScopeKey)) prefs.remove(legacy);
  }

  /// `noCover` 是否已过期（或来自没有时间戳的旧版本——旧存量一律立即重查，
  /// 否则被误记成无封面的书永远翻不了身）。非 `noCover` 值调用返回 false。
  static bool isNoCoverStale(String bookPath, {String? scopeKey}) {
    if (loadCoverHref(bookPath, scopeKey: scopeKey) != noCover) return false;
    final at = SPUtils.prefs?.getInt(_coverHrefAtKey(bookPath, scopeKey)) ?? 0;
    if (at <= 0) return true;
    return DateTime.now().millisecondsSinceEpoch - at >= noCoverRetryInterval.inMilliseconds;
  }

  /// 清掉某个书库已记住的「无封面」负缓存标记（用户下拉刷新书架时调用），
  /// 下次 `BookCover` 重建会重新查一次书目录。返回清掉的书数。
  static int clearNoCoverMarks({String? scopeKey}) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return 0;
    final resolvedScope = scopeKey ?? currentScopeKey;
    final scopedPrefix = resolvedScope.isEmpty
        ? _coverPrefix
        : '$_coverPrefix${resolvedScope}_';
    var removed = 0;
    for (final k in prefs.getKeys().toList()) {
      final isMatch = resolvedScope.isEmpty
          ? k.startsWith(scopedPrefix) && !k.substring(scopedPrefix.length).contains('_')
          : k.startsWith(scopedPrefix);
      if (!isMatch) continue;
      if (prefs.get(k) is! String) continue;
      if (prefs.getString(k) == noCover) {
        prefs.remove(k);
        removed++;
      }
    }
    return removed;
  }

  static String? loadCoverHref(String bookPath, {String? scopeKey}) {
    final target = _coverHrefKey(bookPath, scopeKey);
    // 显式按别的书库读：只认那个书库，不串读旧版平铺数据。
    if (scopeKey != null && scopeKey != currentScopeKey) {
      final value = SPUtils.prefs?.getString(target);
      return value == null || value.isEmpty ? null : value;
    }
    final href = _readWithLegacy(_legacyCoverHrefKey(bookPath), target);
    return href == null || href.isEmpty ? null : href;
  }

  static void clearCoverHref(String bookPath, {String? scopeKey}) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    prefs.remove(_coverHrefKey(bookPath, scopeKey));
    prefs.remove(_coverHrefAtKey(bookPath, scopeKey));
    if (scopeKey == null || scopeKey == currentScopeKey) prefs.remove(_legacyCoverHrefKey(bookPath));
  }

  // -------------------------------------------------------- 书架扫描结果

  static void saveShelf(String json) {
    SPUtils.prefs?.setString(_recordKey(_keyShelf), json);
  }

  static String? loadShelf() {
    final json = _readWithLegacy(_keyShelf, _recordKey(_keyShelf));
    return json == null || json.isEmpty ? null : json;
  }

  static void clearShelf() {
    _removeRecord(_keyShelf);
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
  /// 带书库前缀：两台服务器的同名路径不会共用分类和标签。
  static String _bookKey(String bookPath) {
    final raw = WebDavApi.djb2Hex(bookPath);
    final scope = currentScopeKey;
    return scope.isEmpty ? raw : '${scope}_$raw';
  }

  static String _legacyBookKey(String bookPath) => WebDavApi.djb2Hex(bookPath);

  /// 分类表的解析缓存（键是 prefs 里的原始 JSON 原文）：分类筛选开着时每一本书
  /// 都会来问一次分类，没变就不重复 jsonDecode。
  static String? _categoryMapRaw;
  static Map<String, String> _categoryMapDecoded = const {};

  static Map<String, String> _loadCategoryMap() {
    final json = SPUtils.prefs?.getString(_keyBookCategoryMap);
    if (json != _categoryMapRaw) {
      _categoryMapRaw = json;
      _categoryMapDecoded = _decodeCategoryMap(json);
    }
    // 调用方会改这张表（读-改-写），不能把缓存实例交出去。
    return Map<String, String>.of(_categoryMapDecoded);
  }

  static Map<String, String> _decodeCategoryMap(String? json) {
    if (json == null || json.isEmpty) return const <String, String>{};
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return const <String, String>{};
      final result = <String, String>{};
      decoded.forEach((key, value) {
        if (key is String && value is String && value.isNotEmpty) {
          result[key] = value;
        }
      });
      return result;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load category map failed: $e');
      return const <String, String>{};
    }
  }

  static void _saveCategoryMap(Map<String, String> map) {
    unawaited(_persistString(_keyBookCategoryMap, jsonEncode(map), _keyBookCategoryMap));
  }

  /// 书的分类标识（预设 key 或自定义名）；未分类返回 null。
  static String? categoryOf(String bookPath) {
    final map = _loadCategoryMap();
    final key = _bookKey(bookPath);
    final value = map[key];
    if (value != null) return value;
    // 旧版没有书库前缀：首次读到当前书库时搬进隔离键。旧数据无法判断属于哪台
    // 服务器，只能归给当前配置——留在旧键上会被以后连上的每台服务器共用。
    final legacyKey = _legacyBookKey(bookPath);
    if (key == legacyKey) return null;
    final legacy = map[legacyKey];
    if (legacy == null) return null;
    map[key] = legacy;
    map.remove(legacyKey);
    _saveCategoryMap(map);
    return legacy;
  }

  /// 设置书的分类（单选）。[id] 传 null 清除分类（回到未分类）。
  static void setBookCategory(String bookPath, String? id) {
    final map = _loadCategoryMap();
    final key = _bookKey(bookPath);
    final legacyKey = _legacyBookKey(bookPath);
    if (id == null || id.isEmpty) {
      map.remove(key);
    } else {
      map[key] = id;
    }
    // 清除/覆盖时旧版无隔离键也要一起处理：只删隔离键的话，读取仍会回退到旧值。
    if (key != legacyKey) map.remove(legacyKey);
    _saveCategoryMap(map);
  }

  /// 书的自定义标签；没设过返回空列表。
  static List<String> tagsOf(String bookPath) {
    final map = _loadTagMap();
    final key = _bookKey(bookPath);
    var value = map[key];
    if (value == null) {
      // 旧版没有书库前缀：首次读到当前书库时搬进隔离键（同分类的迁移口径）。
      final legacyKey = _legacyBookKey(bookPath);
      if (key != legacyKey) {
        final legacy = map[legacyKey];
        if (legacy != null) {
          map[key] = legacy;
          map.remove(legacyKey);
          _saveTagMap(map);
          value = legacy;
        }
      }
    }
    if (value is! List) return <String>[];
    return [
      for (final item in value)
        if (item is String && item.trim().isNotEmpty) item
    ];
  }

  /// 保存书的标签（空列表 = 清除标签）。
  static void setBookTags(String bookPath, List<String> tags) {
    final map = _loadTagMap();
    final key = _bookKey(bookPath);
    final legacyKey = _legacyBookKey(bookPath);
    if (tags.isEmpty) {
      map.remove(key);
    } else {
      map[key] = tags;
    }
    // 清除/覆盖时旧版无隔离键也要一起处理，否则读取仍会回退到旧标签。
    if (key != legacyKey) map.remove(legacyKey);
    _saveTagMap(map);
  }

  static Map<String, dynamic> _loadTagMap() {
    final json = SPUtils.prefs?.getString(_keyBookTagMap);
    if (json == null || json.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(json);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{};
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load book tags failed: $e');
      return <String, dynamic>{};
    }
  }

  static void _saveTagMap(Map<String, dynamic> map) {
    unawaited(_persistString(_keyBookTagMap, jsonEncode(map), _keyBookTagMap));
  }
}
