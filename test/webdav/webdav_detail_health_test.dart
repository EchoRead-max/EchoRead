import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 详情页里的音频体检：0 字节的从清单上直接标出来（不联网）；提示条点开看
/// 是哪几个文件、什么毛病。长按某一集：读不出章节时顺带看一眼开头是不是音频，
/// 给一句人话原因。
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
  const book = '/books/体检';
  final pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory temp;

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
    temp = Directory.systemTemp.createTempSync('wdav_detail_health_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
    WebDavChapters.resetForTesting();
    WebDavChapters.readerOverrideForTesting = (_, _) => throw StateError('not supposed to be read');
    WebDavDirCache.clear();
  });

  tearDown(() async {
    WebDavEnergySaver.resetForTesting();
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  void seed(List<WebDavEntry> files) {
    WebDavMetadata.save(
      book,
      const WebDavMeta(title: '体检的书', author: '', description: '', coverUrl: '', narrator: ''),
    );
    WebDavDirCache.put(WebDavApi(config), book, files);
  }

  Future<void> openDetail(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(GetMaterialApp(
        key: UniqueKey(),
        home: WebDavBookDetailPage(config: config, bookPath: book, bookName: '体检的书'),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
  }

  Future<void> settleIo(WidgetTester tester, {Finder? until}) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (until == null || until.evaluate().isNotEmpty) break;
    }
  }

  testWidgets('0 字节的文件自动标出来；点开是哪几个、什么毛病', (tester) async {
    seed([
      WebDavEntry.under(book, '01.mp3', size: 1024 * 1024),
      WebDavEntry.under(book, '空了.mp3', size: 0),
      WebDavEntry.under(book, '02.mp3', size: 1024 * 1024),
    ]);
    await openDetail(tester);
    await settleIo(tester);
    final e0 = tester.takeException();
    expect(e0, isNull, reason: '载入后就有异常: $e0');

    final bar = find.byKey(const ValueKey<String>('detail_health_warning'));
    expect(bar, findsOneWidget, reason: '0 字节从清单上就知道，不用联网');
    expect(find.textContaining('webdav.health_suspicious', findRichText: true), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_health_scan')), findsOneWidget);

    await tester.tap(find.textContaining('webdav.health_suspicious'), warnIfMissed: true);
    await tester.pumpAndSettle();
    final e1 = tester.takeException();
    expect(e1, isNull, reason: '弹窗打开时就有异常: $e1');
    expect(find.byType(AlertDialog), findsOneWidget, reason: '点提示条应打开体检详情');
    expect(find.text('空了'), findsOneWidget);
    expect(find.textContaining('webdav.health_empty', findRichText: true), findsOneWidget);
    expect(find.text('webdav.health_hint'), findsOneWidget);
    await tester.tap(find.text('webdav.confirm'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('低电量模式：「检查一遍」被挡住，不联网体检', (tester) async {
    seed([
      WebDavEntry.under(book, '01.mp3', size: 1024 * 1024),
      WebDavEntry.under(book, '空了.mp3', size: 0),
    ]);
    await openDetail(tester);
    await settleIo(tester);
    WebDavEnergySaver.overrideForTesting = () => true;

    await tester.tap(find.textContaining('webdav.health_suspicious'), warnIfMissed: false);
    await settleIo(tester);
    // 被挡住：没有扫描进度，清单上的问题也一个没多（没发任何体检请求）。
    expect(find.textContaining('webdav.health_scanning', findRichText: true), findsNothing);
    expect(find.byKey(const ValueKey<String>('detail_health_issue_${'/books/体检/空了.mp3'}')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('清单上看不出来时：提示条不出现，「检查一遍」不在此处', (tester) async {
    seed([
      WebDavEntry.under(book, '01.mp3', size: 1024 * 1024),
      WebDavEntry.under(book, '02.mp3', size: 1024 * 1024),
    ]);
    await openDetail(tester);
    await settleIo(tester);
    expect(find.byKey(const ValueKey<String>('detail_health_warning')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按某一集：读不出章节时看一眼开头，坏了给原因', (tester) async {
    seed([WebDavEntry.under(book, '坏.mp3', size: 1024 * 1024)]);
    await openDetail(tester);
    await settleIo(tester);

    await tester.longPress(find.text('坏'));
    await settleIo(tester, until: find.byKey(const ValueKey<String>('file_sheet_health')));
    expect(find.byKey(const ValueKey<String>('file_sheet_health')), findsOneWidget);
    // 测试环境里 HTTP 一律 400：读不出来 → 「链接或网络可能有问题」。
    expect(find.textContaining('webdav.health_unreadable', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
