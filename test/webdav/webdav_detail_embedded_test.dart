import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 详情页里的内嵌章节：
/// * 整本一个 M4B：章节目录替掉文件列表，章名、时长、按章报的进度；
/// * 点一章从那章开头播；
/// * 文件多的书不主动翻章节，长按才读，读了记回页面。
///
/// 「读文件」换成内存里的真实样本，「开播」换成只记参数的假实现：这里测的是
/// 页面怎么用它们，不碰磁盘和网络（widget 测试里真实的磁盘 IO 不可靠）。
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

  Uint8List fixture(String name) => File('test/fixtures/chapters/$name').readAsBytesSync();

  var reads = 0;
  final plays = <(int?, double)>[];

  // 路径插件：书架封面那条链会去拿应用目录，没有插件就抛异常。指到一个临时目录。
  final pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory temp;

  /// 这本书只有一个文件（整本一个 M4B）。
  void singleFileBook(String book, String file, {int size = 20670}) {
    WebDavMetadata.save(
      book,
      const WebDavMeta(title: '雪中悍刀行', author: '烽火', description: '', coverUrl: '', narrator: ''),
    );
    WebDavDirCache.put(WebDavApi(config), book, [
      WebDavEntry.under(book, file, size: size),
    ]);
  }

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
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    temp = Directory.systemTemp.createTempSync('wdav_detail_embedded_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
    WebDavChapters.resetForTesting();
    WebDavDirCache.clear();
    reads = 0;
    plays.clear();
    WebDavBookDetailPage.playOverrideForTesting = (fromIndex, position) async {
      plays.add((fromIndex, position));
      return true;
    };
  });

  tearDown(() async {
    WebDavBookDetailPage.playOverrideForTesting = null;
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  /// 任何文件都当成 [name] 这个样本来读，顺手数读了几次。
  void serve(String name) {
    final bytes = fixture(name);
    WebDavChapters.readerOverrideForTesting = (_, _) {
      reads++;
      return MemoryAudioByteReader(bytes);
    };
  }

  Future<void> openDetail(WidgetTester tester, String book) async {
    // 屏幕拉高：一章一行的目录要能看到第三章以后（列表只建看得见的行）。
    tester.view.physicalSize = const Size(430, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    // 列目录、读章节的路上有插件调用（拿缓存目录）这种真实异步：要在 runAsync
    // 里让真实事件循环跑一会儿。
    await tester.runAsync(() async {
      await tester.pumpWidget(GetMaterialApp(
        key: UniqueKey(),
        home: WebDavBookDetailPage(config: config, bookPath: book, bookName: '书'),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
  }

  /// 面板一打开就去读章节，路上有插件调用、写缓存文件这种真实异步：回到真实
  /// 事件循环里跑几轮让它走完；给了 [until] 就等到它出现为止（最多 10 秒，
  /// 全量测试并行跑时机器很忙，2 秒会偶发不够）。
  Future<void> settleIo(WidgetTester tester, {Finder? until}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (until == null || until.evaluate().isNotEmpty) break;
    }
  }

  testWidgets('整本一个 M4B：章节目录替掉文件列表，章名和时长都在', (tester) async {
    serve('chpl.m4b');
    singleFileBook('/dav/整本', '雪中.m4b');
    await openDetail(tester, '/dav/整本');
    // macOS CI 比本机慢：章节解析完到列表建出来还有一拍，等标题出现再断言。
    await settleIo(tester, until: find.text('第一章 雪中悍刀行'));

    expect(reads, 1, reason: '只有一个文件的书一定去读它的章节');
    for (final title in ['第一章 雪中悍刀行', 'Chapter Two', '第三节 Chapter & <Special> "Chars"']) {
      expect(find.text(title), findsOneWidget);
    }
    // 时长：3.25 秒、3.75 秒、2 秒。
    expect(find.text('00:03'), findsNWidgets(2));
    expect(find.text('00:02'), findsOneWidget);
    // 文件自己还在（章节目录上面一行），不再是带序号的章节行。
    expect(find.byKey(const ValueKey<String>('detail_embedded_file')), findsOneWidget);
    expect(find.text('雪中'), findsOneWidget);
    expect(find.text('20 KB'), findsOneWidget, reason: '文件自己那行带着大小');

    // 标签、没开始听时的进度都按章算（标签是「图标 + 文字」的富文本）。
    expect(find.textContaining('webdav.embedded_count', findRichText: true), findsOneWidget);
    expect(find.textContaining('webdav.chapter_count', findRichText: true), findsNothing);
    expect(find.text('webdav.chapter_total'), findsOneWidget);
    expect(find.text('webdav.not_started'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点一章：从这一章的开头播，不跳去播放页', (tester) async {
    serve('track.m4b');
    singleFileBook('/dav/整本', '雪中.m4b');
    await openDetail(tester, '/dav/整本');

    await tester.tap(find.text('Chapter Two'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(plays, hasLength(1));
    expect(plays.single.$1, 0, reason: '整本只有这一个文件');
    expect(plays.single.$2, closeTo(3.25, 0.001), reason: '第二章从 3.25 秒开始');
    expect(find.byType(WebDavBookDetailPage), findsOneWidget, reason: '留在详情页');
  });

  testWidgets('上次听到第几章：头图按章报进度，那一章高亮并显示章内位置', (tester) async {
    serve('chpl.m4b');
    const book = '/dav/整本';
    singleFileBook(book, '雪中.m4b');
    // 上次听到 4 秒：落在第二章（3.25~7.0）里。
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: book,
        fileIndex: 0,
        fileName: '雪中.m4b',
        filePath: '雪中.m4b',
        positionInFile: 4.0,
        fileDuration: 9.0,
        fileCount: 1,
        updatedAt: DateTime.now().toIso8601String(),
      ),
      scopeKey: scope,
    );
    await openDetail(tester, book);

    final line = tester.widget<Text>(find.byKey(const ValueKey<String>('detail_chapter_line')));
    expect(line.data, startsWith('webdav.listening_chapter'));
    expect(line.data, endsWith('00:04'), reason: '文件里的位置照旧报');
    final name = tester.widget<Text>(find.byKey(const ValueKey<String>('detail_chapter_name')));
    expect(name.data, 'Chapter Two');
    expect(find.text('webdav.chapter_total'), findsNothing, reason: '有进度了就不再报总时长');

    // 第二章那一行：章内时间在，续播的箭头在；别的行没有。
    final row = find.byKey(const ValueKey<String>('detail_embedded_chapter_1'));
    expect(find.descendant(of: row, matching: find.byKey(const ValueKey<String>('detail_chapter_time'))), findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.play_arrow_rounded)), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_chapter_time')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件里没写章节的单文件书：还是原来的文件列表', (tester) async {
    serve('plain.m4a');
    singleFileBook('/dav/单文件', '001.m4a');
    await openDetail(tester, '/dav/单文件');

    expect(reads, 1);
    expect(find.byKey(const ValueKey<String>('detail_embedded_file')), findsNothing);
    expect(find.text('001'), findsOneWidget);
    expect(find.textContaining('webdav.chapter_count', findRichText: true), findsOneWidget);
    expect(find.textContaining('webdav.embedded_count', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件多的书：小文件不主动翻章节；长按那一集才读，点面板里的一章跳过去', (tester) async {
    serve('track.m4b');
    const book = '/dav/多文件';
    WebDavMetadata.save(
      book,
      const WebDavMeta(title: '多文件', author: '', description: '', coverUrl: '', narrator: ''),
    );
    WebDavDirCache.put(WebDavApi(config), book, [
      for (final name in ['01.mp3', '02.mp3', '03.mp3'])
        WebDavEntry.under(book, name, size: 1024 * 1024),
    ]);
    await openDetail(tester, book);

    expect(reads, 0, reason: '一集 1 MB 的书不为章节去逐个读文件');
    for (final name in ['01', '02', '03']) {
      expect(find.text(name), findsOneWidget);
    }

    await tester.longPress(find.text('02'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await settleIo(tester, until: find.byKey(const ValueKey<String>('file_sheet_chapter_0')));
    expect(reads, 1, reason: '长按才读这个文件');
    await tester.pumpAndSettle();
    expect(find.text('webdav.embedded_in_file'), findsOneWidget);
    expect(find.text('第一章 雪中悍刀行'), findsOneWidget);
    expect(find.text('webdav.audio_info_unavailable'), findsOneWidget, reason: '没缓存过，看不了音频信息');

    await tester.tap(find.byKey(const ValueKey<String>('file_sheet_chapter_2')));
    await tester.pumpAndSettle();
    expect(plays, hasLength(1));
    expect(plays.single.$1, 1, reason: '第二集');
    expect(plays.single.$2, closeTo(7.0, 0.001), reason: '第三章从 7 秒开始');
    expect(find.text('第一章 雪中悍刀行'), findsNothing, reason: '面板关了');

    // 读到的章节记回页面：那一集下面标出它带几章。
    final subtitle = tester.widget<Text>(find.byKey(const ValueKey<String>('detail_file_subtitle_1')));
    expect(subtitle.data, 'webdav.embedded_count · 1.0 MB');
    expect(
      tester.widget<Text>(find.byKey(const ValueKey<String>('detail_file_subtitle_0'))).data,
      '1.0 MB',
      reason: '没读过的集还是只写大小',
    );
    expect(tester.takeException(), isNull);
  });
}
