import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_cache_manage_page.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓存管理页结构：超大标题、汇总卡、空态；不影响真实缓存目录。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    temp = await Directory.systemTemp.createTemp('echoread_cache_ui_');
    WebDavCacheManager.cacheRootOverride = temp.path;
  });

  tearDown(() async {
    WebDavCacheManager.cacheRootOverride = null;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  testWidgets('缓存页：标题、汇总卡与空态使用统一风格', (tester) async {
    // 真实文件 IO 需要真实事件循环：在 runAsync 里挂载并等目录扫描落完。
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: const WebDavCacheManagePage(embedded: true)));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pump();

    expect(find.text('webdav.cache_manage'), findsOneWidget);
    expect(find.byType(AppCard), findsOneWidget);
    expect(find.byIcon(Icons.sd_storage_rounded), findsOneWidget);
    expect(find.text('0 MB'), findsWidgets);
    // 空缓存：统一空态组件。
    expect(find.byType(AppStateView), findsOneWidget);
    expect(find.text('webdav.empty_cache'), findsOneWidget);
  });
}
