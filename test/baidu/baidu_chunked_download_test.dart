import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 大文件多连接分块下载：区间切分数学、>=8MB 真分段并发、服务器忽略 Range 回退单流、
/// 单段断流段内续传与取消清理。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer server;
  late List<Duration> backoffs;
  Completer<void>? releaseServer;

  Directory bookCacheDir(String folder) => Directory(
    '${BaiduCacheManager.instance.baseDir!.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folder)}',
  );

  void mockDlinkFor(int fsId, String path) {
    BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
      'errno': 0,
      'list': <Map<String, dynamic>>[
        <String, dynamic>{
          'fs_id': fsId,
          'dlink': 'http://127.0.0.1:${server.port}$path',
        },
      ],
    };
  }

  Future<File> finalFileOf(String folder, BaiduEntry entry) async {
    final dir = bookCacheDir(folder);
    return File(
      '${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}',
    );
  }

  Future<int> segFileCount(String folder, BaiduEntry entry) async {
    final dir = bookCacheDir(folder);
    if (!await dir.exists()) return 0;
    final prefix = '${BaiduCacheManager.cacheFileName(entry)}.part.seg';
    var count = 0;
    await for (final e in dir.list()) {
      if (e is File &&
          e.path.split(Platform.pathSeparator).last.startsWith(prefix)) {
        count++;
      }
    }
    return count;
  }

  Uint8List makeBody(int length) {
    final b = Uint8List(length);
    for (var i = 0; i < length; i++) {
      b[i] = (i * 31 + (i >> 11)) & 0xFF;
    }
    return b;
  }

  ({int start, int end})? parseRange(String? header, int total) {
    final m = header == null
        ? null
        : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(header);
    if (m == null) return null;
    final a = int.parse(m.group(1)!);
    final b = int.parse(m.group(2)!);
    if (a < 0 || b < a || b >= total) return null;
    return (start: a, end: b);
  }

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    BaiduStore.resetForTesting();
    await BaiduStore.saveTokens(
      const BaiduTokens(
        accessToken: 'at.live',
        refreshToken: 'rt.live',
        expiresInSeconds: 30 * 24 * 3600,
        scope: 'basic,netdisk',
      ),
      issuedAt: DateTime.now(),
    );
    backoffs = <Duration>[];
    temp = await Directory.systemTemp.createTemp('baidu_chunked_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting(
      '${temp.path}${Platform.pathSeparator}cache',
    );
    BaiduCacheManager.downloadDelayForTesting = (d) async {
      backoffs.add(d);
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    final release = releaseServer;
    releaseServer = null;
    if (release != null && !release.isCompleted) release.complete();
    BaiduCacheManager.instance.resetForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    BaiduStore.resetForTesting();
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    await server.close(force: true);
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } catch (_) {}
  });

  test('chunkRangesFor 区间切分严格连续不重叠，覆盖 0..size-1', () {
    final r = BaiduCacheManager.chunkRangesFor(10, parts: 3);
    expect(r, <({int start, int end})>[
      (start: 0, end: 3),
      (start: 4, end: 6),
      (start: 7, end: 9),
    ]);
    expect(BaiduCacheManager.chunkRangesFor(2, parts: 3).length, 2);
    expect(BaiduCacheManager.chunkRangesFor(0), isEmpty);
    expect(BaiduCacheManager.chunkRangesFor(100), hasLength(3));
    expect(BaiduCacheManager.chunkRangesFor(100).last.end, 99);
  });

  test('>=8MB 默认阈值触发 3 段并发 Range 下载，合并后字节与 md5 完全一致', () async {
    const folder = '/有声书/分块书';
    final body = makeBody(8 * 1024 * 1024 + 4321);
    final entry = BaiduEntry(
      fsId: 9101,
      path: '$folder/01.mp3',
      name: '01.mp3',
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
    mockDlinkFor(entry.fsId, '/01.mp3');

    final ranges = <String?>[];
    var inFlight = 0;
    var maxInFlight = 0;
    server.listen((request) async {
      ranges.add(request.headers.value('range'));
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      final r = parseRange(request.headers.value('range'), body.length);
      try {
        if (r == null) {
          request.response.statusCode = 416;
        } else {
          final slice = body.sublist(r.start, r.end + 1);
          request.response.statusCode = 206;
          request.response.headers.contentType = ContentType('audio', 'mpeg');
          request.response.headers.set(
            'content-range',
            'bytes ${r.start}-${r.end}/${body.length}',
          );
          request.response.contentLength = slice.length;
          request.response.add(slice);
          await request.response.flush();
        }
      } catch (_) {
      } finally {
        inFlight--;
      }
      try {
        await request.response.close();
      } catch (_) {}
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(
      ok,
      isTrue,
      reason:
          'md5=${BaiduCacheManager.md5OfBytes(body)} failure=${BaiduCacheManager.instance.lastFailure}',
    );
    final expectedRanges = BaiduCacheManager.chunkRangesFor(body.length);
    for (final seg in expectedRanges) {
      expect(
        ranges,
        contains('bytes=${seg.start}-${seg.end}'),
        reason: '三段各自起点应被请求',
      );
    }
    expect(maxInFlight, greaterThanOrEqualTo(2), reason: '分段必须并发进行而非串行');
    final target = await finalFileOf(folder, entry);
    expect(await target.readAsBytes(), body);
    expect(await segFileCount(folder, entry), 0, reason: '合并成功后段临时文件必须清理');
    expect(
      BaiduCacheManager.instance.cachedFileFor(entry.fsId, entry.path),
      completion(isNotNull),
    );
  });

  test('大文件但服务器忽略 Range 回 200：清理段文件并回退单流完整落盘', () async {
    const folder = '/有声书/无Range书';
    final body = makeBody(8 * 1024 * 1024 + 77);
    final entry = BaiduEntry(
      fsId: 9102,
      path: '$folder/02.mp3',
      name: '02.mp3',
      isDirectory: false,
      size: body.length,
    );
    mockDlinkFor(entry.fsId, '/02.mp3');

    final ranges = <String?>[];
    server.listen((request) async {
      ranges.add(request.headers.value('range'));
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.contentLength = body.length;
      request.response.add(body);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isTrue, reason: '服务器不支持 206 时应回退单流成功');
    expect(
      ranges.length,
      greaterThanOrEqualTo(4),
      reason: '先尝试分段 206，发现 200 后回退单流 200',
    );
    expect(ranges.last, isNull, reason: '回退单流后从头整文件下载');
    expect(await (await finalFileOf(folder, entry)).readAsBytes(), body);
    expect(await segFileCount(folder, entry), 0);
  });

  test('某一段正文传一半断流：只重试该段并按段内断点 Range 续传', () async {
    const folder = '/有声书/断流书';
    final body = makeBody(9 * 1024 * 1024 + 13);
    final entry = BaiduEntry(
      fsId: 9103,
      path: '$folder/03.mp3',
      name: '03.mp3',
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
    mockDlinkFor(entry.fsId, '/03.mp3');
    final ranges = BaiduCacheManager.chunkRangesFor(body.length);
    final middle = ranges[1];
    var middleFirstCut = false;
    final requests = <String>[];

    server.listen((request) async {
      final rangeHeader = request.headers.value('range');
      requests.add(rangeHeader ?? '');
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader ?? '');
      final a = int.parse(m!.group(1)!);
      final b = int.parse(m.group(2)!);
      if (rangeHeader == 'bytes=${middle.start}-${middle.end}' &&
          !middleFirstCut) {
        middleFirstCut = true;
        final slice = body.sublist(middle.start, middle.start + 65536);
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 206 Partial Content\r\n'
          'Content-Type: audio/mpeg\r\n'
          'Content-Range: bytes ${middle.start}-${middle.end}/${body.length}\r\n'
          'Content-Length: ${slice.length + 100000}\r\n'
          'Connection: close\r\n\r\n',
        );
        socket.add(slice);
        await socket.flush();
        await socket.close();
        return;
      }
      final slice = body.sublist(a, b + 1);
      request.response.statusCode = 206;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.headers.set(
        'content-range',
        'bytes $a-$b/${body.length}',
      );
      request.response.contentLength = slice.length;
      request.response.add(slice);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(
      ok,
      isTrue,
      reason: 'failure=${BaiduCacheManager.instance.lastFailure}',
    );
    expect(middleFirstCut, isTrue);
    final resumeStart = middle.start + 65536;
    expect(
      requests.contains('bytes=$resumeStart-${middle.end}'),
      isTrue,
      reason: '断流段应从已落盘的段内偏移续传，实际请求=$requests',
    );
    expect(await (await finalFileOf(folder, entry)).readAsBytes(), body);
  });

  test('dlink 过期一次：三个分段同时收到 403 只算一次重新解析，应重解析后成功', () async {
    const folder = '/有声书/过期dlink书';
    final body = makeBody(8 * 1024 * 1024 + 511);
    final entry = BaiduEntry(
      fsId: 9105,
      path: '$folder/05.mp3',
      name: '05.mp3',
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
    // 过期窗口只覆盖「第一波」三个分段：服务端发满 3 次 403 后即视为已刷新。
    var dlinkExpired = true;
    var served403 = 0;
    BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
      'errno': 0,
      'list': <Map<String, dynamic>>[
        <String, dynamic>{
          'fs_id': entry.fsId,
          'dlink':
              'http://127.0.0.1:${server.port}/05.mp3?exp=${dlinkExpired ? 1 : 0}',
        },
      ],
    };

    server.listen((request) async {
      if (request.uri.queryParameters['exp'] == '1') {
        served403++;
        if (served403 >= 3) dlinkExpired = false;
        request.response.statusCode = 403;
        try {
          await request.response.close();
        } catch (_) {}
        return;
      }
      final m = RegExp(r'bytes=(\d+)-(\d+)')
          .firstMatch(request.headers.value('range') ?? '');
      final a = int.parse(m!.group(1)!);
      final b = int.parse(m.group(2)!);
      final slice = body.sublist(a, b + 1);
      request.response.statusCode = 206;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.headers.set(
        'content-range',
        'bytes $a-$b/${body.length}',
      );
      request.response.contentLength = slice.length;
      request.response.add(slice);
      try {
        await request.response.close();
      } catch (_) {}
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(
      ok,
      isTrue,
      reason:
          '一次 dlink 过期不应把重新解析预算打满：failure=${BaiduCacheManager.instance.lastFailure}',
    );
    expect(await (await finalFileOf(folder, entry)).readAsBytes(), body);
  });

  test('md5 校验不过：必须清掉分块残片，否则重试会拼同样的坏字节永远失败', () async {
    const folder = '/有声书/md5不符书';
    final good = makeBody(8 * 1024 * 1024 + 33);
    final entry = BaiduEntry(
      fsId: 9106,
      path: '$folder/06.mp3',
      name: '06.mp3',
      isDirectory: false,
      size: good.length,
      md5: BaiduCacheManager.md5OfBytes(good),
    );
    mockDlinkFor(entry.fsId, '/06.mp3');
    var corrupt = true;

    server.listen((request) async {
      final m = RegExp(r'bytes=(\d+)-(\d+)')
          .firstMatch(request.headers.value('range') ?? '');
      final a = int.parse(m!.group(1)!);
      final b = int.parse(m.group(2)!);
      var slice = good.sublist(a, b + 1);
      if (corrupt && slice.isNotEmpty) {
        // 每段首字节改坏：长度不变但整体 md5 不符。
        final bad = Uint8List.fromList(slice);
        bad[0] = (bad[0] + 7) & 0xFF;
        slice = bad;
      }
      request.response.statusCode = 206;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.headers.set(
        'content-range',
        'bytes $a-$b/${good.length}',
      );
      request.response.contentLength = slice.length;
      request.response.add(slice);
      try {
        await request.response.close();
      } catch (_) {}
    });

    final first = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(first, isFalse);
    expect(BaiduCacheManager.instance.lastFailure, BaiduCacheFailure.checksum);
    expect(
      await segFileCount(folder, entry),
      0,
      reason: '校验不过时坏字节的来源（分块段文件）必须一并作废，不能留给下次重试',
    );

    corrupt = false;
    final second = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(second, isTrue, reason: '校验失败清掉段残片后，重试应重新下载并成功');
    expect(await (await finalFileOf(folder, entry)).readAsBytes(), good);
  });

  test('分块下载中途取消：立即关闭所有分段连接，归类 cancelled 且不留下转正文件', () async {
    const folder = '/有声书/取消分块书';
    final body = makeBody(10 * 1024 * 1024);
    final entry = BaiduEntry(
      fsId: 9104,
      path: '$folder/04.mp3',
      name: '04.mp3',
      isDirectory: false,
      size: body.length,
    );
    mockDlinkFor(entry.fsId, '/04.mp3');
    final gate = Completer<void>();
    releaseServer = gate;
    final startedCount = <int>[0];

    server.listen((request) async {
      final m = RegExp(r'bytes=(\d+)-(\d+)')
          .firstMatch(request.headers.value('range') ?? '');
      final a = int.parse(m?.group(1) ?? '0');
      final b = int.parse(m?.group(2) ?? '${body.length - 1}');
      final slice = body.sublist(a, b + 1);
      request.response.statusCode = 206;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.headers.set(
        'content-range',
        'bytes $a-$b/${body.length}',
      );
      request.response.contentLength = slice.length;
      request.response.add(slice.sublist(0, 32768));
      await request.response.flush();
      startedCount[0]++;
      await gate.future;
      try {
        await request.response.close();
      } catch (_) {}
    });

    final future = BaiduCacheManager.instance.cacheOne(folder, entry);
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    while (startedCount[0] < 3 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    BaiduCacheManager.instance.cancelManualCacheOf(folder);
    final ok = await future.timeout(const Duration(seconds: 6));
    await BaiduCacheManager.instance.debugWaitIdle();
    if (!gate.isCompleted) gate.complete();

    expect(ok, isFalse);
    expect(BaiduCacheManager.instance.lastFailure, BaiduCacheFailure.cancelled);
    expect(await (await finalFileOf(folder, entry)).exists(), isFalse);
  });
}
