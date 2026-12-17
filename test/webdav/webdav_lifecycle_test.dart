import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// 前后台切换：inactive 不算后台；状态不变不重复通知界面。
void main() {
  test('inactive 保持前台；paused/hidden/detached 才置后台；只通知实际变化', () {
    AppLifecycle.update(AppLifecycleState.resumed);
    expect(AppLifecycle.backgrounded, isFalse);
    expect(AppLifecycle.notifier.value, isFalse);

    var notifications = 0;
    void listener() => notifications++;
    AppLifecycle.notifier.addListener(listener);
    addTearDown(() => AppLifecycle.notifier.removeListener(listener));

    // 拉通知栏/控制中心：界面还看得见，不算后台，也不通知。
    AppLifecycle.update(AppLifecycleState.inactive);
    expect(AppLifecycle.backgrounded, isFalse);
    expect(notifications, 0);

    AppLifecycle.update(AppLifecycleState.paused);
    expect(AppLifecycle.backgrounded, isTrue);
    expect(AppLifecycle.notifier.value, isTrue);
    expect(notifications, 1);

    // 已经是后台，再收到 hidden 不重复通知。
    AppLifecycle.update(AppLifecycleState.hidden);
    expect(notifications, 1);

    AppLifecycle.update(AppLifecycleState.resumed);
    expect(AppLifecycle.backgrounded, isFalse);
    expect(AppLifecycle.notifier.value, isFalse);
    expect(notifications, 2);
  });
}
