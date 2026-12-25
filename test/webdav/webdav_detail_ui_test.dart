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

/// 详情页视觉结构：3:4 封面头图、头图不放播放按钮（简介在头图下方）、行式章节列表、
/// 底部续播栏。目录缓存预热，不产生真实网络请求。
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

  testWidgets('详情页：封面 3:4、头图不放播放按钮、章节行与底部续播栏（两个同款描边按钮）', (tester) async {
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

    // 头图不放播放按钮：主操作只在底部续播栏，整页没有实心主色大按钮。
    expect(find.byKey(const ValueKey<String>('detail_header_action')), findsNothing);
    expect(find.byType(AppGradientButton), findsNothing);

    // 底部续播栏：主操作（开始播放）和「从头」是同一套描边按钮样式。
    final bottomAction = find.byKey(const ValueKey<String>('detail_bottom_action'));
    final replay = find.byKey(const ValueKey<String>('detail_bottom_replay'));
    expect(bottomAction, findsOneWidget);
    expect(replay, findsOneWidget);
    expect(find.descendant(of: bottomAction, matching: find.text('webdav.play_from_start')), findsOneWidget);
    expect(find.descendant(of: replay, matching: find.text('webdav.replay')), findsOneWidget);
    final mainStyle = tester.widget<OutlinedButton>(bottomAction).style!;
    final replayStyle = tester.widget<OutlinedButton>(replay).style!;
    expect(mainStyle.side?.resolve({}), replayStyle.side?.resolve({}), reason: '边框要和「从头」一样');
    expect(mainStyle.backgroundColor?.resolve({}), replayStyle.backgroundColor?.resolve({}), reason: '背景要和「从头」一样（都是透明描边）');
    expect(mainStyle.foregroundColor?.resolve({}), replayStyle.foregroundColor?.resolve({}));
    expect(mainStyle.shape?.resolve({}), replayStyle.shape?.resolve({}));
    expect(tester.getSize(bottomAction).height, greaterThanOrEqualTo(44));

    // 章节行：集号 01/02/03 与文件大小状态行。
    expect(find.text('01'), findsOneWidget);
    expect(find.text('02'), findsOneWidget);
    expect(find.text('03'), findsOneWidget);
    expect(find.text('1.0 MB'), findsOneWidget);

    // 章节列表标题使用统一的分组标题组件。
    expect(find.text('webdav.chapter_list'), findsOneWidget);
  });

  testWidgets('详情页：有简介时在头图下方显示「简介」块，点一下展开 / 收起', (tester) async {
    const book = '/dav/有简介的书';
    WebDavMetadata.save(
      book,
      const WebDavMeta(title: '有简介的书', author: '作者甲', description: '这是内容简介的第一行。', coverUrl: ''),
    );
    WebDavDirCache.put(WebDavApi(config), book, [
      const WebDavEntry(hrefPath: '/dav/有简介的书/01.mp3', name: '01.mp3', isCollection: false, contentLength: 1048576),
    ]);
    await tester.pumpWidget(GetMaterialApp(
      home: const WebDavBookDetailPage(config: config, bookPath: book, bookName: '有简介的书'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));

    // 简介块在头图卡片里：小标题 + 正文 + 展开入口；头图那一块仍然没有播放按钮。
    expect(find.text('webdav.description'), findsOneWidget);
    expect(find.text('这是内容简介的第一行。'), findsOneWidget);
    expect(find.text('webdav.desc_expand'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_header_action')), findsNothing);

    await tester.tap(find.text('webdav.desc_expand'));
    await tester.pump();
    expect(find.text('webdav.desc_collapse'), findsOneWidget);
    expect(find.text('webdav.desc_expand'), findsNothing);
  });
}
