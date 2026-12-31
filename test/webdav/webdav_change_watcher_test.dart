
import 'package:echoread/business/background/background_task_scheduler.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_change_watcher.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_change_test_support.dart';

/// 书架顶上的更新横幅（WebDavChangeWatcher）：查出来的更新挂在内容上方，
/// 点一下进书、「知道了」收起；书架一级的变化不跳转。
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

  late FakeWebDavServer server;
  late WebDavChangeMonitor monitor;

  /// 现在的时间（毫秒）：测试里往前拨。
  var now = 1800000000000;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavDirCache.clear();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavPrefs.setChangeMonitor(true);
    server = FakeWebDavServer();
    monitor = WebDavChangeMonitor()..probe = server;
    WebDavChangeMonitor.instance = monitor;
    WebDavChangeMonitor.clockForTesting = () => now;
    WebDavChangeMonitor.playingBookForTesting = (_) => null;
  });

  tearDown(() async {
    // 失败路径下也要复位：用例体内的手动置空在 expect 失败时跳不到，
    // 残留的「低电量=true」会让同文件后续用例的检查全部静默跳过。
    BackgroundTaskScheduler.instance.resetForTesting();
    WebDavEnergySaver.overrideForTesting = null;
    WebDavChangeMonitor.instance = WebDavChangeMonitor();
    WebDavChangeMonitor.clockForTesting = null;
    WebDavChangeMonitor.playingBookForTesting = null;
    await WebDavNetwork.resetForTesting();
  });

  void elapse(int minutes) => now += minutes * 60 * 1000;

  /// 检查的路上有真实网络（假服务器不联网，但请求是真实异步）：回到真实事件
  /// 循环里跑几轮让它走完；给了 [until] 就等到它出现为止。
  Future<void> settleIo(WidgetTester tester, {Finder? until}) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      if (until == null || until.evaluate().isNotEmpty) break;
    }
  }

  Future<void> openShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(GetMaterialApp(
      key: UniqueKey(),
      home: WebDavChangeWatcher(
        config: config,
        child: Scaffold(body: const Center(child: Text('书架'))),
      ),
    ));
    await tester.pump();
  }

  final bar = find.byKey(const ValueKey<String>('webdav_change_bar'));

  testWidgets('书添了新的一集：横幅挂出来（书名 + 更新了几集）；「知道了」收起', (tester) async {
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    await tester.runAsync(() => monitor.observeBook(config, book, top: [
          WebDavEntry.under(book, '01.mp3', size: 10, etag: '"1"'),
          WebDavEntry.under(book, '02.mp3', size: 10, etag: '"1"'),
        ], files: const []));
    await tester.runAsync(() => monitor.checkBook(config, book));
    elapse(3);
    server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
    await tester.runAsync(() => monitor.checkBook(config, book));
    expect(monitor.notices.value, hasLength(1));

    await openShell(tester);
    expect(bar, findsOneWidget);
    expect(find.text('连载'), findsOneWidget, reason: '第一行是书名');
    expect(find.textContaining('webdav.change_added', findRichText: true), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_dismiss')));
    await settleIo(tester);
    expect(bar, findsNothing);
    expect(monitor.notices.value, isEmpty);
    // 重启（换一个监控实例）也不再提。
    final again = WebDavChangeMonitor()..probe = server;
    again.activate(config);
    expect(again.notices.value, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('点横幅：收起并进书', (tester) async {
    server.dir(book, webDavFiles(['01.mp3']));
    await tester.runAsync(() => monitor.observeBook(config, book, top: [
          WebDavEntry.under(book, '01.mp3', size: 10, etag: '"1"'),
        ], files: const []));
    await tester.runAsync(() => monitor.checkBook(config, book));
    elapse(3);
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    await tester.runAsync(() => monitor.checkBook(config, book));

    await openShell(tester);
    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_tap')));
    await settleIo(tester, until: find.text('连载'));
    expect(bar, findsNothing, reason: '点开就算看过');
    expect(find.text('连载'), findsWidgets, reason: '详情页开了（标题和元数据都是书名）');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('书架一级的变化：标题是「书架有更新」，不跳转，也能收起', (tester) async {
    server.dir('/', {'甲/': ''});
    await tester.runAsync(() => monitor.checkShelf(config));
    elapse(31);
    server.dir('/', {'乙/': ''});
    await tester.runAsync(() => monitor.checkShelf(config));
    expect(monitor.notices.value, hasLength(1));

    await openShell(tester);
    expect(bar, findsOneWidget);
    expect(find.text('webdav.change_updated'), findsOneWidget);
    expect(find.textContaining('webdav.change_shelf_added', findRichText: true), findsOneWidget);
    expect(find.textContaining('webdav.change_shelf_removed', findRichText: true), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('webdav_change_dismiss')));
    await settleIo(tester);
    expect(bar, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('节能：后台把定时器撤掉（不醒也不查），回前台立刻查', (tester) async {
    server.dir('/', {'甲/': ''});
    monitor.recheckInterval = const Duration(milliseconds: 500);
    monitor.minRunGap = Duration.zero;
    await openShell(tester);

    // 前台：节拍到了就查（假时钟拨过书架的 30 分钟最小间隔）。
    now += 31 * 60 * 1000;
    await tester.pump(const Duration(milliseconds: 600));
    final afterFirst = server.calls.length;
    expect(afterFirst, greaterThan(0), reason: '前台节拍在查');
    now += 31 * 60 * 1000;
    await tester.pump(const Duration(milliseconds: 600));
    expect(server.calls.length, greaterThan(afterFirst), reason: '前台节拍还在查');

    // 进后台：定时器被撤掉，时间怎么走都不醒不查。
    AppLifecycle.update(AppLifecycleState.paused);
    server.calls.clear();
    await tester.pump(const Duration(seconds: 3));
    expect(server.calls, isEmpty, reason: '后台定时器已撤');

    // 回前台：立刻查一次。
    AppLifecycle.update(AppLifecycleState.resumed);
    now += 31 * 60 * 1000;
    await tester.pump();
    await settleIo(tester);
    expect(server.calls, isNotEmpty, reason: '回前台立刻查');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('节能：低电量模式时不查，解除后恢复', (tester) async {
    server.dir('/', {'甲/': ''});
    monitor.recheckInterval = const Duration(milliseconds: 500);
    monitor.minRunGap = Duration.zero;
    WebDavEnergySaver.overrideForTesting = () => true;
    await openShell(tester);

    now += 31 * 60 * 1000;
    await tester.pump(const Duration(milliseconds: 600));
    expect(server.calls, isEmpty, reason: '低电量：不查');
    await tester.pump(const Duration(milliseconds: 600));
    expect(server.calls, isEmpty, reason: '低电量：还是不查');

    WebDavEnergySaver.overrideForTesting = null;
    now += 31 * 60 * 1000;
    await tester.pump(const Duration(milliseconds: 600));
    await settleIo(tester);
    expect(server.calls, isNotEmpty, reason: '解除后恢复检查');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有更新：只有书架，没有横幅', (tester) async {
    await openShell(tester);
    await settleIo(tester);
    expect(bar, findsNothing);
    expect(find.text('书架'), findsOneWidget, reason: '内容还在');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
