import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'webdav_change_test_support.dart';

/// 变化监控的细枝末节（基本的「没变不列、变了才报」在 webdav_change_monitor_test）：
/// 多碟的书、标识不可靠 / 不带标识的服务器、断网和 404、持久化、后台查哪几本，
/// 以及真的 HTTP（请求头、带斜杠重试、跳到别的来源不带密码）。
void main() {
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
  final scope = WebDavApi(config).scopeKey;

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
    WebDavChangeMonitor.clockForTesting = () => now;
    WebDavChangeMonitor.playingBookForTesting = (_) => null;
    server = FakeWebDavServer();
    monitor = WebDavChangeMonitor()..probe = server;
  });

  tearDown(() async {
    WebDavChangeMonitor.clockForTesting = null;
    WebDavChangeMonitor.playingBookForTesting = null;
    await WebDavNetwork.resetForTesting();
  });

  /// 详情页第一次打开一本书：列完目录，监控留底（文件的标识同服务器一致）。
  Future<void> openBook(String path, List<String> names) async {
    final files = [for (final name in names) WebDavEntry.under(path, name, size: 10, etag: '"1"')];
    await monitor.observeBook(config, path, top: files, files: files);
  }

  void elapse(int minutes) => now += minutes * 60 * 1000;

  void progress(
    String path, {
    int fileIndex = 0,
    int fileCount = 5,
    double position = 30,
    String updatedAt = '2026-12-19T08:00:00.000',
  }) {
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: path,
        fileIndex: fileIndex,
        fileName: '01.mp3',
        positionInFile: position,
        fileDuration: 300,
        fileCount: fileCount,
        updatedAt: updatedAt,
      ),
      scopeKey: scope,
    );
  }

  group('增量检查一本书', () {
    test('清单刚建好那会儿：只问标识，不重复列；下次也只问标识', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);

      final first = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0)]);
      expect(first?.hasChanges, isFalse);

      elapse(60);
      final second = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0), (book, 0)]);
      expect(second?.hasChanges, isFalse);
      expect(monitor.notices.value, isEmpty);
    });

    test('目录变了才列：新清单进了目录缓存；标识已经是新的再查不用列', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);
      server.calls.clear();

      elapse(60);
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      final change = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0), (book, 1)], reason: '标识变了才列');
      expect(change?.added.map((entry) => entry.name), ['03.mp3']);
      expect(change?.removed, 0);
      expect(change?.changed, 0);

      // 新清单放进目录缓存：详情页接着重列一次就是新的。
      final cached = WebDavDirCache.get(WebDavApi(config), book);
      expect(cached, isNotNull);
      expect([for (final entry in cached!) entry.name], ['01.mp3', '02.mp3', '03.mp3']);

      final notice = await monitor.takeNotice(config, book);
      expect(notice, isNotNull);
      expect(notice!.bookName, '连载');
      expect(monitor.notices.value, isEmpty);

      server.calls.clear();
      elapse(60);
      final again = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0)]);
      expect(again?.hasChanges, isFalse);
    });

    test('换了内容', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      elapse(60);
      server.dir(book, {'01.mp3': '2', '02.mp3': '1'});
      final change = await monitor.checkBook(config, book);
      expect(change?.added, isEmpty);
      expect(change?.removed, 0);
      expect(change?.changed, 1);
      final notice = await monitor.takeNotice(config, book);
      expect(notice, isNotNull);
      expect(notice!.changed, 1);
      expect(notice.added, isEmpty);
    });

    test('换了张封面不算更新，但新清单照样进目录缓存', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      elapse(60);
      server.dir(book, {...webDavFiles(['01.mp3', '02.mp3']), 'cover.jpg': '9'});
      final change = await monitor.checkBook(config, book);
      expect(change?.hasChanges, isFalse);
      expect(monitor.notices.value, isEmpty);
      final cached = WebDavDirCache.get(WebDavApi(config), book);
      expect(cached, isNotNull);
      expect([for (final entry in cached!) entry.name], contains('cover.jpg'));
    });

    test('新添了一张碟：碟里的文件都算新增；之后碟里再添也认得出', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);
      server.calls.clear();

      elapse(60);
      server.dir(book, {...webDavFiles(['01.mp3', '02.mp3']), 'CD2/': ''});
      server.dir('$book/CD2', webDavFiles(['01.mp3', '02.mp3']));
      final change = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0), (book, 1), ('$book/CD2', 1)]);
      expect(change?.added.map((entry) => entry.hrefPath), ['/连载/CD2/01.mp3', '/连载/CD2/02.mp3']);

      // 只有碟目录变了：书目录问一下标识就过，碟目录自己会被问到。
      server.calls.clear();
      elapse(60);
      server.dir('$book/CD2', webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      final again = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0), ('$book/CD2', 0), ('$book/CD2', 1)]);
      expect(again?.added.map((entry) => entry.hrefPath), ['/连载/CD2/03.mp3']);
    });

    test('多碟的书留底：每张碟和中间层都各自问；中间层下面新添的碟也不漏', () async {
      server.dir(book, {'01.mp3': '1', 'CD1/': '', 'Part2/': ''});
      server.dir('$book/CD1', webDavFiles(['01.mp3']));
      server.dir('$book/Part2', {'CD1/': ''});
      server.dir('$book/Part2/CD1', webDavFiles(['01.mp3']));
      await openBook(book, ['01.mp3', 'CD1/01.mp3', 'Part2/CD1/01.mp3']);

      final first = await monitor.checkBook(config, book);
      expect(first?.hasChanges, isFalse);
      expect(
        server.calls.toSet(),
        {(book, 0), ('$book/CD1', 0), ('$book/Part2', 0), ('$book/Part2/CD1', 0)},
      );

      server.calls.clear();
      elapse(60);
      server.dir('$book/Part2', {'CD1/': '', 'CD2/': ''});
      server.dir('$book/Part2/CD2', webDavFiles(['01.mp3']));
      final change = await monitor.checkBook(config, book);
      expect(server.calls, [
        (book, 0),
        ('$book/CD1', 0),
        ('$book/Part2', 0),
        ('$book/Part2', 1),
        ('$book/Part2/CD1', 0),
        ('$book/Part2/CD2', 1),
      ]);
      expect(change?.added.map((entry) => entry.hrefPath), ['/连载/Part2/CD2/01.mp3']);
    });

    test('服务器认条件请求：回 304 就不用比标识', () async {
      server.honorsConditional = true;
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      server.calls.clear();
      elapse(60);
      final change = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0)]);
      expect(change?.hasChanges, isFalse);
    });

    test('标识每次都不一样的服务器：几次之后只列清单比，不误报也不漏', () async {
      server.shakyStamp = true;
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      // 标识变了、清单却没变：连着三次。
      for (var round = 0; round < 3; round++) {
        server.calls.clear();
        elapse(60);
        final change = await monitor.checkBook(config, book);
        expect(change?.hasChanges, isFalse);
        expect(server.calls, [(book, 0), (book, 1)]);
      }
      expect(monitor.notices.value, isEmpty, reason: '标识乱变不等于有更新');

      // 之后再不信它的标识：每次只列清单比。
      for (var round = 0; round < 2; round++) {
        server.calls.clear();
        elapse(60);
        expect((await monitor.checkBook(config, book))?.hasChanges, isFalse);
        expect(server.calls, [(book, 1)]);
      }

      // 新的一集照样发现得了。
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      elapse(60);
      expect((await monitor.checkBook(config, book))?.hasChanges, isTrue);
    });

    test('目录不带标识的服务器：每次都列清单比', () async {
      server.noStamp = true;
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      server.calls.clear();
      elapse(60);
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      final change = await monitor.checkBook(config, book);
      expect(server.calls, [(book, 1)]);
      expect(change?.hasChanges, isTrue);
    });

    test('断网：不抛、不动底；目录 404：底去掉，回来后重新建、不把所有文件当新增', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      server.down = true;
      elapse(60);
      expect(await monitor.checkBook(config, book), isNull);
      expect(monitor.notices.value, isEmpty);

      // 断网那会儿添的一集，网回来照样发现。
      server.down = false;
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      elapse(60);
      expect((await monitor.checkBook(config, book))?.hasChanges, isTrue);

      // 书目录没了（或者网关闪断）：底一起去掉，不报「少了几个文件」。
      server.stamps.remove(book);
      server.listings.remove(book);
      elapse(60);
      final gone = await monitor.checkBook(config, book);
      expect(gone?.hasChanges, isFalse);
      expect(gone?.removed, 0);

      // 回来以后重新建底，不把所有文件当成新增。
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3', '04.mp3']));
      elapse(60);
      final rebuilt = await monitor.checkBook(config, book);
      expect(rebuilt, isNotNull);
      expect(rebuilt?.hasChanges, isFalse);
      elapse(60);
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3', '04.mp3', '05.mp3']));
      expect((await monitor.checkBook(config, book))?.hasChanges, isTrue);
    });

    test('刚查过的目录一会儿不再查', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      server.calls.clear();
      await monitor.checkBook(config, book);
      expect(server.calls, isEmpty, reason: '两分钟内不重复问');
      elapse(3);
      await monitor.checkBook(config, book);
      expect(server.calls, [(book, 0)]);
    });

    test('重启（换一个监控实例）还认得上次的清单', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      await openBook(book, ['01.mp3', '02.mp3']);
      await monitor.checkBook(config, book);

      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      final again = WebDavChangeMonitor()..probe = server;
      elapse(60);
      final change = await again.checkBook(config, book);
      expect(change?.added.map((entry) => entry.name), ['03.mp3']);
    });

    test('第一次见一本书：只建底不报；之后才有「新增」', () async {
      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      final first = await monitor.checkBook(config, book);
      expect(first, isNotNull);
      expect(first?.hasChanges, isFalse);
      expect(monitor.notices.value, isEmpty);

      elapse(60);
      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      expect((await monitor.checkBook(config, book))?.hasChanges, isTrue);
    });
  });

  group('后台检查', () {
    test('只查没听完的书，正在播的也算；一次最多几本', () async {
      for (final name in ['甲', '乙', '丙', '丁', '戊']) {
        server.dir('/$name', webDavFiles(['01.mp3']));
        await openBook('/$name', ['01.mp3']);
      }
      // 丁听完了；甲、乙、丙在听；戊没听过，但正在播。
      progress('/甲', updatedAt: '2026-12-19T09:00:00.000');
      progress('/乙', updatedAt: '2026-12-18T09:00:00.000');
      progress('/丙', updatedAt: '2026-12-17T09:00:00.000');
      progress('/丁', fileIndex: 4, position: 299, updatedAt: '2026-12-19T10:00:00.000');
      await WebDavStore.flushWrites();
      WebDavChangeMonitor.playingBookForTesting = (_) => '/戊';
      monitor.maxWatchedBooks = 3;
      elapse(60);
      for (final name in ['甲', '乙', '丙', '丁', '戊']) {
        server.dir('/$name', webDavFiles(['01.mp3', '02.mp3']));
      }

      final found = await monitor.checkWatched(config);
      expect(found.map((notice) => notice.bookName), ['戊', '甲', '乙']);
      expect(server.calls.where((call) => call.$1 == '/丁' || call.$1 == '/丙'), isEmpty);
      expect(monitor.notices.value, hasLength(3));
    });

    test('置顶的书也算在听（名额排在纯进度书前面）', () async {
      for (final name in ['顶', '甲']) {
        server.dir('/$name', webDavFiles(['01.mp3']));
        await openBook('/$name', ['01.mp3']);
      }
      progress('/甲');
      await WebDavStore.flushWrites();
      WebDavStore.toggleFavorite('/顶');
      monitor.maxWatchedBooks = 2;
      // 给一个非空的「正在播」：既占一个名额，又不落到碰播放器的那条路。
      WebDavChangeMonitor.playingBookForTesting = (_) => '/不在册';
      elapse(60);
      server.dir('/顶', webDavFiles(['01.mp3', '02.mp3']));
      server.dir('/甲', webDavFiles(['01.mp3', '02.mp3']));

      final found = await monitor.checkWatched(config);
      expect(found.map((notice) => notice.bookName), ['顶'], reason: '两个名额被「正在播」和「置顶」占掉，纯进度的甲查不到');
      expect(server.calls.where((call) => call.$1 == '/甲'), isEmpty);
      expect(server.calls.where((call) => call.$1 == '/顶'), isNotEmpty);
      WebDavChangeMonitor.playingBookForTesting = (_) => null;
    });

    test('离线：不查', () async {
      server.dir(book, webDavFiles(['01.mp3']));
      await openBook(book, ['01.mp3']);
      progress(book);
      await WebDavStore.flushWrites();

      WebDavNetwork.status.value = WebDavNetworkType.offline;
      expect(await monitor.checkWatched(config), isEmpty);
      expect(await monitor.checkShelf(config), isNull);
      expect(server.calls, isEmpty);
    });
  });

  group('书架', () {
    test('根目录的标识没变就不拉整份清单；多了书、少了书才提醒', () async {
      server.dir('/', {'甲/': '', '乙/': ''});
      expect(await monitor.checkShelf(config), isNull, reason: '第一次：只建底');
      expect(server.calls, [('/', 1)]);

      server.calls.clear();
      elapse(31);
      expect(await monitor.checkShelf(config), isNull);
      expect(server.calls, [('/', 0)], reason: '没变：只问标识');

      server.calls.clear();
      elapse(31);
      server.dir('/', {'甲/': '', '丙/': ''});
      final notice = await monitor.checkShelf(config);
      expect(server.calls, [('/', 0), ('/', 1)]);
      expect(notice, isNotNull);
      expect(notice!.isShelf, isTrue);
      expect(notice.shelfAdded, ['丙']);
      expect(notice.shelfRemoved, ['乙']);
      expect(monitor.notices.value.single.shelfAdded, ['丙']);
    });
  });

  group('更新条', () {
    test('取走即算看过；放太久的不再提', () async {
      server.dir(book, webDavFiles(['01.mp3']));
      await openBook(book, ['01.mp3']);
      await monitor.checkBook(config, book);

      server.dir(book, webDavFiles(['01.mp3', '02.mp3']));
      elapse(60);
      await monitor.checkBook(config, book);
      expect(monitor.notices.value, hasLength(1));
      expect(await monitor.takeNotice(config, book), isNotNull);
      expect(monitor.notices.value, isEmpty);
      expect(await monitor.takeNotice(config, book), isNull);

      server.dir(book, webDavFiles(['01.mp3', '02.mp3', '03.mp3']));
      elapse(60);
      await monitor.checkBook(config, book);
      expect(monitor.notices.value, hasLength(1));

      // 半个月后再打开：不提了。
      final later = WebDavChangeMonitor()..probe = server;
      now += 15 * 24 * 3600 * 1000;
      later.activate(config);
      expect(later.notices.value, isEmpty);
    });
  });

  group('认目录自己的标识', () {
    test('反向代理增删前缀也认得出', () {
      final xml = webDavMultistatus('/书', 'tag', const {});
      expect(parseWebDavDirStamp(xml, requestPath: '/书')?.key, 'e"tag"');
      expect(parseWebDavDirStamp(xml, requestPath: '/dav/书')?.key, 'e"tag"');
      expect(parseWebDavDirStamp(xml, requestPath: '/x/dav/书')?.key, 'e"tag"', reason: '请求路径比返回的多一段');
      // 根目录那行的 href 是书库根路径。
      final root = webDavMultistatus('/', 'root', const {});
      expect(parseWebDavDirStamp(root, requestPath: '/', rootPath: '/dav')?.key, 'e"root"');
      expect(parseWebDavDirStamp(root, requestPath: '/dav')?.key, 'e"root"');
    });

    test('认不出的情况', () {
      expect(parseWebDavDirStamp('not xml', requestPath: '/书'), isNull);
      expect(parseWebDavDirStamp(webDavMultistatus('/书', 'tag', const {}, noStamp: true), requestPath: '/书'), isNull);
      expect(parseWebDavDirStamp(webDavMultistatus('/别的', 'tag', const {}), requestPath: '/书'), isNull, reason: '首行不是目录自己');
    });

    test('落盘的样子能还原；只有 Last-Modified 的服务器用它比', () {
      expect(WebDavDirStamp.fromKey('e"abc"').key, 'e"abc"');
      expect(WebDavDirStamp.fromKey('mWed').lastModified, 'Wed');
      const stamp = WebDavDirStamp(etag: '', lastModified: 'Wed');
      expect(stamp.key, 'mWed');
      expect(stamp.isEmpty, isFalse);
      expect(const WebDavDirStamp(etag: '', lastModified: '').isEmpty, isTrue);
    });
  });

  group('比清单', () {
    test('新增、少了、换内容；只数音频', () {
      final before = webDavSnapMap([
        WebDavEntry.under(book, '01.mp3', etag: '"a"'),
        WebDavEntry.under(book, '02.mp3', etag: '"b"'),
        WebDavEntry.under(book, 'cover.jpg', etag: '"c"'),
      ]);
      final (change, anyDifferent) = diffWebDavDir(book, before, [
        WebDavEntry.under(book, '01.mp3', etag: '"a2"'),
        WebDavEntry.under(book, 'cover.jpg', etag: '"c2"'),
        WebDavEntry.under(book, '03.mp3', etag: '"d"'),
      ]);
      expect(change.added.map((entry) => entry.name), ['03.mp3']);
      expect(change.removed, ['02.mp3']);
      expect(change.changed, ['01.mp3']);
      expect(anyDifferent, isTrue, reason: '封面换了也算不同，只是不告诉用户');

      final (same, unchanged) = diffWebDavDir(book, webDavSnapMap([
        WebDavEntry.under(book, '01.mp3', etag: '"a"'),
      ]), [
        WebDavEntry.under(book, '01.mp3', etag: '"a"'),
      ]);
      expect(same.isEmpty, isTrue);
      expect(unchanged, isFalse);
    });
  });

  group('真的 HTTP', () {
    late HttpServer server;
    late HttpServer other;
    late WebDavConfig http;
    final seen = <({String method, String path, int port, String? depth, String? ifNoneMatch, String? authorization})>[];
    var status = 207;
    const probe = WebDavHttpProbe();
    // 关掉服务器以后再问它的端口会抛：先记下来。
    late int serverPort;
    late int otherPort;

    setUp(() async {
      seen.clear();
      status = 207;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      serverPort = server.port;
      otherPort = other.port;
      http = WebDavConfig(
        scheme: 'http',
        host: '127.0.0.1',
        port: serverPort,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: false,
      );
      // 第一台服务器对目录一律 302 到第二台（同一个主机、别的端口 = 别的来源）。
      void respond(HttpRequest request) async {
        await request.drain<void>();
        seen.add((
          method: request.method,
          path: request.uri.path,
          port: request.connectionInfo?.localPort ?? 0,
          depth: request.headers.value('depth'),
          ifNoneMatch: request.headers.value('if-none-match'),
          authorization: request.headers.value('authorization'),
        ));
        if (request.connectionInfo?.localPort == serverPort) {
          request.response.statusCode = 302;
          request.response.headers.set('Location', 'http://127.0.0.1:$otherPort/dav/%E4%B9%A6/');
          await request.response.close();
          return;
        }
        // 不带斜杠的目录地址 404（部分反向代理就是这样）。
        if (!request.uri.path.endsWith('/')) {
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        request.response.statusCode = status;
        if (status != 304) {
          request.response.headers.contentType = ContentType('application', 'xml', parameters: {'charset': 'utf-8'});
          request.response.write(webDavMultistatus('/书', 'http-tag', const {}));
        }
        await request.response.close();
      }

      server.listen(respond);
      other.listen(respond);
    });

    tearDown(() async {
      await server.close(force: true);
      await other.close(force: true);
    });

    test('不带斜杠 404 就带上斜杠再问；Depth / If-None-Match / 认证头都对', () async {
      // 关掉第一台的跳转：直接问第二台。
      await server.close(force: true);
      http = WebDavConfig(
        scheme: 'http',
        host: '127.0.0.1',
        port: otherPort,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: false,
      );
      final reply = await probe.propfind(http, '/书', depth: 0, ifNoneMatch: '"x"');
      expect(reply, isNotNull);
      expect(reply!.status, 207);
      expect(seen.map((item) => item.path), ['/dav/%E4%B9%A6', '/dav/%E4%B9%A6/']);
      expect(seen.every((item) => item.method == 'PROPFIND' && item.depth == '0' && item.ifNoneMatch == '"x"'), isTrue);
      expect(seen.last.authorization, 'Basic ${base64Encode(utf8.encode('u:p'))}');
      expect(reply.requestPath, '/dav/书');
      expect(parseWebDavDirStamp(reply.body, requestPath: reply.requestPath)?.etag, '"http-tag"');
    });

    test('跳到别的端口（别的来源）：不再带密码', () async {
      final reply = await probe.propfind(http, '/书/', depth: 1);
      expect(reply, isNotNull);
      expect(reply!.status, 207);
      expect(seen.map((item) => item.port), [serverPort, otherPort]);
      expect(seen.first.authorization, startsWith('Basic '));
      expect(seen.last.authorization, isNull);
      expect(seen.last.depth, '1');
    });

    test('服务器回 304：原样告诉调用方', () async {
      await server.close(force: true);
      http = WebDavConfig(
        scheme: 'http',
        host: '127.0.0.1',
        port: otherPort,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: false,
      );
      status = 304;
      final reply = await probe.propfind(http, '/书/', depth: 0, ifNoneMatch: '"x"');
      expect(reply?.status, 304);
      expect(reply?.body, isEmpty);
    });

    test('服务器连不上：返回 null，不抛', () async {
      await server.close(force: true);
      await other.close(force: true);
      expect(await probe.propfind(http, '/书/', depth: 0), isNull);
    });
  });
}
