import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 详情页里的集号体检：行首按文件名里认出的集号显示；缺集 / 重号 / 乱序在列表
/// 上方给一条提示，点开看是哪几集。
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
    temp = Directory.systemTemp.createTempSync('wdav_detail_episode_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
    WebDavChapters.resetForTesting();
    // 小文件、不在播：详情页不会为它们去读内嵌章节。真读了也当没有。
    WebDavChapters.readerOverrideForTesting = (_, _) =>
        throw StateError('these files are not supposed to be read');
    WebDavDirCache.clear();
  });

  tearDown(() async {
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  void book(String path, List<String> names) {
    WebDavMetadata.save(
      path,
      const WebDavMeta(title: '缺集的书', author: '', description: '', coverUrl: '', narrator: ''),
    );
    WebDavDirCache.put(WebDavApi(config), path, [
      for (final name in names) WebDavEntry.under(path, name, size: 1024 * 1024),
    ]);
  }

  Future<void> openDetail(WidgetTester tester, String path) async {
    tester.view.physicalSize = const Size(430, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(GetMaterialApp(
        key: UniqueKey(),
        home: WebDavBookDetailPage(config: config, bookPath: path, bookName: '书'),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
  }

  testWidgets('缺集：列表上方一条提示，点开看是哪几集；行首的号不往前挪', (tester) async {
    const path = '/dav/缺了第3集';
    book(path, ['01.mp3', '02.mp3', '04.mp3', '05.mp3']);
    await openDetail(tester, path);

    // 文件名本身就只是集号：标题里有了，行首不重复；更不会把它编成 1、2、3、4。
    for (final name in ['01', '02', '04', '05']) {
      expect(find.text(name), findsOneWidget, reason: name);
    }
    expect(find.text('1'), findsNothing);
    expect(find.text('3'), findsNothing);

    final warning = find.byKey(const ValueKey<String>('detail_episode_warning'));
    expect(warning, findsOneWidget);
    expect(find.descendant(of: warning, matching: find.textContaining('webdav.episode_missing')), findsOneWidget);

    await tester.tap(warning);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('detail_episode_issue_webdav.episode_missing_list')), findsOneWidget);
    expect(find.text('webdav.episode_anomaly_hint'), findsOneWidget);
    await tester.tap(find.text('webdav.confirm'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('detail_episode_issue_webdav.episode_missing_list')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('集号写在名字里的：行首显示认出的集号', (tester) async {
    const path = '/dav/第N集';
    book(path, ['第3集 道士下山.mp3', '第4集 武当.mp3']);
    await openDetail(tester, path);

    expect(find.text('3'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_episode_warning')), findsNothing, reason: '整整齐齐的不提示');
    expect(tester.takeException(), isNull);
  });

  testWidgets('文件名没规律的书：行首照旧按顺序编，也不提示', (tester) async {
    const path = '/dav/没集号';
    book(path, ['序章.mp3', '风起.mp3', '云涌.mp3']);
    await openDetail(tester, path);

    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('detail_episode_warning')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('按集号重排：弹窗里开启后清单按集号排，乱序提示消失；可再关掉', (tester) async {
    const path = '/dav/重号乱序';
    book(path, ['A 第1集.mp3', 'B 第10集.mp3', 'C 第2集.mp3']);
    await openDetail(tester, path);

    final warning = find.byKey(const ValueKey<String>('detail_episode_warning'));
    expect(warning, findsOneWidget);
    await tester.tap(warning);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('episode_sort_toggle')), findsOneWidget);

    // 开启：弹窗关掉、清单按集号重排（A、C、B）。重排在真实异步链里落地，
    // 轮询等顺序真正切换（pumpAndSettle 会在链走完前提前返回）。
    await tester.tap(find.byKey(const ValueKey<String>('episode_sort_toggle')));
    double topB = 0;
    double topC = 0;
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      topC = tester.getTopLeft(find.text('C 第2集')).dy;
      topB = tester.getTopLeft(find.text('B 第10集')).dy;
      if (topC < topB) break;
    }
    expect(topC < topB, isTrue, reason: '第 2 集应排在第 10 集前面');
    expect(find.textContaining('webdav.episode_sort_applied', findRichText: true), findsOneWidget, reason: '条变成「已按集号重排」');
    expect(find.byKey(const ValueKey<String>('detail_episode_warning')), findsOneWidget, reason: '条还在，点开能关掉');

    // 再关掉：回到文件名顺序（A、B、C），警告条回来。同样轮询等切换。
    await tester.tap(find.byKey(const ValueKey<String>('detail_episode_warning')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('episode_sort_toggle')));
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      final a2 = tester.getTopLeft(find.text('A 第1集')).dy;
      final b2 = tester.getTopLeft(find.text('B 第10集')).dy;
      final c2 = tester.getTopLeft(find.text('C 第2集')).dy;
      if (a2 < b2 && b2 < c2) break;
    }
    final a3 = tester.getTopLeft(find.text('A 第1集')).dy;
    final b3 = tester.getTopLeft(find.text('B 第10集')).dy;
    final c3 = tester.getTopLeft(find.text('C 第2集')).dy;
    expect(a3 < b3 && b3 < c3, isTrue, reason: '关掉后回到文件名顺序（A、B、C）');
    expect(find.byKey(const ValueKey<String>('detail_episode_warning')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重号和乱序也提示', (tester) async {
    const path = '/dav/重号乱序';
    // 按名字排序是 A、B、C、D：集号却是 1、10、2、2——第 2 集排到了第 10 集后面，
    // 还出现了两次。
    book(path, ['A 第1集.mp3', 'B 第10集.mp3', 'C 第2集.mp3', 'D 第2集.mp3']);
    await openDetail(tester, path);

    final warning = find.byKey(const ValueKey<String>('detail_episode_warning'));
    expect(warning, findsOneWidget);
    expect(find.descendant(of: warning, matching: find.textContaining('webdav.episode_out_of_order')), findsOneWidget);
    expect(find.descendant(of: warning, matching: find.textContaining('webdav.episode_duplicates')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
