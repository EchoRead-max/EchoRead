import 'package:echoread/business/utils/log_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 凭据的安全存储：iOS 落钥匙串（Keychain），Android 落 Keystore 加密存储。
///
/// 读取走内存缓存（App 启动时预载），给现有同步代码用；写入先更新缓存再异步落盘。
/// 平台通道万一不可用（极少见），缓存仍保证本次运行可用，只是不持久化——
/// 绝不能因为存储组件挂了让整个 App 起不来。
class SecureStore {
  SecureStore._();

  /// WebDAV 配置的密码。
  static const String webdavPassword = 'webdav_password';

  /// 百度网盘令牌（read 是同步的：不预载的话重启后令牌「消失」，
  /// 每次冷启动都被当成未授权、强制重走授权页）。
  static const String baiduRefreshToken = 'baidu_refresh_token';
  static const String baiduAccessToken = 'baidu_access_token';

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  static final Map<String, String> _cache = {};

  /// main() 里调用一次：预载用到的键。
  static Future<void> init() async {
    for (final key in const [webdavPassword, baiduRefreshToken, baiduAccessToken]) {
      try {
        final value = await _storage.read(key: key);
        if (value != null && value.isNotEmpty) _cache[key] = value;
      } catch (e) {
        LogUtils.loge('SECURE', 'read $key failed: $e');
      }
    }
  }

  /// 同步读取（读的是启动时预载 + 之后写入的缓存）。
  static String? read(String key) => _cache[key];

  /// 写入成功与否如实返回：落盘失败时缓存保留（本次运行仍可用）但返回 false，
  /// 绝不让调用方在钥匙串没写进去的情况下显示「已保存」。
  static Future<bool> write(String key, String value) async {
    if (value.isEmpty) return delete(key);
    _cache[key] = value;
    try {
      await _storage.write(key: key, value: value);
      return true;
    } catch (e) {
      LogUtils.loge('SECURE', 'write $key failed: $e');
      return false;
    }
  }

  static Future<bool> delete(String key) async {
    // 先删持久层再删内存缓存：持久层失败必须如实返回 false，不能报告「已清除」。
    // 内存缓存无论如何都清掉，避免本次运行继续使用这份凭据。
    try {
      await _storage.delete(key: key);
      _cache.remove(key);
      return true;
    } catch (e) {
      _cache.remove(key);
      LogUtils.loge('SECURE', 'delete $key failed: $e');
      return false;
    }
  }

  /// 单测复位内存缓存（模拟进程重启：缓存空、持久层仍在）。
  @visibleForTesting
  static void resetCacheForTesting() => _cache.clear();
}
