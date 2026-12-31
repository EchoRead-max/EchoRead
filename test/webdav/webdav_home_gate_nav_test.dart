import 'dart:async';
import 'dart:convert';

import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 「回首页」按钮的导航行为: 从播放页按小房子, 必须回到书架首页。
///
/// 用真实的 GetMaterialApp + 首屏网关 + 书架页跑完整导航树。
/// 配置指向 127.0.0.1:1 (必然连接失败), 书架扫描会失败但页面照常渲染。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 用 Get.to 驱动导航：GetX 的全局路由栈跨用例累积，不清会把上一个用例的页面
  // 留在栈里，导航类断言开始依赖执行顺序。
  tearDown(Get.reset);

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      // 一份真实形态的 WebDAV 配置 (指向必败地址, 避免测试联网)
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': true,
      }),
      // 上次在听: 书架扫描失败也有续听卡片可渲染
      'webdav_last_playing': jsonEncode({
        'bookPath': '/dav/测试书',
        'bookName': '测试书',
        'updatedAt': '2026-12-12T10:00:00.000',
      }),
      'webdav_shelf': jsonEncode({
        'at': '2026-12-12T10:00:00.000',
        'top': {'/dav': 'book'},
        'books': [
          {'p': '/dav/测试书', 'n': '测试书', 's': '测试书'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(
      GetMaterialApp(home: const WebDavHomeGate()),
    );
    // 首屏网关 → 书架页 (initState 里的扫描等异步任务让它们挂起即可)
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('播放页按「小房子」后: 播放页退出, 书架首页可见', (tester) async {
    await pumpApp(tester);
    expect(find.byType(WebDavLibraryPage), findsOneWidget);

    // 打开播放页 (等同迷你播放条/详情页跳转的入口)
    unawaited(Get.to<void>(() => const Player()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(Player), findsOneWidget, reason: '前置: 播放页应在栈顶');
    expect(find.byIcon(Icons.home_outlined), findsOneWidget, reason: '前置: 小房子按钮存在');

    // 按小房子
    await tester.tap(find.byIcon(Icons.home_outlined));
    await tester.pump();
    // 「已回到首页」提示带 2 秒消失定时器, 泵过它, 避免测试收尾报 pending timer。
    await tester.pump(const Duration(seconds: 3));

    expect(find.byType(Player), findsNothing, reason: '播放页应已退出');
    expect(find.byType(WebDavLibraryPage), findsOneWidget, reason: '应回到书架首页');
  });

  testWidgets('播放页按「小房子」反复多次, 仍然回到书架', (tester) async {
    await pumpApp(tester);
    for (var round = 0; round < 3; round++) {
      unawaited(Get.to<void>(() => const Player()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(Player), findsOneWidget);
      await tester.tap(find.byIcon(Icons.home_outlined));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(Player), findsNothing, reason: '第 ${round + 1} 轮: 播放页应退出');
      expect(find.byType(WebDavLibraryPage), findsOneWidget);
    }
  });
}
