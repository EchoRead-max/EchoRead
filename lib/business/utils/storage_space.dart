import 'package:echoread/business/utils/log_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 平台剩余磁盘空间。
///
/// 拿不到（测试环境、平台不支持、通道异常）时返回 null，调用方不做限制。
/// 结果缓存 30 秒：一次下载只跨平台问一两次，不是每个文件都问。
class StorageSpace {
  StorageSpace._();

  static const MethodChannel _channel = MethodChannel('echoread/storage');

  static int? _lastFree;
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 测试用：直接给一个剩余空间值，不跨平台。
  @visibleForTesting
  static Future<int?> Function()? debugFreeBytesOverride;

  static Future<int?> freeBytes() async {
    final override = debugFreeBytesOverride;
    if (override != null) return override();
    final now = DateTime.now();
    if (_lastFree != null && now.difference(_lastAt) < const Duration(seconds: 30)) {
      return _lastFree;
    }
    try {
      final value = await _channel.invokeMethod<int>('freeBytes');
      if (value != null && value >= 0) {
        _lastFree = value;
        _lastAt = now;
        return value;
      }
    } catch (e) {
      LogUtils.loge('STORAGE', 'freeBytes failed: $e');
    }
    return null;
  }

  @visibleForTesting
  static void resetCache() {
    _lastFree = null;
    _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
    debugFreeBytesOverride = null;
  }

  /// iOS：把持久缓存目录标成「不进 iCloud 备份」（原生侧设置
  /// URLResourceValues.isExcludedFromBackup）；其它平台是空操作。
  static Future<void> excludeFromBackup(String path) async {
    try {
      await _channel.invokeMethod<void>('excludeFromBackup', path);
    } catch (_) {
      // 原生层没实现（Android/旧版本）：不影响缓存可用性。
    }
  }
}
