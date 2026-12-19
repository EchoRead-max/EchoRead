import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 低电量模式（iOS 低电量 / Android 省电模式）感知。
///
/// 用户开了低电量，就是让手机省电：App 里「可以缓一缓再做的后台活动」——
/// 自动缓存整本书、更新检查、音频体检这类批量网络活——自动让路。用户手动点的
/// 东西（手动缓存、播放、打开书）不受影响。
///
/// 通道拿不到（测试环境、原生层还没有这段）一律当作「不在低电量」，行为和
/// 从前完全一样。原生会在模式切换时主动推过来（`echoread/energy` 的
/// `onLowPowerModeChanged`）；没有推送的平台靠决策点的 30 秒缓存兜底刷新。
class WebDavEnergySaver {
  WebDavEnergySaver._();

  static const MethodChannel _channel = MethodChannel('echoread/energy');

  /// 当前是否处于低电量模式。
  static final ValueNotifier<bool> lowPower = ValueNotifier<bool>(false);

  static bool _queried = false;
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<void> _querying = Future<void>.value();

  /// 测试用：直接给一个「是否低电量」，不跨平台。
  @visibleForTesting
  static bool Function()? overrideForTesting;

  /// 通道初始化（main() 里调一次），顺带接原生推来的变化。
  static Future<void> init() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onLowPowerModeChanged') {
        applyForTesting(call.arguments == true);
      }
      return null;
    });
    await _query(force: true);
  }

  static void _set(bool value) {
    _queried = true;
    _lastAt = DateTime.now();
    if (lowPower.value != value) {
      LogUtils.log('WEBDAV', 'low power mode -> $value');
      lowPower.value = value;
    }
  }

  /// 决策点顺手刷新：30 秒内问过就用缓存；真正等结果的事不挡路。
  static void ensureFresh() {
    if (overrideForTesting != null) return;
    if (_queried && DateTime.now().difference(_lastAt) < const Duration(seconds: 30)) return;
    _querying = _querying.then((_) => _query());
  }

  static Future<void> _query({bool force = false}) async {
    final override = overrideForTesting;
    if (override != null) {
      _set(override());
      return;
    }
    final now = DateTime.now();
    if (!force && _queried && now.difference(_lastAt) < const Duration(seconds: 30)) return;
    try {
      final value = await _channel.invokeMethod<bool>('isLowPowerMode');
      if (value != null) {
        _set(value);
      } else {
        // 原生层没实现这个方法：当不在低电量，别每次都问。
        _queried = true;
        _lastAt = now;
      }
    } catch (_) {
      // 通道不在（测试环境/老原生层）：当不在低电量，行为和从前一样。
      _queried = true;
      _lastAt = now;
    }
  }

  /// 现在该不该让路：总开关开着 + 正处于低电量模式。
  static bool get blocking {
    final override = overrideForTesting;
    if (override != null) return WebDavPrefs.energySaver && override();
    return WebDavPrefs.energySaver && lowPower.value;
  }

  /// 测试用：模拟原生推来的变化。
  @visibleForTesting
  static void applyForTesting(bool value) => _set(value);

  @visibleForTesting
  static void resetForTesting() {
    overrideForTesting = null;
    lowPower.value = false;
    _queried = false;
    _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  }
}
