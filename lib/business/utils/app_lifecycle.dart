import 'package:flutter/widgets.dart';

/// App 在前台还是后台（锁屏、切走）。
///
/// 锁屏听书时音频把进程保活，Dart 定时器和播放进度流都还在跑——界面类的工作
/// （往界面广播进度、书架的定时刷新）在这时候没人看，纯属耗电。判断用它。
///
/// iOS 拉下通知栏/控制中心会短暂变成 inactive：那只是一瞬，界面还看得见，
/// 算前台；只有真正 paused/hidden/detached 才算后台。
class AppLifecycle {
  AppLifecycle._();

  /// 当前是否在后台。 [_MyAppState] 在生命周期回调里更新它。
  static bool backgrounded = false;

  /// 前后台切换通知：界面类的定时器要据此真正停掉/恢复，而不是只在回调里
  /// 判断一下就继续空转（`Timer.periodic` 在后台仍然每 5 秒唤醒一次 isolate）。
  static final ValueNotifier<bool> notifier = ValueNotifier<bool>(false);

  /// 从生命周期状态更新标记。
  static void update(AppLifecycleState state) {
    final next = state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (next == backgrounded) return;
    backgrounded = next;
    notifier.value = next;
  }
}
