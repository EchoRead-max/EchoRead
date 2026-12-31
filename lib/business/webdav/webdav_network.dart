import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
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

  /// 服务器是否可达：与「接了哪种网络」分开管理。
  ///
  /// connectivity_plus 只报接了 Wi-Fi/移动网络，Wi-Fi 已连接但 WebDAV 服务器
  /// 或端口不可达（服务器关机、换了网段、只连了没有出口的热点）时它仍是 wifi。
  /// 这里由真实请求结果更新（WebDavApi 成功回包 → 可达；超时/连接失败 →
  /// 不可达），缓存队列据此显示「等待网络」并在恢复可达时立刻唤醒，而不是
  /// 把「连接状态」误当成「服务器能访问」。
  static final ValueNotifier<bool> serverReachable = ValueNotifier<bool>(true);

  /// 可达性从不可达恢复为可达时 +1：订阅方据此清退避、立刻重试。
  static final ValueNotifier<int> reachabilityRevision = ValueNotifier<int>(0);

  /// 一次真实请求成功拿到服务器回包（任何 HTTP 状态码都说明服务器可达）。
  static void noteServerReachable() {
    if (serverReachable.value) return;
    serverReachable.value = true;
    reachabilityRevision.value++;
    LogUtils.log('WEBDAV', 'server reachable');
  }

  /// 请求超时 / 连接失败：标记服务器当前不可达（网络类型可能仍是 wifi）。
  static void noteServerUnreachable() {
    if (!serverReachable.value) return;
    serverReachable.value = false;
    LogUtils.logw('WEBDAV', 'server unreachable (connectivity unchanged)');
  }

  /// 连接状态正常且最近一次真实请求没有判定服务器不可达。
  static bool get canReachServer => !isOffline && serverReachable.value;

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

  /// 现在允许自动缓存吗：「仅 Wi-Fi」没开时，移动网络/其它（VPN 等）也放行；
  /// 开了则只有确定在 Wi-Fi 下才允许。
  ///
  /// 离线和「还没判断出来」一律不自动下载：unknown 状态下贸然开传，可能把整本
  /// 书跑在计费流量上。等网络检测出明确结果后，队列里的任务会自己继续。
  static bool allowsAutoDownload() {
    // 低电量模式：自动缓存这类后台下载让路（手动缓存不受影响，见 WebDavEnergySaver）。
    WebDavEnergySaver.ensureFresh();
    if (WebDavEnergySaver.blocking) return false;
    switch (status.value) {
      case WebDavNetworkType.wifi:
        return true;
      case WebDavNetworkType.cellular:
      case WebDavNetworkType.other:
        return !WebDavPrefs.wifiOnly;
      case WebDavNetworkType.offline:
      case WebDavNetworkType.unknown:
        return false;
    }
  }

  /// 测试用：停掉监听，回到初始状态。
  @visibleForTesting
  static Future<void> resetForTesting() async {
    await _subscription?.cancel();
    _subscription = null;
    _initialized = false;
    status.value = WebDavNetworkType.unknown;
    serverReachable.value = true;
  }
}
