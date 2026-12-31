import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 详情页增强：纯过滤/分页函数 + 大书搜索/翻页/两段定位 widget + 单集缓存删除。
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
  final scope = WebDavApi(config).scopeKey;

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
  });

  group('详情页纯函数', () {
    final rows = <({String title, int index})>[
      (title: 'CD1', index: -1),
      (title: '', index: 0),
      (title: '', index: 1),
      (title: 'CD2', index: -1),
      (title: '', index: 2),
    ];
    final names = ['01 序章.mp3', '02 第一章.mp3', '01 第二章.mp3'];

    test('搜索过滤：忽略分组空标题行、按文件名不区分大小写匹配，空查询原样返回', () {
      final filtered = WebDavBookDetailPage.filterChapterRows(rows, '第二章', (i) => names[i]);
      expect(filtered.map((r) => r.index), [2]);
      expect(identical(WebDavBookDetailPage.filterChapterRows(rows, '   ', (i) => names[i]), rows), isTrue);
      expect(WebDavBookDetailPage.filterChapterRows(rows, 'zzzz', (i) => names[i]), isEmpty);
    });

    test('分页切片：300 一页，末页 clamp 与边界不越界', () {
      final many = [for (var i = 0; i < 305; i++) (title: '', index: i)];
      expect(WebDavBookDetailPage.pageCountFor(305), 2);
      expect(WebDavBookDetailPage.pageCountFor(0), 1);
      expect(WebDavBookDetailPage.chapterPageSlice(many, 0).length, 300);
      expect(WebDavBookDetailPage.chapterPageSlice(many, 1).first.index, 300);
      expect(WebDavBookDetailPage.chapterPageSlice(many, 99).length, 5, reason: '越界页码 clamp 到最后一页');
      expect(WebDavBookDetailPage.pageForRowIndex(320), 1);
      expect(WebDavBookDetailPage.showChapterSearch(19), isFalse);
      expect(WebDavBookDetailPage.showChapterSearch(20), isTrue);
    });

    test('内嵌章节按章名过滤返回原下标', () {
      final chapters = [
        const WebDavChapter(title: '序', startMs: 0),
        const WebDavChapter(title: '长安', startMs: 60000),
        const WebDavChapter(title: '洛阳', startMs: 120000),
      ];
      expect(WebDavBookDetailPage.filterEmbeddedIndices(chapters, '安'), [1]);
      expect(WebDavBookDetailPage.filterEmbeddedIndices(chapters, ''), [0, 1, 2]);
    });
  });

  test('deleteCachedEpisode：只删目标集文件并从 manifest 移除该项，保留其它集与 total；拒绝路径穿越', () async {
    final temp = await Directory.systemTemp.createTemp('wdav_del_one_');
    addTearDown(() async {
      WebDavCacheManager.cacheRootOverride = null;
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}cache';
    final root = await WebDavCacheManager.cacheRoot();
    final dirName = WebDavCacheManager.bookDirName('/dav/甲书');
    final dir = Directory('${root.path}${Platform.pathSeparator}$scope${Platform.pathSeparator}$dirName');
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(List<int>.filled(10, 1));
    await File('${dir.path}${Platform.pathSeparator}02.mp3').writeAsBytes(List<int>.filled(10, 2));
    final part = File('${dir.path}${Platform.pathSeparator}03.mp3.part');
    await part.writeAsBytes(List<int>.filled(5, 3));

    Map<String, dynamic> entryOf(int size) => {'size': size, 'listed': size};
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': '/dav/甲书',
      'bookName': '甲书',
      'total': 3,
      'expected': ['01.mp3', '02.mp3', '03.mp3'],
      'files': {
        '01.mp3': entryOf(10),
        '02.mp3': entryOf(10),
      },
    }));

    // 路径穿越不合法：直接拒绝且不动外部文件。
    final outside = File('${dir.parent.path}${Platform.pathSeparator}outside.mp3');
    await outside.writeAsBytes(List<int>.filled(4, 4));
    expect(await WebDavCacheManager.deleteCachedEpisode('/dav/甲书', '../outside.mp3', scopeKey: scope), isFalse);
    expect(await outside.exists(), isTrue);

    final ok = await WebDavCacheManager.deleteCachedEpisode('/dav/甲书', '02.mp3', scopeKey: scope);
    expect(ok, isTrue);
    expect(await File('${dir.path}${Platform.pathSeparator}02.mp3').exists(), isFalse);
    expect(await File('${dir.path}${Platform.pathSeparator}01.mp3').exists(), isTrue);
    final manifest = jsonDecode(await File('${dir.path}${Platform.pathSeparator}manifest.json').readAsString()) as Map;
    expect((manifest['files'] as Map).containsKey('02.mp3'), isFalse);
    expect((manifest['files'] as Map).containsKey('01.mp3'), isTrue);
    expect(manifest['total'], 3);
    expect(manifest['expected'], ['01.mp3', '02.mp3', '03.mp3']);

    // 残片也一并清掉。
    expect(await WebDavCacheManager.deleteCachedEpisode('/dav/甲书', '03.mp3', scopeKey: scope), isTrue);
    expect(await part.exists(), isFalse);
  });

  testWidgets('350 集大书：搜索过滤、翻页与两段定位（含清掉过滤词后跨页定位）', (tester) async {
    const book = '/dav/大书350';
    WebDavMetadata.save(
      book,
      const WebDavMeta(title: '大书350', author: '', description: '', coverUrl: ''),
    );
    final entries = <WebDavEntry>[
      for (var i = 1; i <= 350; i++)
        WebDavEntry(
          hrefPath: '$book/第$i集.mp3',
          name: '第$i集.mp3',
          isCollection: false,
          contentLength: 1048576,
        ),
    ];
    WebDavDirCache.put(WebDavApi(config), book, entries);
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: book,
        fileIndex: 319,
        fileName: '第320集.mp3',
        filePath: '第320集.mp3',
        positionInFile: 12,
        fileDuration: 300,
        fileCount: 350,
        updatedAt: '2026-12-30T10:00:00.000',
      ),
      scopeKey: scope,
    );
    await tester.runAsync(() async => WebDavStore.flushWrites());

    await tester.pumpWidget(GetMaterialApp(
      home: const WebDavBookDetailPage(config: config, bookPath: book, bookName: '大书350'),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));

    // 搜索框出现；初始分页标签为 1/2 页。
    debugDumpApp();
    expect(find.byKey(const ValueKey<String>('detail_chapter_search')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_chapter_page_label')), findsOneWidget);

    // 搜到唯一一集：第 250 集行文本显示出来（用 widgetWithText 排除搜索框 EditableText）。
    await tester.enterText(find.byKey(const ValueKey<String>('detail_chapter_search')), '第250集');
    await tester.pump();
    expect(find.byWidgetPredicate((w) => w is Text && w.data == '第250集'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_chapter_page_label')), findsNothing, reason: '过滤后只有 1 条不再分页');

    // 手动翻页验证分页控件可用（回到空查询后下一页到第 2 页、再上一页回第 1 页）。
    await tester.tap(find.byKey(const ValueKey<String>('detail_chapter_search_clear')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('detail_chapter_next_page')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final prevAfterNext = tester.widget<TextButton>(find.byKey(const ValueKey<String>('detail_chapter_prev_page')));
    expect(prevAfterNext.onPressed, isNotNull, reason: '翻到第 2 页后上一页按钮可用');
    expect(find.byWidgetPredicate((w) => w is Text && w.data == '第1集'), findsNothing, reason: '第 2 页不再显示第 1 页首行');

    // 搜不到时显示空提示。
    await tester.enterText(find.byKey(const ValueKey<String>('detail_chapter_search')), '完全不存在xyz');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('detail_chapter_search_empty')), findsOneWidget);

    // 两段定位：目标在第 2 页（下标 319），当前搜索词把它滤掉了——定位应先清搜索、
    // 翻到第 2 页，再 ensureVisible 滚到该行。
    final locate = find.byKey(const ValueKey<String>('detail_locate_playing'));
    await tester.ensureVisible(locate);
    await tester.pump();
    await tester.tap(locate);
    await tester.pump(); // 完成 endOfFrame 阶段
    await tester.pump(const Duration(milliseconds: 300)); // ensureVisible 动画

    expect(tester.takeException(), isNull);
    expect(find.byWidgetPredicate((w) => w is Text && w.data == '第320集'), findsOneWidget, reason: '跨页定位后第 320 集真实滚入屏幕可见');
  });
}
