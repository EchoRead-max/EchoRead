import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 低电量 / 电量 / 热状态感知。
///
/// 用户开了低电量，就是让手机省电：App 里「可以缓一缓再做的后台活动」——
/// 自动缓存整本书、更新检查、音频体检、静音段扫描这类批量活——自动让路。
/// 用户手动点的东西（手动缓存、播放、打开书）不受影响。
///
/// 「智能节能」（默认开）在电量 ≤15% 且没充电、或设备明显发热时也按同样
/// 规则让路；它不改变系统低电量模式本身。
///
/// 通道拿不到（测试环境、原生层还没有这段）一律当作「不影响」，行为和
/// 从前完全一样。原生会在低电量模式切换时主动推过来（`echoread/energy` 的
/// `onLowPowerModeChanged`）；电量/热状态靠决策点的 60 秒缓存兜底刷新。
class WebDavEnergySaver {
  WebDavEnergySaver._();

  static const MethodChannel _channel = MethodChannel('echoread/energy');

  /// 当前是否处于低电量模式。
  static final ValueNotifier<bool> lowPower = ValueNotifier<bool>(false);

  /// 任何「是否让路」相关状态（系统低电量、智能节能命中、设置开关）变化的版本号。
  /// 下载队列监听它而不是只监听 lowPower，否则电量掉到 ≤15% 或设备过热时
  /// 正在跑的后台自动下载不会立即中止，要等当前文件传完才生效。
  static final ValueNotifier<int> powerRevision = ValueNotifier<int>(0);

  static void notifySettingsChanged() => powerRevision.value++;

  static bool _queried = false;
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<void> _querying = Future<void>.value();

  /// 电量（0–100，-1 未知）、是否在充电、热状态（0 正常 / 1 偏热 / 2 严重 / 3 危急）。
  static int _batteryLevel = -1;
  static bool _charging = true;
  static int _thermal = 0;
  static bool _powerQueried = false;
  static DateTime _powerAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Future<void> _powerQuerying = Future<void>.value();

  /// 本次运行因节能暂停自动缓存的次数、处于低电量的时长。
  static int autoPausedCount = 0;
  static DateTime? _lowPowerSince;
  static int _lowPowerSeconds = 0;

  /// 测试用：直接给一个「是否低电量」，不跨平台。
  @visibleForTesting
  static bool Function()? overrideForTesting;

  /// 通道初始化（main() 里调一次），顺带接原生推来的变化。
  static Future<void> init() async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onLowPowerModeChanged') {
        // 真实原生事件走私有 _set：applyForTesting 是测试钩子，生产路径用它
        // 会绕过 overrideForTesting 的守卫（命名也误导审计）。
        _set(call.arguments == true);
      }
      return null;
    });
    // 与 ensureFresh 共用同一条串行链：启动时 ensureFresh 可能同时触发查询，
    // 两条并发的原生调用乱序回来会让旧结果覆盖新结果、缓存时间也被推错。
    _querying = _querying.then((_) => _query(force: true));
    _powerQuerying = _powerQuerying.then((_) => _queryPower(force: true));
    await _querying;
    await _powerQuerying;
  }

  static void _set(bool value) {
    _queried = true;
    _lastAt = DateTime.now();
    if (lowPower.value == value) return;
    final now = DateTime.now();
    if (value) {
      _lowPowerSince ??= now;
    } else {
      final since = _lowPowerSince;
      if (since != null) _lowPowerSeconds += now.difference(since).inSeconds;
      _lowPowerSince = null;
    }
    LogUtils.log('WEBDAV', 'low power mode -> $value');
    lowPower.value = value;
    powerRevision.value++;
  }

  /// 决策点顺手刷新：30/60 秒内问过就用缓存；真正等结果的事不挡路。
  static void ensureFresh() {
    if (overrideForTesting != null) return;
    final now = DateTime.now();
    if (!_queried || now.difference(_lastAt) >= const Duration(seconds: 30)) {
      // 串行链不能被一次异常永久毒化（后续 then 全部跳过、再也不刷新）。
      _querying = _querying.catchError((Object _) {}).then((_) => _query());
    }
    if (!_powerQueried || now.difference(_powerAt) >= const Duration(seconds: 60)) {
      _powerQuerying = _powerQuerying.catchError((Object _) {}).then((_) => _queryPower());
    }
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
        _lastAt = DateTime.now();
      }
    } catch (_) {
      // 通道不在（测试环境/老原生层）：当不在低电量，行为和从前一样。
      _queried = true;
      _lastAt = DateTime.now();
    }
  }

  static Future<void> _queryPower({bool force = false}) async {
    final now = DateTime.now();
    if (!force && _powerQueried && now.difference(_powerAt) < const Duration(seconds: 60)) return;
    final wasBlocking = smartPowerBlocking;
    try {
      final raw = await _channel.invokeMethod<dynamic>('getPowerStatus');
      if (raw is Map) {
        final level = raw['level'];
        final thermal = raw['thermal'];
        _batteryLevel = level is num ? level.toInt() : -1;
        _charging = raw['charging'] == true;
        _thermal = thermal is num ? thermal.toInt() : 0;
      } else {
        _batteryLevel = -1;
        _charging = true;
        _thermal = 0;
      }
    } catch (_) {
      // 老原生层/测试环境：保持「健康」，不要因为拿不到状态就停机。
      _batteryLevel = -1;
      _charging = true;
      _thermal = 0;
    }
    _powerQueried = true;
    // 缓存时间按「拿到结果」的时刻算：原生调用慢时不能把查询耗时也算进
    // 60 秒缓存窗口里，否则刚查完就立刻过期、下一次决策又去问一遍。
    _powerAt = DateTime.now();
    if (wasBlocking != smartPowerBlocking) {
      LogUtils.log('WEBDAV', 'smart power blocking -> $smartPowerBlocking');
      powerRevision.value++;
    }
  }

  /// 现在该不该让路：低电量总开关 + 低电量模式，或「智能节能」命中。
  static bool get blocking {
    final override = overrideForTesting;
    if (override != null) return WebDavPrefs.energySaver && override();
    if (WebDavPrefs.energySaver && lowPower.value) return true;
    return smartPowerBlocking;
  }

  /// 智能节能：电量 ≤15% 且没在充电，或设备明显发热（严重/危急）。
  static bool get smartPowerBlocking {
    if (!WebDavPrefs.smartPower) return false;
    final batteryLow = _batteryLevel >= 0 && _batteryLevel <= 15 && !_charging;
    return batteryLow || _thermal >= 2;
  }

  /// 当前电量百分比（-1 = 未知）；设置页/统计用。
  static int get batteryLevel => _batteryLevel;

  /// 热状态：0 正常 / 1 偏热 / 2 严重 / 3 危急。
  static int get thermalLevel => _thermal;

  /// 本次运行的低电量时长（分钟，含正在持续的这一段）。
  static int get lowPowerMinutes {
    var seconds = _lowPowerSeconds;
    final since = _lowPowerSince;
    if (since != null) seconds += DateTime.now().difference(since).inSeconds;
    return seconds ~/ 60;
  }

  /// 暂停了一次自动缓存（节能让路）：统计用。
  static void noteAutoPaused() {
    autoPausedCount++;
  }

  /// 测试用：模拟原生推来的低电量变化。
  @visibleForTesting
  static void applyForTesting(bool value) => _set(value);

  /// 测试用：直接给一组电量/热状态。
  @visibleForTesting
  static void applyPowerForTesting({int? level, bool? charging, int? thermal}) {
    final wasBlocking = smartPowerBlocking;
    if (level != null) _batteryLevel = level;
    if (charging != null) _charging = charging;
    if (thermal != null) _thermal = thermal;
    _powerQueried = true;
    _powerAt = DateTime.now();
    if (wasBlocking != smartPowerBlocking) powerRevision.value++;
  }

  @visibleForTesting
  static void resetForTesting() {
    overrideForTesting = null;
    lowPower.value = false;
    _queried = false;
    _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
    _querying = Future<void>.value();
    _batteryLevel = -1;
    _charging = true;
    _thermal = 0;
    _powerQueried = false;
    _powerAt = DateTime.fromMillisecondsSinceEpoch(0);
    _powerQuerying = Future<void>.value();
    autoPausedCount = 0;
    _lowPowerSince = null;
    _lowPowerSeconds = 0;
    powerRevision.value = 0;
  }
}
