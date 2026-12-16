import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

/// 当前是什么网络。
enum WebDavNetworkType {
  /// Wi-Fi 或有线：不计流量。
  wifi,

  /// 移动网络：计流量。
  cellular,

  /// 没有网络。
  offline,

  /// 判断不了（比如只报了 VPN）。按不计流量处理。
  other,

  /// 还没检测出来（启动初始态、检测失败）。不确定时按不允许自动缓存处理。
  unknown,
}

/// 全 App 共用的网络状态。
///
/// 界面上的「Wi-Fi / 移动网络 / 离线」提示、「仅 Wi-Fi 缓存」开关、播放出错后的
/// 自动恢复都看这里。 connectivity_plus 报的是「接了哪种网络」，不代表一定能上网。
class WebDavNetwork {
  WebDavNetwork._();

  static final ValueNotifier<WebDavNetworkType> status = ValueNotifier<WebDavNetworkType>(WebDavNetworkType.unknown);

  static StreamSubscription<List<ConnectivityResult>>? _subscription;
  static bool _initialized = false;

  /// main() 里调用一次。
  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _subscription = Connectivity().onConnectivityChanged.listen(
      _apply,
      onError: (Object e) => LogUtils.loge('WEBDAV', 'connectivity stream error: $e'),
    );
    try {
      _apply(await Connectivity().checkConnectivity());
    } catch (e) {
      // 问不出来就按现在的算，别影响启动。
      LogUtils.loge('WEBDAV', 'checkConnectivity failed: $e');
    }
  }

  /// 把 connectivity_plus 的结果归成一类。有 Wi-Fi 就算 Wi-Fi，其次看移动网络。
  static WebDavNetworkType classify(List<ConnectivityResult> results) {
    if (results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet)) {
      return WebDavNetworkType.wifi;
    }
    if (results.contains(ConnectivityResult.mobile)) return WebDavNetworkType.cellular;
    if (results.isEmpty || results.contains(ConnectivityResult.none)) return WebDavNetworkType.offline;
    return WebDavNetworkType.other;
  }

  static void _apply(List<ConnectivityResult> results) {
    final next = classify(results);
    if (next == status.value) return;
    LogUtils.log('WEBDAV', 'network -> ${next.name}');
    status.value = next;
  }

  static bool get isOffline => status.value == WebDavNetworkType.offline;

  static bool get isCellular => status.value == WebDavNetworkType.cellular;

  /// 现在允许自动缓存吗：「仅 Wi-Fi」没开就放行；开了则按白名单——只有确定在
  /// Wi-Fi 下才允许，判断不了的（other/unknown/VPN）和流量网络一律不自动下载。
  static bool allowsAutoDownload() =>
      !isOffline && (!WebDavPrefs.wifiOnly || status.value == WebDavNetworkType.wifi);

  /// 测试用：停掉监听，回到初始状态。
  @visibleForTesting
  static Future<void> resetForTesting() async {
    await _subscription?.cancel();
    _subscription = null;
    _initialized = false;
    status.value = WebDavNetworkType.unknown;
  }
}
