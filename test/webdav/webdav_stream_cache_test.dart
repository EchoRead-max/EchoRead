import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 边播边缓存：播放流里已经收到的字节旁路写进缓存，不额外发请求；
/// 收满一整集才转正，拖动跳段就放弃（不拼残缺文件）。
void main() {
  final body = Uint8List(512 * 1024);
  for (var i = 0; i < body.length; i++) {
    body[i] = i & 0xFF;
  }

  late Directory temp;
  late HttpServer server;
  late WebDavConfig config;
  late List<String> requests;

  WebDavEntry entry() => WebDavEntry(
        hrefPath: '/dav/a.mp3',
        name: 'a.mp3',
        isCollection: false,
        contentLength: body.length,
        etag: '"v1"',
      );

  Future<List<String>> cacheFiles() async {
    final dir = await WebDavCacheManager.existingBookDir('/dav', scopeKey: WebDavApi(config).scopeKey);
    if (dir == null) return const <String>[];
    final result = <String>[];
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) result.add(entity.path);
    }
    return result;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    temp = await Directory.systemTemp.createTemp('wdav_stream_cache_');
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}cache';
    requests = <String>[];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri.path);
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final endInclusive = (match?.group(2) == null || match!.group(2)!.isEmpty)
          ? body.length - 1
          : math.min(int.parse(match.group(2)!), body.length - 1);
      final slice = body.sublist(start, math.min(endInclusive + 1, body.length));
      request.response.headers.set('content-type', 'audio/mpeg');
      request.response.headers.set('etag', '"v1"');
      if (range == null) {
        request.response.statusCode = 200;
        request.response.contentLength = body.length;
        request.response.add(body);
      } else {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-$endInclusive/${body.length}');
        request.response.contentLength = slice.length;
        request.response.add(slice);
      }
      await request.response.close();
    });
    config = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: '127.0.0.1',
      port: server.port,
      rootPath: '/',
      username: 'u',
      password: 'p',
      rememberPassword: true,
    );
  });

  tearDown(() async {
    StorageSpace.resetCache();
    await WebDavCacheManager.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await server.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('边播边缓存：收满一整集自动转正并写清单，不额外发请求', () async {
    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    );
    expect(writer, isNotNull);
    final source = WebDavStreamAudioSource(
      config: config,
      entry: entry(),
      onChunk: writer!.accept,
      onWindowEnd: writer.pause,
    );
    final response = await source.request();
    var received = 0;
    await for (final chunk in response.stream) {
      received += chunk.length;
    }
    expect(received, body.length);
    expect(requests.where((path) => path == '/dav/a.mp3').length, 1, reason: '旁路写盘不能再发一次请求');

    final dir = await WebDavCacheManager.existingBookDir('/dav', scopeKey: WebDavApi(config).scopeKey);
    expect(dir, isNotNull);
    final file = File(WebDavCacheManager.localFilePath(dir!, 'a.mp3'));
    expect(await file.exists(), isTrue);
    expect(await file.length(), body.length);
    expect(await file.readAsBytes(), body);

    final summary = await WebDavCacheManager.cacheSummaryOf('/dav', scopeKey: WebDavApi(config).scopeKey);
    expect(summary?.cached, 1);
    final entries = await WebDavCacheManager.loadCachedEntries('/dav', scopeKey: WebDavApi(config).scopeKey);
    expect(entries.map((entry) => entry.name), ['a.mp3']);
  });

  test('拖动跳段：拼不出整份就放弃，不留最终文件与残片', () async {
    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    writer.accept(0, body.sublist(0, 1024));
    writer.accept(body.length ~/ 2, body.sublist(0, 16));
    await writer.pause();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final files = await cacheFiles();
    expect(files.where((path) => path.endsWith('.streampart')), isEmpty);
    expect(files.where((path) => path.endsWith('a.mp3')), isEmpty);
  });

  test('删除缓存撞上在途首窗写盘：目录不被晚到的写盘器复活', () async {
    // accept 同步返回，写盘在链上排队（首窗要建目录/开文件，跨好几个 await）。
    // 旧实现的 _discard 不等在途 _write：deleteBook 删完目录后，卡在建目录上的
    // _write 恢复执行会把目录和 streampart 重建出来，刚删的书「复活」。
    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    writer.accept(0, body.sublist(0, 4096));
    final gone = await WebDavCacheManager.deleteBook('/dav', scopeKey: WebDavApi(config).scopeKey);
    expect(gone, isTrue);
    // 给任何「漏网」的异步收尾留足时间：复活是异步的，删完立刻查查不出来。
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final files = await cacheFiles();
    expect(files.where((path) => path.endsWith('.streampart')), isEmpty,
        reason: '被丢弃的写盘器不能再留下残片');
    expect(files.where((path) => path.endsWith('a.mp3')), isEmpty);
    final dir = await WebDavCacheManager.existingBookDir('/dav', scopeKey: WebDavApi(config).scopeKey);
    expect(dir, isNull, reason: '删除后的书目录不能被在途写盘重建回来');
  });

  test('0 字节残档不算已缓存：旁路写盘能覆盖它，流满转正也能换掉它', () async {
    // 旧 bug/磁盘异常留下的 0 字节文件：旧实现在两处都把它当「已有目标」，
    // 写盘器直接放弃、转正器把写满的 streampart 删掉——这一集永远缓存不上。
    final scope = WebDavApi(config).scopeKey;
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}'
      '${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}$scope'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName('/dav')}',
    );
    await dir.create(recursive: true);
    await File(WebDavCacheManager.localFilePath(dir, 'a.mp3')).writeAsBytes(const <int>[]);
    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    final source = WebDavStreamAudioSource(
      config: config,
      entry: entry(),
      onChunk: writer.accept,
      onWindowEnd: writer.pause,
    );
    final response = await source.request();
    await for (final _ in response.stream) {}
    final file = File(WebDavCacheManager.localFilePath(dir, 'a.mp3'));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) &&
        (!await file.exists() || await file.length() != body.length)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await file.exists(), isTrue, reason: '0 字节残档要被完整的流覆盖');
    expect(await file.length(), body.length);
    expect(await file.readAsBytes(), body);
  });

  test('流式补进来的新集要进 expected：离线列表不能漏掉它', () async {
    // 先建一份「只有 other.mp3」的权威清单（模拟服务器后来才新增 a.mp3）。
    final other = WebDavEntry(
      hrefPath: '/dav/other.mp3',
      name: 'other.mp3',
      isCollection: false,
      contentLength: body.length,
      etag: '"v1"',
    );
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      files: [other],
      manual: true,
      priorityStartIndex: 0,
      limit: 1,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      final summary = await WebDavCacheManager.cacheSummaryOf('/dav');
      // 等首轮手动缓存真正把清单（cached + total）写完整：只看文件已落盘会
      // 撞上「文件在、manifest 还没写 total」的窗口，后面流式补集就会写出 null。
      if ((summary?.cached ?? 0) >= 1 && summary?.total == 1) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    final source = WebDavStreamAudioSource(
      config: config,
      entry: entry(),
      onChunk: writer.accept,
      onWindowEnd: writer.pause,
    );
    final response = await source.request();
    await for (final _ in response.stream) {}

    final entries = await WebDavCacheManager.loadCachedEntries('/dav');
    expect(entries.map((entry) => entry.name).toSet(), {'other.mp3', 'a.mp3'});
    final summary = await WebDavCacheManager.cacheSummaryOf('/dav');
    expect(summary?.total, 2, reason: 'expected 要补上新集并同步总数');
  });

  test('同一本书多集各自挂写盘器：装队列时不会互相顶掉', () async {
    // 装队列会为每个远程集各建一个写盘器；注册表若只按「书」做键，后一集
    // 会把前一集的写盘器停掉，结果只有最后一集能边播边缓存。
    final a = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    final bEntry = WebDavEntry(
      hrefPath: '/dav/b.mp3',
      name: 'b.mp3',
      isCollection: false,
      contentLength: body.length,
      etag: '"v1"',
    );
    final b = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: bEntry,
    )!;
    for (final writer in [a, b]) {
      for (var off = 0; off < body.length; off += 65536) {
        writer.accept(off, body.sublist(off, math.min(off + 65536, body.length)));
      }
      await writer.pause();
    }
    final dir = await WebDavCacheManager.existingBookDir('/dav', scopeKey: WebDavApi(config).scopeKey);
    final fa = File(WebDavCacheManager.localFilePath(dir!, 'a.mp3'));
    final fb = File(WebDavCacheManager.localFilePath(dir, 'b.mp3'));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) && (!await fa.exists() || !await fb.exists())) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await fa.exists(), isTrue, reason: '第一集的写盘器不能被后一集顶掉');
    expect(await fb.exists(), isTrue);
    expect(await fa.length(), body.length);
    expect(await fb.length(), body.length);
  });

  test('跨窗口续写：pause 换窗后已写数据不丢，收满转正（>8MB 集的命门）', () async {
    final writer = WebDavCacheManager.streamWriter(
      config: config,
      bookPath: '/dav',
      bookName: '书',
      entry: entry(),
    )!;
    final half = body.length ~/ 2;
    // 第一窗：前半段。
    for (var off = 0; off < half; off += 65536) {
      writer.accept(off, body.sublist(off, math.min(off + 65536, half)));
    }
    await writer.pause();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // 第二窗：后半段（播放器窗口切换后 onChunk 继续送绝对偏移）。
    for (var off = half; off < body.length; off += 65536) {
      writer.accept(off, body.sublist(off, math.min(off + 65536, body.length)));
    }
    await writer.pause();

    // 收满 expected → 自动转正。旧 bug 在这里第二窗会删掉 part 重建、
    // 计数归零，文件永远凑不满、永不转正。
    final dir = await WebDavCacheManager.existingBookDir('/dav', scopeKey: WebDavApi(config).scopeKey);
    final file = File(WebDavCacheManager.localFilePath(dir!, 'a.mp3'));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) && !await file.exists()) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await file.exists(), isTrue, reason: '跨窗数据要续写而不是丢弃');
    expect(await file.length(), body.length);
    expect(await file.readAsBytes(), body);
    final files = await cacheFiles();
    expect(files.where((path) => path.endsWith('.streampart')), isEmpty);
  });
}
