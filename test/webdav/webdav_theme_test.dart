import 'dart:convert';
import 'dart:math' as math;

import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_settings_root_page.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 设计令牌与可访问性：深/浅色令牌、对比度、默认深色/珊瑚、6 个预设、1.3 倍字号不溢出。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  double contrast(Color a, Color b) {
    final l1 = a.computeLuminance();
    final l2 = b.computeLuminance();
    final hi = math.max(l1, l2);
    final lo = math.min(l1, l2);
    return (hi + 0.05) / (lo + 0.05);
  }

  testWidgets('深色令牌：近黑背景/表面/珊瑚主色/主色容器/三级文字/深棕轨道', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      home: Builder(builder: (context) {
        ctx = context;
        return const SizedBox();
      }),
    ));

    expect(AppUi.pageBackground(ctx), AppTheme.darkBackground);
    expect(AppUi.cardColor(ctx), AppTheme.darkSurface);
    expect(AppUi.primary(ctx), AppTheme.darkPrimary);
    expect(AppUi.primaryContainer(ctx), AppTheme.darkPrimaryContainer);
    expect(AppUi.textPrimary(ctx), AppTheme.darkTextPrimary);
    expect(AppUi.textSecondary(ctx), AppTheme.darkTextSecondary);
    expect(AppUi.textTertiary(ctx), AppTheme.darkTextTertiary);
    expect(AppUi.seekTrack(ctx), AppTheme.darkTrack);
    expect(AppUi.navUnselected(ctx), AppTheme.darkNavUnselected);
  });

  testWidgets('浅色令牌：白色表面/深色文字/主色可读', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.buildTheme(AppTheme.defaultColor),
      home: Builder(builder: (context) {
        ctx = context;
        return const SizedBox();
      }),
    ));

    expect(AppUi.pageBackground(ctx), AppTheme.lightBackground);
    expect(AppUi.cardColor(ctx), AppTheme.lightSurface);
    expect(AppUi.textPrimary(ctx), AppTheme.lightTextPrimary);
    expect(AppUi.textSecondary(ctx), AppTheme.lightTextSecondary);
    expect(AppUi.seekTrack(ctx), isNot(AppTheme.darkTrack));
  });

  test('正文/次要文字对比度达标，深色下主色文字按钮用深墨色', () {
    expect(contrast(AppTheme.darkTextPrimary, AppTheme.darkBackground), greaterThanOrEqualTo(4.5));
    expect(contrast(AppTheme.darkTextSecondary, AppTheme.darkBackground), greaterThanOrEqualTo(3.0));
    expect(contrast(AppTheme.lightTextPrimary, AppTheme.lightBackground), greaterThanOrEqualTo(4.5));
    expect(contrast(AppTheme.lightTextSecondary, AppTheme.lightBackground), greaterThanOrEqualTo(3.0));
    // 珊瑚主色上的文字（深墨）也要够读。
    expect(contrast(AppTheme.onPrimaryInk, AppTheme.darkPrimary), greaterThanOrEqualTo(4.5));
  });

  test('默认深色 + 默认珊瑚；6 个主题预设保留', () async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    AppTheme.initFromPrefs();

    expect(AppTheme.isDarkMode.value, isTrue);
    expect(AppTheme.currentColor.value, AppTheme.defaultColor);
    expect(AppTheme.presets.length, greaterThanOrEqualTo(6));
    expect(AppTheme.presets.first.color, AppTheme.defaultColor);
    expect(AppTheme.resolveDarkPrimary(AppTheme.defaultColor), AppTheme.darkPrimary);

    // 换一个预设时深色主色不再额外提亮。
    expect(AppTheme.resolveDarkPrimary(const Color(0xFF3B82F6)), const Color(0xFF3B82F6));
    AppTheme.setDarkMode(false, persist: false);
    AppTheme.setThemeColor(AppTheme.defaultColor, persist: false);
  });

  testWidgets('1.3 倍字号 + 窄屏：设置页不溢出', (tester) async {
    tester.view.physicalSize = const Size(320 * 3, 640 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
        child: child!,
      ),
      home: const WebDavSettingsPage(embedded: true),
    ));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('1.3 倍字号 + 手机宽度：书架与底栏不溢出', (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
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
        'at': '2026-12-18T10:00:00.000',
        'top': {'/dav': 'book'},
        'books': [
          {'p': '/dav/测试书', 'n': '一个很长很长的书名用于检查系统字号放大后的截断行为', 's': '一个很长很长的书名用于检查系统字号放大后的截断行为'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(GetMaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
        child: child!,
      ),
      home: const WebDavHomeGate(),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.takeException(), isNull);
  });
}
