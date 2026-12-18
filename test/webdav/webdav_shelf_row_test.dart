import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 书架书行（参考列表书架）的回归：
/// 3:4 封面、书名/作者/状态行层级、圆形播放键命中区、长按菜单。
///
/// 测试环境没加载翻译，界面文字显示的是键名（如 webdav.not_listened）。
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
        'at': '2026-12-18T10:00:00.000',
        'top': {'/dav': 'book'},
        'books': [
          {'p': '/dav/测试书', 'n': '测试书', 's': '测试书'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    // 作者/演播走刮削元数据（书架行第二行）。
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

  Future<void> pumpLibrary(WidgetTester tester) async {
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  /// 书行里的书名（17pt/600），不是上面分节标题（13.5pt）。
  Finder rowTitle() => find.byWidgetPredicate(
        (widget) => widget is Text && widget.data == '测试书' && widget.style?.fontSize == 17,
      );

  testWidgets('书行结构：3:4 封面、17pt 书名、13pt 作者行、珊瑚状态行', (tester) async {
    await pumpLibrary(tester);

    expect(rowTitle(), findsOneWidget);
    final title = tester.widget<Text>(rowTitle());
    expect(title.style?.fontWeight, FontWeight.w600);
    expect(title.maxLines, 2);

    // 3:4 封面（约 62 宽）。
    final cover = find.byType(BookCover).first;
    final coverSize = tester.getSize(cover);
    expect(coverSize.width / coverSize.height, closeTo(3 / 4, 0.02));
    expect(coverSize.width, closeTo(62, 0.5));

    // 作者/演播 13pt 次级色。
    final authorLine = find.text('作者甲 · webdav.narrator 演播乙');
    expect(authorLine, findsOneWidget);
    expect(tester.widget<Text>(authorLine).style?.fontSize, 13);

    // 未收听状态行 13pt 珊瑚色。
    final status = find.text('webdav.not_listened');
    expect(status, findsOneWidget);
    final statusText = tester.widget<Text>(status);
    expect(statusText.style?.fontSize, 13);
    expect(statusText.style?.color, Theme.of(tester.element(status)).colorScheme.primary);
  });

  testWidgets('圆形播放键在右侧，命中区不小于 44pt', (tester) async {
    await pumpLibrary(tester);

    final hit = find.byKey(const ValueKey<String>('book_play_测试书'));
    expect(hit, findsOneWidget);
    final size = tester.getSize(hit);
    expect(size.width, greaterThanOrEqualTo(44));
    expect(size.height, greaterThanOrEqualTo(44));
    expect(find.descendant(of: hit, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);

    // 位于书行文字区右侧。
    final hitRect = tester.getRect(hit);
    final titleRect = tester.getRect(rowTitle());
    expect(hitRect.left, greaterThan(titleRect.right));
  });

  testWidgets('长按书行弹出统一操作面板', (tester) async {
    await pumpLibrary(tester);

    await tester.longPress(rowTitle());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AppSheetHeader), findsOneWidget);
    expect(find.text('webdav.open_detail'), findsOneWidget);
  });
}
