import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manage_page.dart';
import 'package:echoread/business/webdav/webdav_history_page.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
import 'package:echoread/business/webdav/webdav_settings_root_page.dart';
import 'package:echoread/business/webdav/webdav_stats_page.dart';
import 'package:echoread/business/webdav/webdav_tab_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 五 Tab 主壳：每个 Tab 都能打开，回到书架时书架还在（IndexedStack 保状态）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': false,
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

  testWidgets('五个 Tab 都能打开，回到书架仍保留书架页', (tester) async {
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byType(WebDavTabShell), findsOneWidget);
    expect(find.byType(WebDavLibraryPage), findsOneWidget);

    Future<void> open(IconData icon, Type page) async {
      await tester.tap(find.byIcon(icon).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(page), findsOneWidget);
    }

    await open(Icons.history_rounded, WebDavHistoryPage);
    await open(Icons.insights_rounded, WebDavStatsPage);
    await open(Icons.download_rounded, WebDavCacheManagePage);
    await open(Icons.settings_rounded, WebDavSettingsPage);
    await open(Icons.menu_book_rounded, WebDavLibraryPage);

    expect(find.byType(WebDavLibraryPage), findsOneWidget);
    // IndexedStack 保活：回到书架时当前索引为 0，书架页仍在树上。
    final stack = tester.widget<IndexedStack>(find.byType(IndexedStack));
    expect(stack.index, 0);

    // 底栏每个 Tab 的命中区不小于 44pt。
    final navItem = tester.getSize(find.byKey(const ValueKey<int>(0)));
    expect(navItem.height, greaterThanOrEqualTo(44));
  });

  testWidgets('选中 Tab 为珊瑚胶囊底, 未选中无胶囊', (tester) async {
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    BoxDecoration pill(int index) => tester
        .widget<AnimatedContainer>(find.byKey(ValueKey<String>('tab_pill_$index')))
        .decoration! as BoxDecoration;

    // 首屏书架选中：胶囊有底色，其余透明。
    expect(pill(0).color, isNotNull);
    expect(pill(0).color, isNot(Colors.transparent));
    expect(pill(1).color, Colors.transparent);
    expect(pill(0).borderRadius, BorderRadius.circular(14));

    await tester.tap(find.byIcon(Icons.history_rounded).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(pill(0).color, Colors.transparent);
    expect(pill(1).color, isNot(Colors.transparent));
  });
}
