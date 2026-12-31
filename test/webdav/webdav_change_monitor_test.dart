import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_change_test_support.dart';

/// 连载更新监控：目录标识没变不列目录；新增 / 少了 / 换了音频才提示；书架一级单独算；
/// 计流量网络不拉书架大清单；坏的通知数据不炸。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebDavConfig(
    scheme: 'http',
    host: 'dav.test',
    port: 0,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );
  const book = '/book';

  late FakeWebDavServer server;
  late WebDavChangeMonitor monitor;
  late int clock;
  late String scope;

  WebDavEntry file(String name, {String etag = '1'}) =>
      WebDavEntry.under(book, name, size: 10, etag: '"$etag"');

  setUp(() async {
    SharedPreferences.setMockInitialValues({'webdav_change_monitor': true});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    server = FakeWebDavServer();
    monitor = WebDavChangeMonitor()..probe = server;
    WebDavChangeMonitor.instance = monitor;
    scope = WebDavApi(config).scopeKey;
    clock = DateTime(2026, 12, 19, 10).millisecondsSinceEpoch;
    WebDavChangeMonitor.clockForTesting = () => clock;
    WebDavChangeMonitor.playingBookForTesting = (_) => null;
    monitor.resetForTesting();
  });

  tearDown(() async {
    monitor.resetForTesting();
    WebDavChangeMonitor.clockForTesting = null;
    WebDavChangeMonitor.playingBookForTesting = null;
    WebDavChangeMonitor.instance = WebDavChangeMonitor();
    WebDavPrefs.setChangeMonitor(true);
    await WebDavNetwork.resetForTesting();
  });

  test('目录标识没变就不列目录；新增一集才报更新并取走通知', () async {
    final first = file('01.mp3');
    server.dir(book, webDavFiles(['01.mp3']));
    await monitor.observeBook(config, book, top: [first], files: [first]);
    // 第一次只问标识、建底，不列目录。
    final baseline = await monitor.checkBook(config, book, minGap: Duration.zero);
    expect(baseline?.hasChanges, isFalse);
    expect(server.calls.where((call) => call.$2 == 1), isEmpty);

    clock += const Duration(minutes: 3).inMilliseconds;
    server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
    final change = await monitor.checkBook(config, book, minGap: Duration.zero);
    expect(change?.hasChanges, isTrue);
    expect(change!.added.map((entry) => entry.name), ['02.mp3']);
    expect(server.calls.where((call) => call.$2 == 1), isNotEmpty);

    final notice = await monitor.takeNotice(config, book);
    expect(notice, isNotNull);
    expect(notice!.added, ['/book/02.mp3']);
    expect(await monitor.takeNotice(config, book), isNull, reason: '取走即算看过');
  });

  test('只换了封面不算更新；少了音频算', () async {
    final first = file('01.mp3');
    server.dir(book, webDavFiles(['01.mp3', 'cover.jpg']));
    await monitor.observeBook(config, book, top: [first], files: [first]);
    await monitor.checkBook(config, book, minGap: Duration.zero);

    clock += const Duration(minutes: 3).inMilliseconds;
    // 封面标识变了，音频没变：目录标识变了，但用户更新应为空。
    server.dir(book, {'01.mp3': '1', 'cover.jpg': '2'});
    final coverOnly = await monitor.checkBook(config, book, minGap: Duration.zero);
    expect(coverOnly?.hasChanges, isFalse);

    clock += const Duration(minutes: 3).inMilliseconds;
    server.dir(book, webDavFiles(['cover.jpg']));
    final removed = await monitor.checkBook(config, book, minGap: Duration.zero);
    expect(removed?.hasChanges, isTrue);
    expect(removed!.removed, 1);
  });

  test('书架一级：新增 / 少了书；计流量网络不拉大清单', () async {
    final rootBook = WebDavEntry(hrefPath: '/BookA', name: 'BookA', isCollection: true);
    // 第一次建根目录底，不提示。
    server.dir('/', {});
    expect(await monitor.checkShelf(config, minGap: Duration.zero), isNull);

    clock += const Duration(minutes: 31).inMilliseconds;
    server.dir('/', {'BookA/': '', 'BookB/': ''});
    // 计流量：只问标识，不拉清单。
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    final callsBefore = server.calls.length;
    expect(await monitor.checkShelf(config, minGap: Duration.zero), isNull);
    expect(server.calls.skip(callsBefore).where((call) => call.$2 == 1), isEmpty);

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final notice = await monitor.checkShelf(config, minGap: Duration.zero);
    expect(notice, isNotNull);
    expect(notice!.shelfAdded, ['BookA', 'BookB']);
    expect(rootBook.isCollection, isTrue);
  });

  test('书架检查失败不推进检查时间：网络恢复后不用再等一个窗口', () async {
    server.dir('/', {});
    // 建底：一次成功检查。
    expect(await monitor.checkShelf(config, minGap: const Duration(minutes: 30)), isNull);
    clock += const Duration(minutes: 31).inMilliseconds;

    // 请求失败：这次不算查过，at 不能推进。
    server.down = true;
    expect(await monitor.checkShelf(config, minGap: const Duration(minutes: 30)), isNull);
    server.down = false;

    // 同一时刻网络恢复：上一次失败不能把下一次检查顺延 30 分钟。
    server.dir('/', {'BookA/': ''});
    final callsBefore = server.calls.length;
    final notice = await monitor.checkShelf(config, minGap: const Duration(minutes: 30));
    expect(server.calls.length, greaterThan(callsBefore), reason: '失败不能顺延检查');
    expect(notice?.shelfAdded, ['BookA']);
  });

  test('坏的通知 JSON 不炸；字段类型不对按空处理', () {
    final notice = WebDavChangeNotice.fromJson({
      'b': 123,
      'n': null,
      'a': 'not-a-list',
      'r': 'x',
      'sa': 4,
      't': 'bad',
    });
    expect(notice.bookPath, '123');
    expect(notice.bookName, '');
    expect(notice.added, isEmpty);
    expect(notice.removed, 0);
    expect(notice.shelfAdded, isEmpty);
    expect(notice.at, 0);
  });

  test('监控开关关掉：后台检查直接返回', () async {
    WebDavPrefs.setChangeMonitor(false);
    expect(await monitor.checkWatched(config), isEmpty);
    expect(await monitor.checkShelf(config), isNull);
    expect(scope, isNotEmpty);
  });
}
