import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 书架 3 列书格回归：
/// 前 3 本同一行、第 4 本下一行、封面 3:4、书格没有播放键、点书格进详情、长按菜单。
///
/// 测试环境没加载翻译，界面文字显示的是键名（如 webdav.not_listened）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final bookNames = ['测试书', '测试书二', '测试书三', '测试书四', '测试书五'];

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
        'at': '2026-12-18T10:00:00.000',
        'top': {'/dav': 'cat'},
        'books': [
          for (final name in bookNames) {'p': '/dav/$name', 'n': name, 's': '分类'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    // 作者/演播走刮削元数据（书格作者行）。
    WebDavMetadata.save(
      '/dav/测试书',
      const WebDavMeta(
        title: '测试书',
        author: '作者甲',
        description: '',
        coverUrl: '',
        narrator: '演播乙',
      ),
    );
  });

  Future<void> pumpLibrary(WidgetTester tester, {double width = 800}) async {
    // 默认 800x600 放不下两行 3:4 书格（第二行在缓存区外不会被构树）；调高测试窗口。
    tester.view.physicalSize = Size(width, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// 书格里的书名（15pt/600），不是分节标题（13.5pt）。
  Finder gridTitle(String name) => find.byWidgetPredicate(
        (widget) => widget is Text && widget.data == name && widget.style?.fontSize == 15,
      );

  testWidgets('3 列书格：前 3 本同一行、第 4 本下一行、封面 3:4', (tester) async {
    await pumpLibrary(tester);

    expect(gridTitle('测试书'), findsOneWidget);
    final covers = find.byType(BookCover);
    final first = tester.getRect(covers.at(0));
    final second = tester.getRect(covers.at(1));
    final third = tester.getRect(covers.at(2));
    final fourth = tester.getRect(covers.at(3));

    expect(first.top, closeTo(second.top, 0.5), reason: '前 3 本应在同一行');
    expect(second.top, closeTo(third.top, 0.5));
    expect(first.left, lessThan(second.left));
    expect(second.left, lessThan(third.left));
    expect(fourth.top, greaterThan(first.top + 10), reason: '第 4 本应换到下一行');

    // 封面 3:4；三列等宽。
    expect(first.width / first.height, closeTo(3 / 4, 0.02));
    expect(second.width, closeTo(first.width, 0.5));
    expect(third.width, closeTo(first.width, 0.5));

    final title = tester.widget<Text>(gridTitle('测试书'));
    expect(title.style?.fontWeight, FontWeight.w600);
    expect(title.maxLines, 2);

    // 作者/演播 12pt 次级色。
    final authorLine = find.text('作者甲 · webdav.narrator 演播乙');
    expect(authorLine, findsOneWidget);
    expect(tester.widget<Text>(authorLine).style?.fontSize, 12);

    // 未收听状态行 12pt 次级色（默认状态不再抢珊瑚色焦点）。
    final status = find.text('webdav.not_listened').first;
    final statusText = tester.widget<Text>(status);
    expect(statusText.style?.fontSize, 12);
    expect(statusText.style?.color, AppUi.textSecondary(tester.element(status)));
  });

  testWidgets('书格没有播放按钮；点书格进入详情', (tester) async {
    await pumpLibrary(tester);

    expect(find.byKey(const ValueKey<String>('book_play_测试书')), findsNothing);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing, reason: '书格不应再有播放按钮');
    expect(find.byIcon(Icons.more_horiz_rounded), findsWidgets, reason: '书格要有可见的更多入口');

    await tester.tap(find.byType(BookCover).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(WebDavBookDetailPage), findsOneWidget);
  });

  testWidgets('长按书格弹出统一操作面板', (tester) async {
    await pumpLibrary(tester);

    await tester.longPress(find.byType(BookCover).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AppSheetHeader), findsOneWidget);
    expect(find.text('webdav.open_detail'), findsOneWidget);
  });

  testWidgets('书格右下角「更多」也能打开同一面板', (tester) async {
    await pumpLibrary(tester);

    await tester.tap(find.byIcon(Icons.more_horiz_rounded).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AppSheetHeader), findsOneWidget);
    expect(find.text('webdav.open_detail'), findsOneWidget);
  });

  testWidgets('筛选栏：搜索入口和筛选按钮都在，点搜索进入搜索态', (tester) async {
    await pumpLibrary(tester);

    expect(find.text('webdav.search_hint'), findsOneWidget);
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    await tester.tap(find.text('webdav.search_hint'));
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget, reason: '点搜索栏应进入 AppBar 搜索态');
  });

  testWidgets('1.3 倍系统字号：书格不溢出、书名/状态仍可见', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpLibrary(tester);

    // RenderFlex overflow 在 debug 下会作为异常抛出：这里必须为空。
    expect(tester.takeException(), isNull, reason: '1.3 倍字号下书格不能溢出');
    expect(gridTitle('测试书'), findsOneWidget);
    expect(gridTitle('测试书四'), findsOneWidget, reason: '第二行书格仍要完整显示');
    expect(find.byKey(const ValueKey<String>('book_play_测试书')), findsNothing);
  });

  testWidgets('平板宽度：4 列书格，前 4 本同一行', (tester) async {
    await pumpLibrary(tester, width: 1024);

    final covers = find.byType(BookCover);
    final first = tester.getRect(covers.at(0));
    final second = tester.getRect(covers.at(1));
    final third = tester.getRect(covers.at(2));
    final fourth = tester.getRect(covers.at(3));
    expect(first.top, closeTo(second.top, 0.5));
    expect(second.top, closeTo(third.top, 0.5));
    expect(third.top, closeTo(fourth.top, 0.5), reason: '1024 宽应排 4 列');
    expect(fourth.left, greaterThan(third.left));
  });

  testWidgets('每张书卡都套 RepaintBoundary：角标变化不拖累邻卡重绘', (tester) async {
    await pumpLibrary(tester);

    // 逐张可见封面检查：到根的路上必须先过一层卡片自己的 RepaintBoundary。
    final covers = find.byType(BookCover);
    expect(covers, findsWidgets);
    for (var i = 0; i < tester.widgetList(covers).length; i++) {
      expect(
        find.ancestor(of: covers.at(i), matching: find.byType(RepaintBoundary)),
        findsWidgets,
        reason: '第 $i 张书卡缺少重绘边界',
      );
    }
  });
}
