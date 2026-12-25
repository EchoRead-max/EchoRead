import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓存下载的端到端测试：在本机起一个真的 HTTP 服务（支持 Range），让缓存管理器
/// 走真实的网络和真实的磁盘。
///
/// 盯着的是这几件事：多文件夹的书按目录结构落盘、顺序和在线一致；断网/离开 Wi-Fi
/// 时任务不丢、回来后从断点续传；取消、删除、清空都真的生效；清单坏了能按磁盘重建。
void main() {
  const book = '/book';
  const block = 256 * 1024;

  late Directory temp;
  late EventBus bus;
  late _FakeDav dav;
  late WebDavConfig config;

  /// 生成一份确定性的假音频内容，每份互不相同。
  Uint8List bytes(int length, int seed) =>
      Uint8List.fromList(List<int>.generate(length, (i) => (i * 31 + seed * 7 + (i >> 8)) & 0xFF));

  Map<String, Uint8List> discBook() => {
        '$book/CD1/01.mp3': bytes(300 * 1024, 1),
        '$book/CD1/02.mp3': bytes(200 * 1024, 2),
        '$book/CD2/01.mp3': bytes(400 * 1024, 3),
        '$book/CD2/02.mp3': bytes(150 * 1024, 4),
      };

  List<WebDavEntry> discEntries() => [
        for (final relPath in ['CD2/02.mp3', 'CD1/02.mp3', 'CD2/01.mp3', 'CD1/01.mp3'])
          WebDavEntry.under(book, relPath),
      ];

  Future<Directory> bookDir() async => (await WebDavCacheManager.existingBookDir(book))!;

  /// 这本书在当前书库下的缓存目录（下载开始前也能拿到，用于预置残片）。
  Future<Directory> scopedDir() async => Directory(
        '${(await WebDavCacheManager.cacheRoot()).path}'
        '${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
        '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
      );

  /// 等某个书的「任务结束」事件。要在触发下载**之前**调用，免得错过。
  Completer<WebDavCacheEvent> nextFinished(String bookPath) {
    final completer = Completer<WebDavCacheEvent>();
    final sub = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == bookPath && event.finished && !completer.isCompleted) completer.complete(event);
    });
    completer.future.whenComplete(() => unawaited(sub.cancel()));
    return completer;
  }

  /// 同上，但要等到满足条件的那一次结束事件（同一本书先后两个任务时用）。
  Completer<WebDavCacheEvent> nextFinishedWhere(String bookPath, bool Function(WebDavCacheEvent) test) {
    final completer = Completer<WebDavCacheEvent>();
    final sub = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == bookPath && event.finished && !completer.isCompleted && test(event)) {
        completer.complete(event);
      }
    });
    completer.future.whenComplete(() => unawaited(sub.cancel()));
    return completer;
  }

  Future<void> settle([int milliseconds = 250]) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  /// 等某个条件成立（轮询 10ms）。CI 的 macOS runner 启动较慢，固定 sleep
  /// 可能在首个请求发出前就返回，导致「前置: 第一轮已经请求过一次」偶发失败。
  Future<void> waitUntil(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('waitUntil timed out after ${timeout.inMilliseconds}ms');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    // 测试环境没有平台通道：默认给足空间，低空间用例单独覆盖。
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.retryDelays = const [Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20)];
    temp = await Directory.systemTemp.createTemp('wdav_cache_test_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    bus = EventBus();
    WebDavCacheManager.bindEventBus(bus);
    dav = await _FakeDav.start(discBook());
    config = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: dav.server.address.address,
      port: dav.server.port,
      rootPath: '/',
      username: 'user',
      password: 'pass',
      rememberPassword: true,
    );
  });

  tearDown(() async {
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await dav.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('下载后记录边缘指纹；同大小尾部损坏能被完整性检查发现', () async {
    final data = bytes(8192, 77);
    dav.files['$book/fp.mp3'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'fp.mp3', size: data.length)],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');
    final manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final meta = (manifest['files'] as Map)['fp.mp3'] as Map;
    expect(meta['edge_fp'], isA<String>(), reason: '下载完成要记录首尾指纹');

    final target = File(WebDavCacheManager.localFilePath(dir, 'fp.mp3'));
    final corrupted = Uint8List.fromList(data);
    corrupted[corrupted.length - 1] ^= 0xFF;
    await target.writeAsBytes(corrupted, flush: true);

    final broken = await WebDavCacheManager.verifyIntegrity(book);
    expect(broken.map((item) => item.reason), contains('边缘指纹不一致'));
  });
  test('播放器起播缓冲时缓存让路：闸门打开前不发下载请求', () async {
    final data = bytes(8192, 55);
    dav.files['$book/gate.mp3'] = data;
    PlaybackIoGate.setAwaitingPlayback(true);
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'gate.mp3', size: data.length)],
      manual: true,
    );
    await settle(300);
    expect(
      dav.requests.where((line) => line.contains('gate.mp3')),
      isEmpty,
      reason: '播放器还在缓冲：缓存请求先不发，把带宽留给起播',
    );
    PlaybackIoGate.setAwaitingPlayback(false);
    await done.future.timeout(const Duration(seconds: 30));
    expect(dav.requests.where((line) => line.contains('gate.mp3')), hasLength(1));
  });
  test('旧清单没有 edge_fp：verifyIntegrity 不把它当损坏（存量缓存保护）', () async {
    final data = bytes(4096, 77);
    dav.files['$book/legacy.mp3'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'legacy.mp3', size: data.length)],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 30));
    final dir = await bookDir();
    final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');
    final manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final files = manifest['files'] as Map<String, dynamic>;
    // 模拟指纹机制之前的旧清单：删掉 edge_fp
    final meta = Map<String, dynamic>.from(files['legacy.mp3'] as Map)..remove('edge_fp');
    files['legacy.mp3'] = meta;
    await manifestFile.writeAsString(jsonEncode(manifest));

    final broken = await WebDavCacheManager.verifyIntegrity(book);
    expect(broken.where((item) => item.relPath == 'legacy.mp3'), isEmpty,
        reason: '无指纹可验≠损坏：存量缓存不能因此被清掉/禁用');
  });

  test('新增一集触发清单重写：老文件的 edge_fp 不能丢', () async {
    final a = bytes(8192, 31);
    final b = bytes(4096, 32);
    dav.files['$book/a.mp3'] = a;
    final first = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'a.mp3', size: a.length)],
      manual: true,
    );
    await first.future.timeout(const Duration(seconds: 30));

    // 服务器添了一集：第二轮按新清单重写 manifest，a.mp3 被跳过但它的指纹
    // 必须从旧清单里带过去，否则完整性检查从此对老文件失效。
    dav.files['$book/b.mp3'] = b;
    final second = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [
        WebDavEntry.under(book, 'a.mp3', size: a.length),
        WebDavEntry.under(book, 'b.mp3', size: b.length),
      ],
      manual: true,
    );
    await second.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');
    final manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final files = manifest['files'] as Map;
    expect((files['a.mp3'] as Map)['edge_fp'], isA<String>(), reason: '老文件的边缘指纹不能被清单重写抹掉');
    expect((files['b.mp3'] as Map)['edge_fp'], isA<String>());

    final target = File(WebDavCacheManager.localFilePath(dir, 'a.mp3'));
    final corrupted = Uint8List.fromList(a);
    corrupted[corrupted.length - 1] ^= 0xFF;
    await target.writeAsBytes(corrupted, flush: true);
    final broken = await WebDavCacheManager.verifyIntegrity(book);
    expect(broken.where((item) => item.relPath == 'a.mp3').map((item) => item.reason), contains('边缘指纹不一致'));
  });

  test('服务器版本变了：本地旧文件判为过期并可被删除', () async {
    final data = bytes(4096, 91);
    dav.files['$book/x.mp3'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'x.mp3', size: data.length)],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 30));
    final dir = await bookDir();
    final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');
    final manifest = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final files = manifest['files'] as Map<String, dynamic>;
    final meta = Map<String, dynamic>.from(files['x.mp3'] as Map);
    meta['etag'] = '"old"';
    files['x.mp3'] = meta;
    await manifestFile.writeAsString(jsonEncode(manifest));

    final scopeKey = WebDavApi(config).scopeKey;
    final freshEntry = WebDavEntry.under(book, 'x.mp3', size: data.length, etag: '"new"');
    final stale = await WebDavCacheManager.stalePathsFor(book, [freshEntry], scopeKey: scopeKey);
    expect(stale, {'x.mp3'});

    await WebDavCacheManager.discardCachedFiles(book, stale, scopeKey: scopeKey);
    final target = File(WebDavCacheManager.localFilePath(dir, 'x.mp3'));
    expect(await target.exists(), isFalse, reason: '过期文件已删除，播放会回退到网络源');
  });

  test('无验证器但目录大小变了：同进程缓存也要重下', () async {
    final v1 = bytes(3000, 33);
    dav.files['$book/z.mp3'] = v1;
    final first = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'z.mp3', size: v1.length)],
      manual: true,
    );
    await first.future.timeout(const Duration(seconds: 30));
    final dir = await bookDir();
    final target = File(WebDavCacheManager.localFilePath(dir, 'z.mp3'));
    expect(await target.length(), v1.length);

    // 同路径、无 ETag/Last-Modified，只是目录大小变了：不能因为同进程就跳过。
    final v2 = bytes(4000, 44);
    dav.files['$book/z.mp3'] = v2;
    final second = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'z.mp3', size: v2.length)],
      manual: true,
    );
    await second.future.timeout(const Duration(seconds: 30));
    expect(await target.length(), v2.length, reason: '大小变了必须重下');
  });


  test('手动缓存起点不会被自动预取合并推走', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entries = [for (var i = 0; i < 10; i++) WebDavEntry.under(book, 'w$i.mp3', size: 16 * 1024)];
    for (var i = 0; i < 10; i++) {
      dav.files['$book/w$i.mp3'] = bytes(16 * 1024, 300 + i);
    }
    dav.chunkSize = 1024;
    dav.hold('$book/w0.mp3', afterBytes: 4096);
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: entries,
      manual: true,
      priorityStartIndex: 0,
      limit: 3,
    );
    await dav.held!.future.timeout(const Duration(seconds: 20));

    // 模拟播放推进到第 7 集触发的自动预取合并：不能把手动范围改成 7..9。
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: entries,
      priorityStartIndex: 7,
      autoAhead: 5,
    );
    dav.release();
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys.toSet(), {'w0.mp3', 'w1.mp3', 'w2.mp3'},
        reason: '用户手动选的“从第 0 集往后 3 集”必须保持固定');
  });

  test('完整性按期望文件集合判断：数量相同但换了文件不算完整', () async {
    final dir = await scopedDir();
    await dir.create(recursive: true);
    for (final relPath in ['a.mp3', 'c.mp3', 'd.mp3']) {
      await File(WebDavCacheManager.localFilePath(dir, relPath)).writeAsBytes(bytes(1024, relPath.hashCode));
    }
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': 'book',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 3,
      'expected': ['a.mp3', 'b.mp3', 'c.mp3'],
      'files': {
        'a.mp3': {'size': 1024},
        'c.mp3': {'size': 1024},
        'd.mp3': {'size': 1024},
      },
    }));

    final summary = (await WebDavCacheManager.cacheSummaryOf(book, scopeKey: WebDavApi(config).scopeKey))!;
    expect(summary.cached, 2, reason: 'd.mp3 不在期望集合里，不能算已缓存');
    expect(summary.isComplete, isFalse, reason: '期望的 b.mp3 不在磁盘上');
    final chip = await WebDavCacheManager.cachedManifestCountOf(book, scopeKey: WebDavApi(config).scopeKey, verifyDisk: true);
    expect(chip!.cached, 2);
    expect(chip.isComplete, isFalse);
    final cached = await WebDavCacheManager.loadCachedEntries(book, scopeKey: WebDavApi(config).scopeKey);
    expect(cached.map((entry) => entry.relPathUnder(book)), ['a.mp3', 'c.mp3'],
        reason: '不在期望集合里的 d.mp3 不能混进离线列表');
  });

  test('空间预检只按实际预取范围算：整本放不下但窗口放得下时照常下', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavCacheManager.minFreeReserveBytes = 1024 * 1024;
    // 整本 100 集 × 100KB = 10MB；窗口 5 集 = 500KB。
    final entries = [for (var i = 0; i < 100; i++) WebDavEntry.under(book, 's$i.mp3', size: 100 * 1024)];
    for (var i = 0; i < 100; i++) {
      dav.files['$book/s$i.mp3'] = bytes(100 * 1024, 200 + i);
    }
    // 预留 1MB 之后只剩 1MB：够窗口，不够整本。旧逻辑会按整本 10MB 直接放弃。
    StorageSpace.debugFreeBytesOverride = () async => 2 * 1024 * 1024;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: entries,
      priorityStartIndex: 0,
      priority: true,
      autoAhead: 5,
    );
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.failed, 0);

    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys.toSet(), {'s1.mp3', 's2.mp3', 's3.mp3', 's4.mp3', 's5.mp3'});
  });

  test('多碟的书按目录结构落盘，离线重建的顺序和在线一致，同名文件互不覆盖', () async {
    final entries = discEntries(); // 故意乱序传进去
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: entries, manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 4);
    expect(event.failed, 0);

    final dir = await bookDir();
    final source = discBook();
    for (final entry in entries) {
      final relPath = entry.relPathUnder(book);
      final file = File(WebDavCacheManager.localFilePath(dir, relPath));
      expect(await file.exists(), isTrue, reason: relPath);
      expect(await file.readAsBytes(), source['$book/$relPath'], reason: relPath);
    }

    final order = ['CD1/01.mp3', 'CD1/02.mp3', 'CD2/01.mp3', 'CD2/02.mp3'];
    final cached = await WebDavCacheManager.loadCachedEntries(book);
    expect(cached.map((entry) => entry.relPathUnder(book)), order);
    expect(cached.map((entry) => entry.hrefPath), [for (final relPath in order) '$book/$relPath']);

    final summary = (await WebDavCacheManager.cacheSummaryOf(book))!;
    expect(summary.cached, 4);
    expect(summary.total, 4);
    expect(summary.isComplete, isTrue);

    final listed = await WebDavCacheManager.listCachedBooks();
    expect(listed, hasLength(1));
    expect(listed.single.bookName, 'book');
    expect(listed.single.fileCount, 4);
    expect(listed.single.isComplete, isTrue);
    expect(listed.single.totalBytes, source.values.fold(0, (sum, chunk) => sum + chunk.length));
  });

  test('断网时任务不丢：显示「等网络」，网络回来后从断点接着传', () async {
    final data = bytes(1024 * 1024 + 12345, 9);
    dav.files['$book/a.mp3'] = data;
    dav.chunkSize = 16 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 320 * 1024);
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length);

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));
    await settle(80); // 让客户端把 socket 里已送达的数据落盘, 残片长度才确定

    // 文件传到一半时断网。
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    await settle();
    expect(done.isCompleted, isFalse);
    expect(WebDavCacheManager.activeDownloads().single.waiting, WebDavDownloadWait.network);

    final dir = await bookDir();
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    final partLength = await part.length();
    expect(partLength, greaterThanOrEqualTo(block));

    dav.release();
    await settle(100);
    final requestsBeforeResume = dav.requests.length;
    WebDavNetwork.status.value = WebDavNetworkType.wifi;

    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1);
    expect(await part.exists(), isFalse);
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);

    // 续传那一次请求带着 Range，起点是残片截到整块之后的位置。
    final resumed = dav.requests.skip(requestsBeforeResume).where((line) => line.contains('range'));
    expect(resumed, hasLength(1));
    expect(resumed.single, contains('bytes=${partLength - partLength % block}-'));
  });

  test('「仅 Wi-Fi」：移动网络下自动任务排队等 Wi-Fi，手动任务照传', () async {
    WebDavPrefs.setWifiOnly(true);
    WebDavNetwork.status.value = WebDavNetworkType.cellular;

    final auto = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: false);
    await settle();
    expect(dav.requests, isEmpty);
    expect(WebDavCacheManager.activeDownloads().single.waiting, WebDavDownloadWait.wifi);

    // 用户自己点的缓存不受「仅 Wi-Fi」限制。
    dav.files['/manual/m.mp3'] = bytes(64 * 1024, 5);
    final manual = nextFinished('/manual');
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: '/manual',
      bookName: 'manual',
      files: [WebDavEntry.under('/manual', 'm.mp3')],
      manual: true,
    );
    final manualEvent = await manual.future.timeout(const Duration(seconds: 30));
    expect(manualEvent.done, 1);
    expect(WebDavCacheManager.activeDownloads().single.waiting, WebDavDownloadWait.wifi);

    // 回到 Wi-Fi：自动任务自己接着传，不用再点一次。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final event = await auto.future.timeout(const Duration(seconds: 30));
    expect(event.done, 4);
  });

  test('取消：停下来、残片留着，下次从残片接着传', () async {
    final data = bytes(1024 * 1024 + 777, 6);
    final small = bytes(40 * 1024, 7);
    dav.files['$book/a.mp3'] = data;
    dav.files['$book/b.mp3'] = small;
    dav.chunkSize = 16 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 400 * 1024);
    final files = [WebDavEntry.under(book, 'a.mp3'), WebDavEntry.under(book, 'b.mp3')];

    final first = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: files, manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));
    await settle(80); // 让客户端追平已发送的数据, 残片长度才确定
    WebDavCacheManager.cancelDownload(book);
    final cancelled = await first.future.timeout(const Duration(seconds: 10));
    expect(cancelled.done, 0);
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
    await settle(100);

    final dir = await bookDir();
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    expect(await part.exists(), isTrue);
    final partLength = await part.length();
    expect(partLength, greaterThanOrEqualTo(block));
    // 第一集没传完，不会跳过去传第二集。
    expect(dav.requests.where((line) => line.contains('b.mp3')), isEmpty);
    expect(await WebDavCacheManager.listCachedBooks(), hasLength(1));
    expect((await WebDavCacheManager.listCachedBooks()).single.fileCount, 0);

    dav.release();
    await settle(100);
    final before = dav.requests.length;
    final second = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: files, manual: true);
    final event = await second.future.timeout(const Duration(seconds: 30));
    expect(event.done, 2);
    expect(await part.exists(), isFalse);
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
    expect(await File(WebDavCacheManager.localFilePath(dir, 'b.mp3')).readAsBytes(), small);
    final resumed = dav.requests.skip(before).where((line) => line.contains('a.mp3') && line.contains('range'));
    expect(resumed, hasLength(1));
    expect(resumed.single, contains('bytes=${partLength - partLength % block}-'));
  });

  test('下载中删除这本书：先等传输真正停下，再把目录删干净', () async {
    final data = bytes(1024 * 1024, 8);
    dav.files['$book/a.mp3'] = data;
    dav.chunkSize = 16 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 300 * 1024);

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'a.mp3')],
      manual: true,
    );
    await dav.held!.future.timeout(const Duration(seconds: 20));

    expect(await WebDavCacheManager.deleteBook(book), isTrue);
    await done.future.timeout(const Duration(seconds: 10));
    expect(await WebDavCacheManager.existingBookDir(book), isNull);
    expect(WebDavCacheManager.activeDownloads(), isEmpty);

    // 删完之后不会再有新的请求冒出来（否则目录又会被建回来）。
    dav.release();
    await settle(400);
    expect(await WebDavCacheManager.existingBookDir(book), isNull);
  });

  test('取消后马上重新缓存：新任务照常跑，不会被旧的取消标记误伤', () async {
    final data = bytes(512 * 1024, 10);
    dav.files['$book/a.mp3'] = data;
    dav.chunkSize = 8 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 64 * 1024);

    final first = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, 'a.mp3', size: data.length)], manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));
    WebDavCacheManager.cancelDownload(book);
    dav.release();
    // 旧任务收尾时也会发一次结束事件（done 0），所以等的是「真的下完了」的那一次。
    final second = nextFinishedWhere(book, (event) => event.done == 1);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, 'a.mp3', size: data.length)], manual: true);
    await first.future.timeout(const Duration(seconds: 10));
    final event = await second.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1);
    final dir = await bookDir();
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
  });

  test('请求已发出、响应头还没回来时取消：不会往已关闭的句柄里写', () async {
    // CI 慢机器上偶现的竞态，这里钉死在「等响应头」这个窗口上：
    // 取消时订阅还没建起来（没东西可停），等响应头回来再监听的话，收尾立刻
    // 关掉句柄而数据还在倾泻 —— 旧代码在这里抛 StreamSink is closed。
    final data = bytes(512 * 1024, 10);
    dav.files['$book/a.mp3'] = data;
    dav.chunkSize = 8 * 1024;
    dav.holdHeaders();

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'a.mp3', size: data.length)],
      manual: true,
    );
    // 服务器收到了请求但压着响应头：客户端此刻一定停在「等响应头」上。
    await dav.headersHeld!.future.timeout(const Duration(seconds: 20));
    await settle(100);
    WebDavCacheManager.cancelDownload(book);
    // 响应头这时才回来，紧接着数据全速倾泻。
    dav.release();

    final event = await done.future.timeout(const Duration(seconds: 10));
    expect(event.done, 0);
    await settle(400);
    // 未捕获的异常会让这个测试直接失败；走到这里说明没有往已关闭的句柄里写。
    final dir = await bookDir();
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).exists(), isFalse);
    expect(await File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part').exists(), isFalse);
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('清单丢了：按磁盘上的文件重建，顺序不变，而且不重新下载', () async {
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    await File('${dir.path}${Platform.pathSeparator}manifest.json').delete();
    final order = ['CD1/01.mp3', 'CD1/02.mp3', 'CD2/01.mp3', 'CD2/02.mp3'];
    expect((await WebDavCacheManager.loadCachedEntries(book)).map((entry) => entry.relPathUnder(book)), order);
    expect((await WebDavCacheManager.cacheSummaryOf(book))?.isComplete, isFalse);

    final requestsBefore = dav.requests.length;
    final again = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: true);
    final event = await again.future.timeout(const Duration(seconds: 30));
    expect(event.done, 4);
    expect(dav.requests.length, requestsBefore);
    final summary = (await WebDavCacheManager.cacheSummaryOf(book))!;
    expect(summary.isComplete, isTrue);
    expect(summary.total, 4);
  });

  test('清单里有、磁盘上没有的文件不算数（系统回收了缓存）', () async {
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    await File(WebDavCacheManager.localFilePath(dir, 'CD2/01.mp3')).delete();
    final cached = await WebDavCacheManager.loadCachedEntries(book);
    expect(cached.map((entry) => entry.relPathUnder(book)), ['CD1/01.mp3', 'CD1/02.mp3', 'CD2/02.mp3']);
    expect((await WebDavCacheManager.cacheSummaryOf(book))?.cached, 3);

    // 再缓存一次：只把少了的那一个补回来。
    final before = dav.requests.length;
    final again = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: true);
    final event = await again.future.timeout(const Duration(seconds: 30));
    expect(event.done, 4);
    expect(dav.requests.skip(before), hasLength(1));
    expect(dav.requests.skip(before).single, contains('CD2/01.mp3'));
  });

  test('旧版扁平清单（以文件名为键）照样认得出', () async {
    final dir = await Directory('${temp.path}${Platform.pathSeparator}webdav_cache'
            '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}')
        .create(recursive: true);
    final first = bytes(1000, 11);
    final second = bytes(2000, 12);
    await File(WebDavCacheManager.localFilePath(dir, '01.mp3')).writeAsBytes(first);
    await File(WebDavCacheManager.localFilePath(dir, '02.mp3')).writeAsBytes(second);
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'bookPath': book,
      'bookName': '旧书',
      'files': {
        '01.mp3': {'href': '$book/01.mp3', 'size': 1000},
        '02.mp3': {'href': '$book/02.mp3', 'size': 2000},
        // 这一条磁盘上早就没有了。
        '03.mp3': {'href': '$book/03.mp3', 'size': 3000},
      },
    }));

    final cached = await WebDavCacheManager.loadCachedEntries(book);
    expect(cached.map((entry) => entry.hrefPath), ['$book/01.mp3', '$book/02.mp3']);
    expect(cached.map((entry) => entry.contentLength), [1000, 2000]);
    final listed = await WebDavCacheManager.listCachedBooks();
    expect(listed.single.bookName, '旧书');
    expect(listed.single.fileCount, 2);
  });

  test('服务器上没了的文件跳过（4xx），其它的照常', () async {
    dav.files['$book/a.mp3'] = bytes(10 * 1024, 13);
    dav.files['$book/c.mp3'] = bytes(10 * 1024, 14);
    final files = [WebDavEntry.under(book, 'a.mp3'), WebDavEntry.under(book, 'b.mp3'), WebDavEntry.under(book, 'c.mp3')];
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: files, manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 2);
    expect(event.failed, 1);
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('剩余空间不足：一个字节都不请求，任务重试后结束', () async {
    StorageSpace.debugFreeBytesOverride = () async => 100 * 1024 * 1024; // 低于 200MB 余量
    final data = bytes(1024, 61);
    dav.files['$book/a.mp3'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'a.mp3', size: data.length)],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 30));

    expect(dav.requests, isEmpty, reason: '空间不足时不发起下载');
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('自动缓存只预取接下来几集：当前集不重复下载，也不整本铺开', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entries = [for (var i = 0; i < 8; i++) WebDavEntry.under(book, 'e$i.mp3', size: 1024)];
    for (var i = 0; i < 8; i++) {
      dav.files['$book/e$i.mp3'] = bytes(1024, 100 + i);
    }
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: entries,
      priorityStartIndex: 3,
      priority: true,
      autoAhead: WebDavCacheManager.autoCacheAhead,
    );
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    // 当前集 e3 和已经听过的 e2 都不下；窗口只有 e4..e7。
    expect(cached.keys.toSet(), {'e4.mp3', 'e5.mp3', 'e6.mp3', 'e7.mp3'});
  });

  test('手动缓存限定集数：从当前集往后只下 limit 集，不回补前面', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entries = [for (var i = 0; i < 10; i++) WebDavEntry.under(book, 'm$i.mp3', size: 1024)];
    for (var i = 0; i < 10; i++) {
      dav.files['$book/m$i.mp3'] = bytes(1024, 150 + i);
    }
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: entries,
      manual: true,
      priorityStartIndex: 4,
      limit: 3,
    );
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys.toSet(), {'m4.mp3', 'm5.mp3', 'm6.mp3'});
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('锁屏/后台不打断缓存：任务照常下完', () async {
    AppLifecycle.backgrounded = true;
    addTearDown(() => AppLifecycle.backgrounded = false);
    final data = bytes(4096, 77);
    dav.files['$book/bg.mp3'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'bg.mp3', size: data.length)],
      manual: true,
    );
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1);
    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys, contains('bg.mp3'));
  });

  test('关掉自动缓存：正在传的自动任务立刻停，残片保留', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final data = bytes(1024 * 1024, 31);
    dav.files['$book/big.mp3'] = data;
    dav.chunkSize = 16 * 1024;
    dav.hold('$book/big.mp3', afterBytes: 256 * 1024);
    final entry = WebDavEntry.under(book, 'big.mp3', size: data.length);
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry]);
    await dav.held!.future.timeout(const Duration(seconds: 20));
    await settle(80);

    // 用户在设置里关掉自动缓存：不能等整本书传完才生效。
    WebDavPrefs.setAutoCache(false);
    WebDavCacheManager.kick();
    await done.future.timeout(const Duration(seconds: 20));

    final dir = await bookDir();
    final part = File('${WebDavCacheManager.localFilePath(dir, 'big.mp3')}.part');
    expect(await part.exists(), isTrue, reason: '停下来的残片要留着续传');
    expect(await part.length(), lessThan(data.length));
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('正在下载时并进更全的清单：这一轮结束后补下新增的集', () async {
    final a = bytes(64 * 1024, 41);
    final b = bytes(64 * 1024, 42);
    dav.files['$book/a.mp3'] = a;
    dav.files['$book/b.mp3'] = b;
    dav.chunkSize = 8 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 16 * 1024);
    final onlyA = [WebDavEntry.under(book, 'a.mp3', size: a.length)];
    final both = [
      WebDavEntry.under(book, 'a.mp3', size: a.length),
      WebDavEntry.under(book, 'b.mp3', size: b.length),
    ];
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: onlyA, manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));

    // 清单升级（离线部分清单 -> 完整清单）时任务还在跑：新文件要补进这一轮之后。
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: both, manual: true);
    dav.release();

    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 2);
    final dir = await bookDir();
    expect(await File(WebDavCacheManager.localFilePath(dir, 'b.mp3')).exists(), isTrue);
  });

  test('超过 10 个文件：清单去抖后最终仍包含全部文件', () async {
    final entries = [for (var i = 0; i < 12; i++) WebDavEntry.under(book, 'm$i.mp3', size: 2048)];
    for (var i = 0; i < 12; i++) {
      dav.files['$book/m$i.mp3'] = bytes(2048, 200 + i);
    }
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: entries, manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    final dir = await bookDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached, hasLength(12));
    final manifest = await File('${dir.path}${Platform.pathSeparator}manifest.json').readAsString();
    expect(manifest, contains('m11.mp3'), reason: '结束前的最后一批文件也要落进清单');
  });

  test('删 B 书库的缓存：不能停掉 A 书库同路径正在下的任务', () async {
    final data = bytes(512 * 1024, 71);
    dav.files['$book/big.mp3'] = data;
    dav.chunkSize = 8 * 1024;
    dav.hold('$book/big.mp3', afterBytes: 32 * 1024);
    final entry = WebDavEntry.under(book, 'big.mp3', size: data.length);
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));

    final configB = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: config.host,
      port: config.port,
      rootPath: '/other',
      username: config.username,
      password: config.password,
      rememberPassword: true,
    );
    expect(WebDavApi(configB).scopeKey, isNot(WebDavApi(config).scopeKey));

    // 删的是另一个书库的同路径缓存：A 的下载不能被一起取消。
    expect(await WebDavCacheManager.deleteBook(book, scopeKey: WebDavApi(configB).scopeKey), isTrue);
    expect(
      WebDavCacheManager.isDownloading(book, scopeKey: WebDavApi(config).scopeKey),
      isTrue,
      reason: 'A 书库的任务还在传',
    );

    dav.release();
    await done.future.timeout(const Duration(seconds: 30));
  });

  test('残片比目标大：删掉残片并完整重下', () async {
    final data = bytes(300 * 1024, 81);
    dav.files['$book/a.mp3'] = data;
    final dir = await scopedDir();
    await dir.create(recursive: true);
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    await part.writeAsBytes(bytes(400 * 1024, 82));
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length);
    await WebDavCacheManager.seedPartMetaForTesting(part, entry);

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 1);
    final requests = dav.requests.where((line) => line.contains('a.mp3')).toList();
    expect(requests, hasLength(1));
    expect(requests.single.contains('range'), isFalse, reason: '残片不可用，必须完整重下');
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
  });

  test('残片正好等于预期大小且版本匹配：直接转正，不发请求', () async {
    final data = bytes(300 * 1024, 83);
    dav.files['$book/a.mp3'] = data;
    final dir = await scopedDir();
    await dir.create(recursive: true);
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    await part.writeAsBytes(data);
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length);
    await WebDavCacheManager.seedPartMetaForTesting(part, entry);

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 1);
    expect(dav.requests, isEmpty, reason: '已经收完的残片不需要再请求');
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
    expect(await part.exists(), isFalse);
    expect(await File('${part.path}.meta').exists(), isFalse);
  });

  test('残片版本和服务器不一致：丢弃残片完整重下', () async {
    final data = bytes(300 * 1024, 84);
    dav.files['$book/a.mp3'] = data;
    final dir = await scopedDir();
    await dir.create(recursive: true);
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    await part.writeAsBytes(data.sublist(0, 256 * 1024));
    await WebDavCacheManager.seedPartMetaForTesting(
      part,
      WebDavEntry.under(book, 'a.mp3', size: data.length, etag: '"old"'),
    );
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length, etag: '"new"');

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 1);
    final requests = dav.requests.where((line) => line.contains('a.mp3')).toList();
    expect(requests, hasLength(1));
    expect(requests.single.contains('range'), isFalse, reason: '版本不一致时不能拼残片');
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
  });

  test('没有 ETag/Last-Modified：上一次启动的残片不续传', () async {
    final data = bytes(400 * 1024, 85);
    dav.files['$book/a.mp3'] = data;
    final dir = await scopedDir();
    await dir.create(recursive: true);
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    await part.writeAsBytes(data.sublist(0, 256 * 1024));
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length);
    await WebDavCacheManager.seedPartMetaForTesting(part, entry, session: 'previous-launch');

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 1);
    final requests = dav.requests.where((line) => line.contains('a.mp3')).toList();
    expect(requests, hasLength(1));
    expect(requests.single.contains('range'), isFalse, reason: '跨启动且无版本校验，不能续传');
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
  });

  test('206 总长度 *：目录大小已知且最终长度一致时允许转正', () async {
    final data = bytes(400 * 1024, 86);
    dav.files['$book/a.mp3'] = data;
    dav.hideRangeTotal = true;
    final dir = await scopedDir();
    await dir.create(recursive: true);
    final part = File('${WebDavCacheManager.localFilePath(dir, 'a.mp3')}.part');
    await part.writeAsBytes(data.sublist(0, 256 * 1024));
    final entry = WebDavEntry.under(book, 'a.mp3', size: data.length);
    await WebDavCacheManager.seedPartMetaForTesting(part, entry);

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entry], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));

    expect(event.done, 1);
    final requests = dav.requests.where((line) => line.contains('a.mp3')).toList();
    expect(requests.single, contains('bytes=${256 * 1024}-'));
    expect(await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(), data);
  });

  test('没有 ETag 时用 Last-Modified 判断变化：变了重下，没变不重复下', () async {
    final first = bytes(4 * 1024, 91);
    final second = bytes(4 * 1024, 92);
    dav.files['$book/lm.mp3'] = first;
    final v1 = WebDavEntry.under(
      book,
      'lm.mp3',
      size: first.length,
      lastModified: 'Mon, 01 Jan 2026 00:00:00 GMT',
    );
    var done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [v1], manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    dav.files['$book/lm.mp3'] = second;
    final v2 = WebDavEntry.under(
      book,
      'lm.mp3',
      size: first.length,
      lastModified: 'Tue, 02 Jan 2026 00:00:00 GMT',
    );
    done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [v2], manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    expect(dav.requests.where((line) => line.contains('lm.mp3')), hasLength(2), reason: 'Last-Modified 变了要重下');
    final dir = await bookDir();
    expect(await File(WebDavCacheManager.localFilePath(dir, 'lm.mp3')).readAsBytes(), second);

    done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [v2], manual: true);
    await done.future.timeout(const Duration(seconds: 30));
    expect(dav.requests.where((line) => line.contains('lm.mp3')), hasLength(2), reason: '同一版本不重复下载');
  });

  test('ETag 变了（长度没变）就重下；ETag 没变不重复下载', () async {
    final first = bytes(8 * 1024, 21);
    final second = bytes(8 * 1024, 22);
    dav.files['$book/a.mp3'] = first;
    final entryV1 = WebDavEntry.under(book, 'a.mp3', size: first.length, etag: '"v1"');
    var done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entryV1], manual: true);
    await done.future.timeout(const Duration(seconds: 30));

    // 服务器内容换了、长度一样：只比长度的话会漏掉，必须比 ETag。
    dav.files['$book/a.mp3'] = second;
    final entryV2 = WebDavEntry.under(book, 'a.mp3', size: first.length, etag: '"v2"');
    done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entryV2], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1, reason: '重下已登记的文件不能让进度出现 2/1');
    expect(dav.requests.where((line) => line.contains('a.mp3')), hasLength(2), reason: 'ETag 变了要重下');

    final dir = await bookDir();
    final file = File(WebDavCacheManager.localFilePath(dir, 'a.mp3'));
    expect(await file.readAsBytes(), second);

    // ETag 没变：跳过，不再发请求。
    done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [entryV2], manual: true);
    await done.future.timeout(const Duration(seconds: 30));
    expect(dav.requests.where((line) => line.contains('a.mp3')), hasLength(2), reason: '同一份文件不重复下载');
  });

  test('429 限流 / 408 超时按可重试处理，不立即算文件失败', () async {
    for (final code in [429, 408]) {
      final name = 'r$code.mp3';
      dav.files['$book/$name'] = bytes(1024, code);
      dav.status['$book/$name'] = code;
      final done = nextFinished(book);
      WebDavCacheManager.downloadBook(
        config: config,
        bookPath: book,
        bookName: 'book',
        files: [WebDavEntry.under(book, name, size: 1024)],
        manual: true,
      );
      final event = await done.future.timeout(const Duration(seconds: 30));
      expect(event.done, 0);
      expect(
        dav.requests.where((line) => line.contains(name)),
        hasLength(5),
        reason: '$code 应走退避重试，而不是一次就放弃',
      );
    }
  });

  test('服务器一直 5xx：隔一会儿重试，用完次数就停下，不无限重试', () async {
    dav.files['$book/a.mp3'] = bytes(10 * 1024, 15);
    dav.status['$book/a.mp3'] = 503;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, 'a.mp3')], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 0);
    // 第一次 + 4 次重试
    expect(dav.requests.where((line) => line.contains('a.mp3')), hasLength(5));
    expect(WebDavCacheManager.activeDownloads(), isEmpty);
  });

  test('中断重试后的第二轮还在传时删除：删除要等这一轮真的停下，目录不会重新出现', () async {
    final data = discBook()['$book/CD2/02.mp3']!;
    // 第一轮：第一个文件就 5xx，任务按中断处理并安排重试。
    dav.status['$book/CD2/02.mp3'] = 503;
    // 重试间隔拉长，留出「在第二轮开跑之前布置现场」的时间。
    WebDavCacheManager.retryDelays = const [Duration(milliseconds: 600)];
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'CD2/02.mp3', size: data.length)],
      manual: true,
    );
    await waitUntil(() => dav.requests.isNotEmpty);
    expect(dav.requests, hasLength(1), reason: '前置: 第一轮已经请求过一次');

    // 第二轮马上要开跑：让它的请求压住响应头，卡在「收到请求还没开始收数据」。
    dav.status.remove('$book/CD2/02.mp3');
    dav.holdHeaders();
    await settle(120);
    await dav.headersHeld!.future.timeout(const Duration(seconds: 20));
    expect(dav.requests, hasLength(2), reason: '前置: 第二轮的请求已发出并被压住');

    // 这一轮还在传（卡在响应头上）时删缓存。
    final deleted = Completer<bool>();
    unawaited(WebDavCacheManager.deleteBook(book).then(
      (ok) => deleted.complete(ok),
      onError: (Object e) => deleted.completeError(e),
    ));
    await settle(400);
    // 修复前：任务对象上的「已停」信号是第一轮留下的旧 Completer（早就完成了），
    // 删除立刻放行，会和还在跑的下载抢同一个目录。修复后：删除等当前这一轮真正停下。
    expect(deleted.isCompleted, isFalse, reason: '删除必须等第二轮停下');
    dav.release();
    expect(await deleted.future.timeout(const Duration(seconds: 10)), isTrue);
    final dir = Directory('${(await WebDavCacheManager.cacheRoot()).path}'
        '/${WebDavApi(config).scopeKey}'
        '/${WebDavCacheManager.bookDirName(book)}');
    expect(await dir.exists(), isFalse);
    await settle(100);
    expect(await dir.exists(), isFalse, reason: '之后也不能重新出现');
  });

  test('206 的 Content-Range 对不上时不盲拼：扔掉残片从头再下', () async {
    final data = discBook()['$book/CD2/01.mp3']!; // 400KB
    final dir = Directory('${(await WebDavCacheManager.cacheRoot()).path}'
        '/${WebDavApi(config).scopeKey}'
        '/${WebDavCacheManager.bookDirName(book)}');
    await dir.create(recursive: true);
    // 残片按续传粒度对齐（256KB），比目标文件短：会带着 Range 续传。
    final part = File('${WebDavCacheManager.localFilePath(dir, 'CD2/01.mp3')}.part');
    await part.parent.create(recursive: true);
    await part.writeAsBytes(data.sublist(0, 256 * 1024));
    await WebDavCacheManager.seedPartMetaForTesting(
      part,
      WebDavEntry.under(book, 'CD2/01.mp3', size: data.length),
    );
    dav.lieAboutRangeStart = true;

    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [WebDavEntry.under(book, 'CD2/01.mp3', size: data.length)],
      manual: true,
    );
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1);
    expect(event.failed, 0);
    // 第一次带着续传起点，发现 Content-Range 对不上后从头再来（不带 Range）。
    final forFile = dav.requests.where((line) => line.contains('CD2/01.mp3')).toList();
    expect(forFile, hasLength(2));
    expect(forFile.first, contains('bytes=${256 * 1024}-'));
    expect(forFile.last.contains('range'), isFalse, reason: '重新下载不该再带 Range');
    expect(await part.exists(), isFalse);
    expect(await File(WebDavCacheManager.localFilePath(dir, 'CD2/01.mp3')).readAsBytes(), data);
  });

  test('缓存根不可用（建不出目录）：结束事件带失败数，不是 0 失败的「完成」', () async {
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.bindEventBus(bus);
    final blocker = File('${temp.path}/blocker');
    await blocker.writeAsString('x');
    WebDavCacheManager.cacheRootOverride = blocker.path; // 这个路径是个文件，目录建不出来
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: discEntries(), manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.failed, greaterThan(0), reason: '异常不能报成完整下完');
    expect(event.done, 0);
  });

  test('全部取消、清空全部缓存', () async {
    final data = bytes(1024 * 1024, 16);
    dav.files['$book/a.mp3'] = data;
    dav.chunkSize = 8 * 1024;
    dav.hold('$book/a.mp3', afterBytes: 64 * 1024);
    final firstDone = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, 'a.mp3')], manual: true);
    await dav.held!.future.timeout(const Duration(seconds: 20));
    final secondDone = nextFinished('/later');
    WebDavCacheManager.downloadBook(config: config, bookPath: '/later', bookName: 'later', files: [WebDavEntry.under('/later', 'x.mp3')], manual: true);
    await settle();
    expect(WebDavCacheManager.activeDownloads(), hasLength(2));

    WebDavCacheManager.cancelAllDownloads();
    await firstDone.future.timeout(const Duration(seconds: 10));
    await secondDone.future.timeout(const Duration(seconds: 10));
    expect(WebDavCacheManager.activeDownloads(), isEmpty);

    dav.release();
    await settle(100);
    dav.files['$book/b.mp3'] = bytes(50 * 1024, 17);
    final again = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, 'b.mp3')], manual: true);
    await again.future.timeout(const Duration(seconds: 30));
    expect(await WebDavCacheManager.listCachedBooks(), isNotEmpty);

    expect(await WebDavCacheManager.deleteAll(), isTrue);
    expect(await WebDavCacheManager.listCachedBooks(), isEmpty);
    expect(await WebDavCacheManager.totalCacheBytes(), 0);
  });

  test('中文、带空格和 # 的文件名原样落盘，请求地址按段编码', () async {
    const name = '第 1 回 #序章（上）.mp3';
    final data = bytes(3000, 18);
    dav.files['$book/$name'] = data;
    final done = nextFinished(book);
    WebDavCacheManager.downloadBook(config: config, bookPath: book, bookName: 'book', files: [WebDavEntry.under(book, name)], manual: true);
    final event = await done.future.timeout(const Duration(seconds: 30));
    expect(event.done, 1);
    final dir = await bookDir();
    expect(await File(WebDavCacheManager.localFilePath(dir, name)).readAsBytes(), data);
  });

  test('手动缓存跑完后补排被推迟的自动预取：范围外那几集不会断粮', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final files = [for (var i = 0; i < 12; i++) WebDavEntry.under(book, 'p$i.mp3', size: 1024)];
    for (var i = 0; i < 12; i++) {
      dav.files['$book/p$i.mp3'] = bytes(1024, 200 + i);
    }
    // 让手动任务停在第一个文件上：自动预取请求必须在它运行期间到达。
    dav.hold('$book/p0.mp3', afterBytes: 256);
    final manualDone = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: files,
      manual: true,
      priorityStartIndex: 0,
      limit: 3,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));
    final autoDone = nextFinishedWhere(book, (event) => event.done >= 8);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: files,
      priorityStartIndex: 3,
      priority: true,
      autoAhead: WebDavCacheManager.autoCacheAhead,
    );
    dav.release();
    await manualDone.future.timeout(const Duration(seconds: 30));
    await autoDone.future.timeout(const Duration(seconds: 30));
    final cached = (await WebDavCacheManager.cachedFilesIn(await bookDir())).keys.toSet();
    // 手动范围 p0..p2 之外，自动窗口 p4..p8 要在手动任务结束后补上；p3 是当前集不重复下。
    expect(cached, {'p0.mp3', 'p1.mp3', 'p2.mp3', 'p4.mp3', 'p5.mp3', 'p6.mp3', 'p7.mp3', 'p8.mp3'});
  });

  test('直连兜底只补一集：不能把整本清单改写成「只有 1 集」', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final files = [for (var i = 0; i < 6; i++) WebDavEntry.under(book, 'r$i.mp3', size: 1024)];
    for (var i = 0; i < 6; i++) {
      dav.files['$book/r$i.mp3'] = bytes(1024, 40 + i);
    }
    // 先建一份「整本 6 集」的清单（手动缓存第 1 集）。
    final first = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: files,
      manual: true,
      priorityStartIndex: 0,
      limit: 1,
    );
    await first.future.timeout(const Duration(seconds: 30));

    // 直连兜底的形态：只带当前一集、非权威、只下 1 集。
    final second = nextFinished(book);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [files[1]],
      manual: true,
      limit: 1,
      priorityStartIndex: 0,
      priority: true,
      authoritativeList: false,
      playbackRecovery: true,
    );
    await second.future.timeout(const Duration(seconds: 30));

    final summary = await WebDavCacheManager.cacheSummaryOf(book);
    expect(summary?.total, 6, reason: '兜底不能把总集数改成 1');
    expect(summary?.complete, isFalse);
    final entries = await WebDavCacheManager.loadCachedEntries(book);
    expect(entries.map((entry) => entry.name).toSet(), {'r0.mp3', 'r1.mp3'},
        reason: '其余缓存集不能被清单过滤掉');
  });

  test('运行中服务器原地换文件：并进来的新版本会补一轮重下', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final old = [for (var i = 0; i < 3; i++) WebDavEntry.under(book, 'v$i.mp3', size: 1024, etag: '"a$i"')];
    for (var i = 0; i < 3; i++) {
      dav.files['$book/v$i.mp3'] = bytes(1024, 120 + i);
    }
    dav.hold('$book/v0.mp3', afterBytes: 256);
    final done = nextFinishedWhere(book, (event) => event.done >= 3);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: old,
      manual: true,
      priorityStartIndex: 0,
      limit: 3,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));
    // 服务器把 v1 原地换成了新版本（路径不变、ETag/内容变了）。
    dav.files['$book/v1.mp3'] = bytes(1024, 200);
    final renamed = [
      old[0],
      WebDavEntry.under(book, 'v1.mp3', size: 1024, etag: '"b1"'),
      old[2],
    ];
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: renamed,
      manual: true,
      priorityStartIndex: 0,
      limit: 3,
    );
    dav.release();
    await done.future.timeout(const Duration(seconds: 30));
    // 第一轮用旧版本下过一次，补的那轮必须按新版本再下一次。
    expect(dav.requests.where((request) => request.contains('/v1.mp3')).length, greaterThanOrEqualTo(2));
  });

  test('兜底插队不挪手动范围起点：范围前面没下的集仍然会下', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final files = [for (var i = 0; i < 10; i++) WebDavEntry.under(book, 'u$i.mp3', size: 1024)];
    for (var i = 0; i < 10; i++) {
      dav.files['$book/u$i.mp3'] = bytes(1024, 90 + i);
    }
    dav.hold('$book/u2.mp3', afterBytes: 256);
    final manualDone = nextFinishedWhere(book, (event) => event.done >= 4);
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: files,
      manual: true,
      priorityStartIndex: 2,
      limit: 4,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));
    // 兜底要的是范围外的 u0：插队下载，但不能把起点从 2 挪到 0。
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [files[0]],
      manual: true,
      limit: 1,
      priorityStartIndex: 0,
      priority: true,
      authoritativeList: false,
      playbackRecovery: true,
    );
    dav.release();
    await manualDone.future.timeout(const Duration(seconds: 30));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    var cached = <String>{};
    while (DateTime.now().isBefore(deadline)) {
      cached = (await WebDavCacheManager.cachedFilesIn(await bookDir())).keys.toSet();
      if (cached.containsAll({'u0.mp3', 'u2.mp3', 'u3.mp3', 'u4.mp3', 'u5.mp3'})) break;
      await settle(50);
    }
    expect(cached, containsAll(<String>{'u0.mp3', 'u2.mp3', 'u3.mp3', 'u4.mp3', 'u5.mp3'}));
    expect(cached.contains('u1.mp3'), isFalse, reason: '手动范围从第 3 集开始，不能因为兜底把起点挪走');
  });
}

/// 一个最小的 WebDAV：只支持带 Range 的 GET。可以按路径强制状态码、按发送字节数把
/// 某一路响应停住（模拟网络变慢），好让测试在传输途中动手。
class _FakeDav {
  _FakeDav._(this.server, this.files);

  final HttpServer server;
  final Map<String, Uint8List> files;

  /// 路径 → 强制返回的状态码。
  final Map<String, int> status = {};

  /// 收到的请求：`GET <路径> [range: bytes=N-]`。
  final List<String> requests = [];
  final Map<String, int> _sent = {};

  int chunkSize = 32 * 1024;

  /// 把 206 响应的 Content-Range 起点谎报成 0（数据还是按真实 offset 发的）。
  bool lieAboutRangeStart = false;

  /// 把 206 的 Content-Range 总长写成 *（模拟不给总长的服务器）。
  bool hideRangeTotal = false;

  String? _holdPath;
  int _holdAfter = 0;
  Completer<void>? held;
  Completer<void>? _release;

  static Future<_FakeDav> start(Map<String, Uint8List> files) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dav = _FakeDav._(server, files);
    server.listen((request) => unawaited(dav._handle(request)));
    return dav;
  }

  /// 让 [path] 这一路响应发够 [afterBytes] 字节后停住，直到 [release]。
  void hold(String path, {required int afterBytes}) {
    _holdPath = path;
    _holdAfter = afterBytes;
    held = Completer<void>();
    _release = Completer<void>();
  }

  void release() {
    final release = _release;
    if (release != null && !release.isCompleted) release.complete();
  }

  /// 让接下来这一个请求「收到后先压着响应头不发」，直到 [release]。
  /// 用来复现「请求已发出、客户端还没开始收数据」这个窗口里取消任务的竞态。
  bool _holdHeaders = false;
  Completer<void>? headersHeld;

  void holdHeaders() {
    _holdHeaders = true;
    headersHeld = Completer<void>();
    _release = Completer<void>();
  }

  Future<void> close() => server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    // pathSegments 是解码后的；服务器那边用的是解码后的规范路径。
    final path = '/${request.uri.pathSegments.join('/')}';
    final range = request.headers.value(HttpHeaders.rangeHeader);
    requests.add('GET $path${range != null ? ' [range: $range]' : ''}');
    final response = request.response;

    final forced = status[path];
    if (forced != null) {
      response.statusCode = forced;
      await response.close();
      return;
    }
    final bytes = files[path];
    if (bytes == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    var offset = 0;
    if (range != null) {
      final match = RegExp(r'bytes=(\d+)-').firstMatch(range);
      if (match != null) offset = int.parse(match.group(1)!);
      if (offset >= bytes.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      // lieAboutRangeStart = 模拟一台 Range 处理坏了的服务器：数据从 offset 给，
      // 头里却声称从 0 开始。客户端必须核对 Content-Range，别把对不上的数据拼进残片。
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        lieAboutRangeStart
            ? 'bytes 0-${bytes.length - 1}/${bytes.length}'
            : hideRangeTotal
                ? 'bytes $offset-${bytes.length - 1}/*'
                : 'bytes $offset-${bytes.length - 1}/${bytes.length}',
      );
    }
    if (_holdHeaders) {
      _holdHeaders = false; // 只拦这一个请求
      headersHeld?.complete();
      await _release?.future;
    }
    response.contentLength = bytes.length - offset;
    try {
      var sent = offset;
      while (sent < bytes.length) {
        final end = math.min(sent + chunkSize, bytes.length);
        final chunk = Uint8List.sublistView(bytes, sent, end);
        response.add(chunk);
        await response.flush();
        sent = end;
        _sent[path] = sent;
        if (path == _holdPath && sent >= _holdAfter) {
          final heldCompleter = held;
          if (heldCompleter != null && !heldCompleter.isCompleted) heldCompleter.complete();
          await _release?.future;
        }
      }
      await response.close();
    } catch (_) {
      // 客户端中途断了（取消、断网）：这一路到此为止。
    }
  }
}
