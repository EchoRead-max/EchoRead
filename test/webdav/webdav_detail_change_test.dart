import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_change_test_support.dart';

/// 详情页里的更新提示：服务器上比上回多了一集，列表上方挂一条「更新了 1 集」，
/// 「从新一集听」从新的一集开始播；后台（书架横幅）先查到的，进页面就挂出来。
///
/// 服务器换成假的一个（记下每次被问到什么），「开播」换成只记参数的假实现。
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
  const book = '/连载';
  final pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory temp;
  late FakeWebDavServer server;
  late WebDavChangeMonitor monitor;

  /// 现在的时间（毫秒）：测试里往前拨。
  var now = 1800000000000;
  final plays = <int?>[];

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
    temp = Directory.systemTemp.createTempSync('wdav_detail_change_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
    WebDavChapters.resetForTesting();
    // 小文件、不在播：详情页不会为它们去读内嵌章节。真读了也当没有。
    WebDavChapters.readerOverrideForTesting = (_, _) => throw StateError('not supposed to be read');
    WebDavDirCache.clear();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavPrefs.setChangeMonitor(true);
    server = FakeWebDavServer();
    monitor = WebDavChangeMonitor()..probe = server;
    WebDavChangeMonitor.instance = monitor;
    WebDavChangeMonitor.clockForTesting = () => now;
    WebDavChangeMonitor.playingBookForTesting = (_) => null;
    plays.clear();
    WebDavBookDetailPage.playOverrideForTesting = (fromIndex, position) async {
      plays.add(fromIndex);
      return true;
    };
  });

  tearDown(() async {
    WebDavBookDetailPage.playOverrideForTesting = null;
    WebDavChangeMonitor.instance = WebDavChangeMonitor();
    WebDavChangeMonitor.clockForTesting = null;
    WebDavChangeMonitor.playingBookForTesting = null;
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  /// 目录缓存里的清单（同服务器上的文件标识一致）：页面打开时列到的就是它。
  void seedBook(List<String> names) {
    WebDavDirCache.put(WebDavApi(config), book, [
      for (final name in names) WebDavEntry.under(book, name, size: 1024 * 1024, etag: '"1"'),
    ]);
  }

  Future<void> openDetail(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 2600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(GetMaterialApp(
        key: UniqueKey(),
        home: WebDavBookDetailPage(config: config, bookPath: book, bookName: '连载'),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await tester.pump();
  }

  /// 检查更新、重列清单的路上有插件调用这种真实异步：回到真实事件循环里跑几轮；
  /// 给了 [until] / [untilCondition] 就等到它出现为止（最多 2 秒）。
  Future<void> settleIo(WidgetTester tester, {Finder? until, bool Function()? untilCondition}) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (until == null && untilCondition == null) continue;
      if ((until == null || until.evaluate().isNotEmpty) &&
          (untilCondition == null || untilCondition())) {
        break;
      }
    }
  }

  final bar = find.byKey(const ValueKey<String>('webdav_change_bar'));

  testWidgets('第一次打开：只留底、问一次标识，不打扰', (tester) async {
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    seedBook(['01.mp3', '02.mp3']);
    await openDetail(tester);
    await settleIo(tester, untilCondition: () => server.calls.isNotEmpty);

    expect(bar, findsNothing);
    expect(server.calls, [(book, 0)], reason: '清单刚列过，只问目录的标识');
    expect(find.text('01'), findsOneWidget);
    expect(find.text('02'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务器添了一集：列表重列成新的，上方挂一条提示；「从新一集听」从新一集播；「知道了」收起', (tester) async {
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    seedBook(['01.mp3', '02.mp3']);
    await openDetail(tester);
    await settleIo(tester);
    expect(bar, findsNothing);

    // 关掉书，过一会儿服务器上添了一集。
    await tester.pumpWidget(const SizedBox.shrink());
    now += 3 * 60 * 1000;
    server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));

    await openDetail(tester);
    await settleIo(tester, until: bar);
    expect(bar, findsOneWidget);
    expect(server.calls.sublist(1), [(book, 0), (book, 1)], reason: '标识变了才列');
    expect(find.text('03'), findsOneWidget, reason: '列表已经是新的');
    expect(find.textContaining('webdav.change_added', findRichText: true), findsOneWidget);
    expect(find.text('webdav.change_play_new'), findsOneWidget);
    expect(monitor.notices.value, isEmpty, reason: '进页面就算看过');

    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_action')));
    await settleIo(tester);
    expect(plays, [2]);

    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_dismiss')));
    await tester.pumpAndSettle();
    expect(bar, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('后台先查到了（书架横幅那条）：进页面就挂出来，不用再查', (tester) async {
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    seedBook(['01.mp3', '02.mp3']);
    await openDetail(tester);
    await settleIo(tester);
    await tester.pumpWidget(const SizedBox.shrink());

    now += 16 * 60 * 1000;
    server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
    await tester.runAsync(() => monitor.checkBook(config, book, minGap: Duration.zero));
    expect(monitor.notices.value, hasLength(1));
    server.calls.clear();

    await openDetail(tester);
    await settleIo(tester, until: bar);
    expect(bar, findsOneWidget);
    expect(monitor.notices.value, isEmpty, reason: '进页面就算看过');
    expect(find.text('03'), findsOneWidget);
    expect(server.calls, isEmpty, reason: '刚查过，不再问服务器');

    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_action')));
    await settleIo(tester);
    expect(plays, [2]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('只是换了张封面：不挂提示', (tester) async {
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    seedBook(['01.mp3', '02.mp3']);
    await openDetail(tester);
    await settleIo(tester);
    await tester.pumpWidget(const SizedBox.shrink());

    now += 3 * 60 * 1000;
    server.dir(book, {...webDavFiles(['01.mp3', '02.mp3']), 'cover.jpg': '9'});
    await openDetail(tester);
    await settleIo(tester);

    expect(bar, findsNothing);
    expect(server.calls.sublist(1), [(book, 0), (book, 1)]);
    expect(tester.takeException(), isNull);
  });
}
