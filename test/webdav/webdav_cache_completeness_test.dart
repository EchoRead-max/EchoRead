import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_resume.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓存完整性回归：expected 非空、无重复、数量==total、全存在且非零才算完整；
/// 非权威列表（离线/截断）不得写成完整 expected/total。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late WebDavConfig config;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavCacheManager.resetForTesting();
    temp = await Directory.systemTemp.createTemp('wdav_complete_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    config = WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'example.com',
      port: 443,
      rootPath: '/dav',
      username: 'u',
      password: 'p',
      rememberPassword: true,
    );
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
  });

  tearDown(() async {
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  String scopeOf() => WebDavApi(config).scopeKey;

  Future<Directory> seedBook(
    String bookPath,
    List<String> relPaths, {
    int total = -1,
    List<String>? expected,
    List<int>? sizes,
    bool legacy = false,
  }) async {
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory('${root.path}${Platform.pathSeparator}${scopeOf()}'
        '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(bookPath)}');
    await dir.create(recursive: true);
    for (var i = 0; i < relPaths.length; i++) {
      final file = File('${dir.path}${Platform.pathSeparator}${relPaths[i]}');
      await file.parent.create(recursive: true);
      final size = sizes == null ? 4 : sizes[i];
      await file.writeAsBytes(List<int>.filled(size, 1));
    }
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': legacy ? 2 : 3,
      'bookPath': bookPath,
      'bookName': 'book',
      'total': total < 0 ? (expected?.length ?? relPaths.length) : total,
      if (!legacy) 'expected': expected ?? relPaths,
      'files': {
        for (var i = 0; i < relPaths.length; i++)
          relPaths[i]: {'size': sizes == null ? 4 : sizes[i], 'listed': sizes == null ? 4 : sizes[i]},
      },
    }), flush: true);
    return dir;
  }

  group('evaluateCacheCompleteness 纯函数', () {
    Map<String, int> present(int count, {int size = 4}) =>
        {for (var i = 0; i < count; i++) 'f$i.mp3': size};

    test('10/100：数量不等于总数，不完整', () {
      final result = evaluateCacheCompleteness(
        [for (var i = 0; i < 10; i++) 'f$i.mp3'],
        100,
        present(10),
      );
      expect(result.complete, isFalse);
      expect(result.reason, CacheCompletenessReason.countMismatch);
    });

    test('expected 重复：不完整', () {
      final result = evaluateCacheCompleteness(['a.mp3', 'a.mp3'], 2, present(1));
      expect(result.complete, isFalse);
      expect(result.reason, CacheCompletenessReason.duplicatePaths);
    });

    test('0 字节文件：不完整', () {
      final result = evaluateCacheCompleteness(['a.mp3'], 1, {'a.mp3': 0});
      expect(result.complete, isFalse);
      expect(result.reason, CacheCompletenessReason.emptyFiles);
    });

    test('全存在且非零：完整', () {
      final result = evaluateCacheCompleteness(['a.mp3', 'b.mp3'], 2, {'a.mp3': 3, 'b.mp3': 4});
      expect(result.complete, isTrue);
      expect(result.reason, CacheCompletenessReason.complete);
    });

    test('expected 为空 / total 缺失：不完整', () {
      expect(evaluateCacheCompleteness(const [], 0, const {}).reason, CacheCompletenessReason.emptyExpected);
      expect(evaluateCacheCompleteness(['a.mp3'], null, {'a.mp3': 1}).reason, CacheCompletenessReason.missingTotal);
    });
  });

  test('Manifest 10/100：cacheSnapshot / listCachedBooks / cachedManifestCountOf 都判不完整', () async {
    const book = '/dav/partial';
    final rels = [for (var i = 0; i < 10; i++) 'f$i.mp3'];
    await seedBook(book, rels, total: 100, expected: rels);

    final snapshot = await WebDavCacheManager.cacheSnapshot(book, scopeKey: scopeOf());
    expect(snapshot, isNotNull);
    expect(snapshot!.summary.isComplete, isFalse);
    expect(snapshot.summary.complete, isFalse);

    final listed = await WebDavCacheManager.listCachedBooks();
    expect(listed.single.isComplete, isFalse);

    final lightweight = await WebDavCacheManager.cachedManifestCountOf(book, scopeKey: scopeOf());
    expect(lightweight?.isComplete, isFalse);
  });

  test('全存在且非零：完整；0 字节/重复 expected 判不完整', () async {
    const book = '/dav/full';
    final rels = ['01.mp3', '02.mp3'];
    await seedBook(book, rels);
    expect((await WebDavCacheManager.cacheSummaryOf(book, scopeKey: scopeOf()))?.isComplete, isTrue);

    const zero = '/dav/zero';
    await seedBook(zero, ['01.mp3', '02.mp3'], sizes: [0, 4]);
    expect((await WebDavCacheManager.cacheSummaryOf(zero, scopeKey: scopeOf()))?.isComplete, isFalse);

    const dup = '/dav/dup';
    await seedBook(dup, ['01.mp3', '02.mp3'], expected: ['01.mp3', '01.mp3']);
    expect((await WebDavCacheManager.cacheSummaryOf(dup, scopeKey: scopeOf()))?.isComplete, isFalse);
  });

  test('planLaunch：部分缓存联网取完整清单；离线用部分缓存', () {
    final cached = [for (var i = 0; i < 10; i++) WebDavEntry.under('/dav/book', 'f$i.mp3', size: 4)];
    final online = planLaunch(progress: null, cached: cached, cacheTotal: 100, offline: false);
    expect(online.useCache, isFalse);
    final offline = planLaunch(progress: null, cached: cached, cacheTotal: 100, offline: true);
    expect(offline.useCache, isTrue);
    expect(offline.partial, isTrue);
    // complete=true 也不能推翻数量核对。
    final lying = planLaunch(progress: null, cached: cached, cacheTotal: 100, cacheComplete: true, offline: false);
    expect(lying.useCache, isFalse);
  });

  test('非权威列表下载：manifest 不写 expected/total，不冒充整本', () async {
    // 这个用例要连本机 HttpServer：临时关掉 Flutter test 的 400 HTTP 拦截。
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final data = Uint8List.fromList(List<int>.generate(64, (i) => i));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.statusCode = 200;
      request.response.headers.set('content-type', 'audio/mpeg');
      request.response.contentLength = data.length;
      request.response.add(data);
      await request.response.close();
    });
    final cfg = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      rootPath: '/dav',
      username: 'u',
      password: 'p',
      rememberPassword: true,
    );
    const book = '/dav/offline-partial';
    final entry = WebDavEntry.under(book, '01.mp3', size: data.length);

    final done = Completer<WebDavCacheEvent>();
    final bus = EventBus();
    WebDavCacheManager.bindEventBus(bus);
    final events = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == book && event.finished && !done.isCompleted) done.complete(event);
    });
    WebDavCacheManager.downloadBook(
      config: cfg,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
      authoritativeList: false,
    );
    await done.future.timeout(const Duration(seconds: 20));
    await events.cancel();

    final dir = await WebDavCacheManager.existingBookDir(book, scopeKey: WebDavApi(cfg).scopeKey);
    expect(dir, isNotNull);
    final manifest = jsonDecode(await File('${dir!.path}${Platform.pathSeparator}manifest.json').readAsString()) as Map<String, dynamic>;
    expect(manifest['expected'], isNull, reason: '非权威列表不能写 expected');
    expect(manifest['total'], isNull, reason: '非权威列表不能写 total');

    final summary = await WebDavCacheManager.cacheSummaryOf(book, scopeKey: WebDavApi(cfg).scopeKey);
    expect(summary?.complete, isNull);
    expect(summary?.isComplete, isFalse);
  });

  test('权威清单变短（服务器删集）：旧 manifest 更大的 total 必须收小，否则永远判不完整', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final data = Uint8List.fromList(List<int>.generate(64, (i) => i));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.statusCode = 200;
      request.response.headers.set('content-type', 'audio/mpeg');
      request.response.contentLength = data.length;
      request.response.add(data);
      await request.response.close();
    });

    const book = '/dav/shrunk';
    // 旧清单记着 5 集（服务器以前有 5 集），现在服务器只剩 2 集。
    await seedBook(
      book,
      ['01.mp3', '02.mp3'],
      total: 5,
      expected: ['01.mp3', '02.mp3', '03.mp3', '04.mp3', '05.mp3'],
    );

    final cfg = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      rootPath: '/dav',
      username: 'u',
      password: 'p',
      rememberPassword: true,
    );
    final entries = [
      WebDavEntry.under(book, '01.mp3', size: data.length),
      WebDavEntry.under(book, '02.mp3', size: data.length),
    ];
    final done = Completer<WebDavCacheEvent>();
    final bus = EventBus();
    WebDavCacheManager.bindEventBus(bus);
    final events = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == book && event.finished && !done.isCompleted) done.complete(event);
    });
    WebDavCacheManager.downloadBook(
      config: cfg,
      bookPath: book,
      bookName: 'book',
      files: entries,
      manual: true,
      authoritativeList: true,
    );
    await done.future.timeout(const Duration(seconds: 20));
    await events.cancel();

    final dir = await WebDavCacheManager.existingBookDir(book, scopeKey: WebDavApi(cfg).scopeKey);
    expect(dir, isNotNull);
    final manifest = jsonDecode(
      await File('${dir!.path}${Platform.pathSeparator}manifest.json').readAsString(),
    ) as Map<String, dynamic>;
    expect(manifest['total'], 2, reason: '权威清单只有 2 集：total 不能保留旧的 5');
    expect((manifest['expected'] as List).length, 2);

    final summary = await WebDavCacheManager.cacheSummaryOf(book, scopeKey: WebDavApi(cfg).scopeKey);
    expect(summary?.complete, isTrue, reason: '2/2 全部存在且非零，应判完整');
    expect(summary?.isComplete, isTrue);
  });

  test('离线/截断列表禁止提交整本缓存（UI 守卫原因）', () {
    expect(WebDavBookDetailPage.cacheWholeBookBlocked(offline: true, truncated: false), 'webdav.cache_needs_online');
    expect(WebDavBookDetailPage.cacheWholeBookBlocked(offline: false, truncated: true), 'webdav.folders_truncated');
    expect(WebDavBookDetailPage.cacheWholeBookBlocked(offline: false, truncated: false), isNull);
  });
}
