import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 断点续传验证器状态机 + 缓存版本状态回归（T023/T024/T025，D9/D10）：
/// * 残片无 ETag、当前有 ETag → 丢弃残片重下；
/// * 双方 ETag 不同 / 一侧缺失 → 重下；
/// * 双方都没有验证器：只有同一进程的残片才可续传，跨进程必须重下；
/// * 同大小不证明同内容：ETag 变化判 STALE，进度不能提前 100%；
/// * 任务合并按路径集合与 authoritativeList，priority index 按路径重映射。
void main() {
  const book = '/dav/resume-book';
  const block = 256 * 1024;

  late Directory temp;
  late EventBus bus;
  late _VersionDav dav;
  late WebDavConfig config;
  late String scopeKey;

  Uint8List bytes(int length, int seed) => Uint8List.fromList(
    List<int>.generate(length, (i) => (i * 17 + seed * 13 + (i >> 7)) & 0xFF),
  );

  String relOf(String name) => name;

  WebDavEntry entryFor(
    String name,
    int size, {
    String etag = '',
    String lastModified = '',
  }) => WebDavEntry.under(
    book,
    relOf(name),
    size: size,
    etag: etag,
    lastModified: lastModified,
  );

  Future<Directory> scopedDir() async {
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}$scopeKey'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> seedPart(
    String name,
    Uint8List bytes,
    WebDavEntry meta, {
    String? session,
  }) async {
    final dir = await scopedDir();
    final part = File(
      '${WebDavCacheManager.localFilePath(dir, relOf(name))}.part',
    );
    await part.writeAsBytes(bytes);
    await WebDavCacheManager.seedPartMetaForTesting(
      part,
      meta,
      session: session,
    );
  }

  Completer<WebDavCacheEvent> nextFinished() {
    final completer = Completer<WebDavCacheEvent>();
    final sub = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == book && event.finished && !completer.isCompleted) {
        completer.complete(event);
      }
    });
    completer.future.whenComplete(() => unawaited(sub.cancel()));
    return completer;
  }

  setUp(() async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);

    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.retryDelays = const [Duration(milliseconds: 20)];
    WebDavCacheManager.minFreeReserveBytes = 0;
    temp = await Directory.systemTemp.createTemp('wdav_resume_version_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    bus = EventBus();
    WebDavCacheManager.bindEventBus(bus);
    dav = await _VersionDav.start();
    config = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: dav.server.address.address,
      port: dav.server.port,
      rootPath: '/',
      username: 'user',
      password: 'pass',
      rememberPassword: true,
    );
    scopeKey = WebDavApi(config).scopeKey;
  });

  tearDown(() async {
    await WebDavCacheManager.resetForTesting();
    StorageSpace.debugFreeBytesOverride = null;
    StorageSpace.resetCache();
    await WebDavNetwork.resetForTesting();
    await dav.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('残片无 ETag、当前有 ETag：丢弃残片完整重下', () async {
    final data = bytes(400 * 1024, 1);
    dav.files['$book/a.mp3'] = data;
    dav.etags['$book/a.mp3'] = '"v1"';
    await seedPart(
      'a.mp3',
      data.sublist(0, block),
      entryFor('a.mp3', data.length),
    );
    final entry = entryFor('a.mp3', data.length, etag: '"v1"');

    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));

    expect(dav.rangesFor('$book/a.mp3'), hasLength(1));
    expect(
      dav.rangesFor('$book/a.mp3').single,
      isNull,
      reason: '残片无验证器，不能拼到有 ETag 的文件上',
    );
    final dir = await scopedDir();
    expect(
      await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).readAsBytes(),
      data,
    );
  });

  test('残片有 ETag、当前无 ETag：同样不能续传', () async {
    final data = bytes(400 * 1024, 2);
    dav.files['$book/b.mp3'] = data;
    await seedPart(
      'b.mp3',
      data.sublist(0, block),
      entryFor('b.mp3', data.length, etag: '"old"'),
    );
    final entry = entryFor('b.mp3', data.length);

    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));

    expect(dav.rangesFor('$book/b.mp3').single, isNull);
  });

  test('双方 ETag 不同：丢弃残片完整重下', () async {
    final data = bytes(400 * 1024, 3);
    dav.files['$book/c.mp3'] = data;
    dav.etags['$book/c.mp3'] = '"new"';
    await seedPart(
      'c.mp3',
      data.sublist(0, block),
      entryFor('c.mp3', data.length, etag: '"old"'),
    );
    final entry = entryFor('c.mp3', data.length, etag: '"new"');

    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));

    expect(dav.rangesFor('$book/c.mp3').single, isNull, reason: '版本不同不能拼残片');
  });

  test('双方都没有验证器：同一进程可续传，跨进程必须重下', () async {
    final data = bytes(512 * 1024, 4);
    dav.files['$book/d.mp3'] = data;
    final entry = entryFor('d.mp3', data.length);

    // 同一进程（默认 session）：续传，请求带 Range。
    await seedPart('d.mp3', data.sublist(0, block), entry);
    var done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));
    expect(dav.rangesFor('$book/d.mp3').single, contains('bytes=$block-'));

    // 跨进程：残片目录清掉重造，session 改成上一次启动。
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.bindEventBus(bus);
    await WebDavCacheManager.deleteBook(book, scopeKey: scopeKey);
    dav.requests.clear();
    dav.ranges.clear();
    await seedPart(
      'd.mp3',
      data.sublist(0, block),
      entry,
      session: 'previous-launch',
    );
    done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));
    expect(dav.rangesFor('$book/d.mp3').single, isNull, reason: '跨启动且无验证器不能续传');
  });

  test('同大小但 ETag 变化：判为 STALE，进度不提前计入完成', () async {
    final first = bytes(64 * 1024, 5);
    final second = bytes(64 * 1024, 6);
    dav.files['$book/e.mp3'] = first;
    dav.etags['$book/e.mp3'] = '"v1"';
    final v1 = entryFor('e.mp3', first.length, etag: '"v1"');
    var done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [v1],
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 20));
    expect(
      await WebDavCacheManager.stalePathsFor(book, [v1], scopeKey: scopeKey),
      isEmpty,
    );

    final v2 = entryFor('e.mp3', first.length, etag: '"v2"');
    expect(
      await WebDavCacheManager.stalePathsFor(book, [v2], scopeKey: scopeKey),
      {'e.mp3'},
      reason: '同大小但 ETag 变了必须判 STALE',
    );

    // 服务器换成同大小的新内容：下载开始后进度应为 0（旧版本不算 valid）。
    dav.files['$book/e.mp3'] = second;
    dav.etags['$book/e.mp3'] = '"v2"';
    dav.hold('$book/e.mp3', afterBytes: 1024);
    done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [v2],
      manual: true,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));
    final progress = WebDavCacheManager.activeDownloads().firstWhere(
      (item) => item.bookPath == book,
    );
    expect(progress.done, 0, reason: 'stale 版本不能提前计入 done');
    dav.release();
    final event = await done.future.timeout(const Duration(seconds: 20));
    expect(event.done, 1);
    final dir = await scopedDir();
    expect(
      await File(WebDavCacheManager.localFilePath(dir, 'e.mp3')).readAsBytes(),
      second,
    );
  });

  test('无验证器且跨启动的已有缓存：unknown 不计入 done，也不会被当成 100%', () async {
    final data = bytes(16 * 1024, 7);
    dav.files['$book/f.mp3'] = data;
    final entry = entryFor('f.mp3', data.length);
    final dir = await scopedDir();
    await File(WebDavCacheManager.localFilePath(dir, 'f.mp3'))
        .writeAsBytes(data);
    final manifest = File('${dir.path}${Platform.pathSeparator}manifest.json');
    await manifest.writeAsString(
      jsonEncode({
        'v': 3,
        'bookPath': book,
        'bookName': 'book',
        'total': 1,
        'expected': ['f.mp3'],
        'files': {
          'f.mp3': {
            'size': data.length,
            'at': DateTime.now().toIso8601String(),
            'listed': data.length,
            'etag': '',
            'lm': '',
            'session': 'previous-launch',
          },
        },
      }),
    );

    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: [entry],
      manual: true,
    );
    final event = await done.future.timeout(const Duration(seconds: 20));
    expect(event.done, 0, reason: 'unknown（跨启动、无验证器）不能算有效缓存');
    expect(event.total, 1);
  });

  test('手动范围与逐集选择合并：取并集，既不丢选择也不扩成整本', () async {
    final a = bytes(16 * 1024, 20);
    final b = bytes(16 * 1024, 21);
    final c = bytes(16 * 1024, 22);
    final d = bytes(16 * 1024, 23);
    for (final (name, data) in [
      ('a.mp3', a),
      ('b.mp3', b),
      ('c.mp3', c),
      ('d.mp3', d),
    ]) {
      dav.files['$book/$name'] = data;
    }
    dav.chunkSize = 1024;
    final all = [
      entryFor('a.mp3', a.length),
      entryFor('b.mp3', b.length),
      entryFor('c.mp3', c.length),
      entryFor('d.mp3', d.length),
    ];
    // 按住 a.mp3：第一个手动任务停在「正在传」，第二个请求会并进它。
    dav.hold('$book/a.mp3', afterBytes: 4096);
    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: all,
      manual: true,
      priorityStartIndex: 0,
      limit: 2,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));

    // 用户又勾选 d.mp3：与旧范围「从第 0 集往后 2 集」取并集 = {a,b,d}。
    // 不能丢掉 d.mp3（用户新点的选择被静默吞掉），也不能把范围扩成整本
    // （c.mp3 不在用户要求的范围内，白下一集）。
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: all,
      manual: true,
      priorityStartIndex: 0,
      manualSelection: {'d.mp3'},
    );
    dav.release();
    await done.future.timeout(const Duration(seconds: 20));

    final dir = await scopedDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys.toSet(), {
      'a.mp3',
      'b.mp3',
      'd.mp3',
    }, reason: '手动范围 {a,b} 与逐集选择 {d} 应取并集；c.mp3 不在范围内不该被下');
  });

  test('任务合并：authoritative 清单覆盖旧子集，priority index 按路径重映射', () async {
    final a = bytes(16 * 1024, 10);
    final b = bytes(16 * 1024, 11);
    final x = bytes(16 * 1024, 12);
    final y = bytes(16 * 1024, 13);
    for (final (name, data) in [
      ('a.mp3', a),
      ('b.mp3', b),
      ('x.mp3', x),
      ('y.mp3', y),
    ]) {
      dav.files['$book/$name'] = data;
    }
    dav.chunkSize = 1024;
    dav.hold('$book/a.mp3', afterBytes: 4096);

    final subset = [entryFor('a.mp3', a.length), entryFor('b.mp3', b.length)];
    final full = [
      entryFor('x.mp3', x.length),
      entryFor('y.mp3', y.length),
      entryFor('a.mp3', a.length),
      entryFor('b.mp3', b.length),
    ];
    final done = nextFinished();
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: subset,
      manual: true,
      priorityStartIndex: 0,
      limit: 2,
    );
    await dav.held!.future.timeout(const Duration(seconds: 10));

    // 更全的权威清单到了：合并后「当前集」必须仍然是 a.mp3（按路径重映射，
    // 不能沿用旧下标或落到 clamp 后的 x.mp3）。
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: book,
      bookName: 'book',
      files: full,
      manual: true,
      priorityStartIndex: 2,
      limit: 2,
    );
    dav.release();
    await done.future.timeout(const Duration(seconds: 20));

    final dir = await scopedDir();
    final cached = await WebDavCacheManager.cachedFilesIn(dir);
    expect(cached.keys.toSet(), {'a.mp3', 'b.mp3'}, reason: '不能把范围改成从 x/y 开始');
    final manifest = jsonDecode(
      await File('${dir.path}${Platform.pathSeparator}manifest.json')
          .readAsString(),
    ) as Map<String, dynamic>;
    final expected = (manifest['expected'] as List).cast<String>().toSet();
    expect(expected, {
      'x.mp3',
      'y.mp3',
      'a.mp3',
      'b.mp3',
    }, reason: 'authoritative 清单覆盖旧子集，expected 必须是新的完整路径集合');
  });
}

/// 支持 Range / ETag 的本地假 WebDAV 服务器，可按住某个响应制造进度观察窗口。
class _VersionDav {
  _VersionDav._(this.server);

  final HttpServer server;
  final Map<String, Uint8List> files = {};
  final Map<String, String> etags = {};

  /// 每次 GET 的 Range 头（没有 Range 时为 null）。
  final Map<String, List<String?>> ranges = {};
  final List<String> requests = [];

  int chunkSize = 16 * 1024;
  String? _holdPath;
  int _holdAfter = 0;
  Completer<void>? held;
  Completer<void>? _release;

  static Future<_VersionDav> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dav = _VersionDav._(server);
    server.listen((request) => unawaited(dav._handle(request)));
    return dav;
  }

  List<String?> rangesFor(String path) => ranges[path] ?? const [];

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

  Future<void> close() => server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final path = '/${request.uri.pathSegments.join('/')}';
    final range = request.headers.value(HttpHeaders.rangeHeader);
    requests.add('GET $path${range == null ? '' : ' [range: $range]'}');
    (ranges[path] ??= <String?>[]).add(range);
    final response = request.response;
    final data = files[path];
    if (data == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    var offset = 0;
    if (range != null) {
      final match = RegExp(r'bytes=(\d+)-').firstMatch(range);
      if (match != null) offset = int.parse(match.group(1)!);
      if (offset >= data.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $offset-${data.length - 1}/${data.length}',
      );
    }
    final etag = etags[path];
    if (etag != null) response.headers.set(HttpHeaders.etagHeader, etag);
    response.contentLength = data.length - offset;
    try {
      var sent = offset;
      while (sent < data.length) {
        final end = math.min(sent + chunkSize, data.length);
        response.add(Uint8List.sublistView(data, sent, end));
        await response.flush();
        sent = end;
        if (path == _holdPath && sent >= _holdAfter) {
          final heldCompleter = held;
          if (heldCompleter != null && !heldCompleter.isCompleted) {
            heldCompleter.complete();
          }
          await _release?.future;
        }
      }
      await response.close();
    } catch (_) {
      // 客户端中断：这一路结束。
    }
  }
}
