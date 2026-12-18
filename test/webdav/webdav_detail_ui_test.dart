import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 详情页视觉结构：3:4 封面头图、珊瑚主按钮、行式章节列表、底部续播栏。
/// 目录缓存预热，不产生真实网络请求。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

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
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    // 有已保存元数据：跳过自动刮削（否则会访问豆瓣）。
    WebDavMetadata.save(
      '/dav/测试书',
      const WebDavMeta(title: '测试书', author: '作者甲', description: '', coverUrl: '', narrator: '演播乙'),
    );
    // 预热目录缓存：三集音频，详情页直接出列表。
    WebDavDirCache.put(WebDavApi(config), '/dav/测试书', [
      const WebDavEntry(hrefPath: '/dav/测试书/01.mp3', name: '01.mp3', isCollection: false, contentLength: 1048576),
      const WebDavEntry(hrefPath: '/dav/测试书/02.mp3', name: '02.mp3', isCollection: false, contentLength: 2097152),
      const WebDavEntry(hrefPath: '/dav/测试书/03.mp3', name: '03.mp3', isCollection: false, contentLength: 3145728),
    ]);
  });

  testWidgets('详情页：封面 3:4、珊瑚主按钮、章节行与底部续播栏', (tester) async {
    await tester.pumpWidget(GetMaterialApp(
      home: const WebDavBookDetailPage(config: config, bookPath: '/dav/测试书', bookName: '测试书'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));

    // 书名在顶栏与头图各出现一次。
    expect(find.text('测试书'), findsWidgets);
    expect(tester.takeException(), isNull);

    // 头图封面 3:4（约 120×160）。
    final cover = find.byType(BookCover).first;
    final coverSize = tester.getSize(cover);
    expect(coverSize.width, 120);
    expect(coverSize.height, 160);

    // 主操作按钮为珊瑚色大按钮（头图 + 底部续播栏各一个）。
    final headerAction = find.byKey(const ValueKey<String>('detail_header_action'));
    final bottomAction = find.byKey(const ValueKey<String>('detail_bottom_action'));
    expect(headerAction, findsOneWidget);
    expect(bottomAction, findsOneWidget);
    expect(tester.widget<AppGradientButton>(headerAction).label, 'webdav.play_from_start');
    final headerRect = tester.getRect(headerAction);
    expect(headerRect.height, greaterThanOrEqualTo(50));

    // 章节行：集号 01/02/03 与文件大小状态行。
    expect(find.text('01'), findsOneWidget);
    expect(find.text('02'), findsOneWidget);
    expect(find.text('03'), findsOneWidget);
    expect(find.text('1.0 MB'), findsOneWidget);

    // 章节列表标题使用统一的分组标题组件。
    expect(find.text('webdav.chapter_list'), findsOneWidget);
  });
}
