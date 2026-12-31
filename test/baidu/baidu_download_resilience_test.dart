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

/// 下载队列健壮性回归（参考 Storii TrackTransfer / DownloadQueueProcessor）：
/// 非 206 续传自证从头重下、429/5xx 退避保留断点、传输中途断流按磁盘真实字节续传、
/// 取消不残留任务中间态。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer server;
  late Uint8List body;
  late List<Duration> backoffs;
  Completer<void>? releaseServer;

  BaiduEntry makeEntry({int fsId = 8801, String name = '01.mp3'}) => BaiduEntry(
        fsId: fsId,
        path: '/有声书/测试书/$name',
        name: name,
        isDirectory: false,
        size: body.length,
      );

  Directory bookCacheDir(String folder) => Directory(
        '${BaiduCacheManager.instance.baseDir!.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folder)}',
      );

  Future<File> finalFileOf(String folder, BaiduEntry entry) async {
    final dir = bookCacheDir(folder);
    return File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}');
  }

  void mockDlinkFor(int fsId, String path) {
    BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
          'errno': 0,
          'list': <Map<String, dynamic>>[
            <String, dynamic>{'fs_id': fsId, 'dlink': 'http://127.0.0.1:${server.port}$path'},
          ],
        };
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
    body = Uint8List.fromList(List<int>.generate(128 * 1024, (i) => (i * 17 + 5) & 0xFF));
    backoffs = <Duration>[];
    temp = await Directory.systemTemp.createTemp('baidu_dl_res_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');
    BaiduCacheManager.downloadDelayForTesting = (d) async {
      backoffs.add(d);
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    final release = releaseServer;
    releaseServer = null;
    if (release != null && !release.isCompleted) release.complete();
    BaiduCacheManager.downloadDelayForTesting = null;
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

  test('预置断点残片后服务器回 200 忽略 Range：旧残片作废从头重下，不拼接坏文件', () async {
    const folder = '/有声书/测试书';
    final entry = makeEntry();
    mockDlinkFor(entry.fsId, '/01.mp3');
    final dir = bookCacheDir(folder);
    await dir.create(recursive: true);
    final part = File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}.part');
    // 残片内容故意填成和服务器完全不同的垃圾字节：若错误 append 到 200 后面必坏。
    await part.writeAsBytes(Uint8List.fromList(List<int>.filled(4096, 0xEE)), flush: true);
    await File('${part.path}.meta').writeAsString('${entry.fsId}:${entry.size}', flush: true);

    final ranges = <String?>[];
    server.listen((request) async {
      ranges.add(request.headers.value('range'));
      request.response.statusCode = 200; // 故意忽略 Range
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.contentLength = body.length;
      request.response.add(body);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isTrue);
    expect(ranges.first, 'bytes=4096-', reason: '预检确实发现已有 4096 字节残片并请求续传');
    final target = await finalFileOf(folder, entry);
    expect(await target.exists(), isTrue);
    expect(await target.readAsBytes(), body, reason: '收到 200 必须从 0 覆盖，不能把垃圾残片拼在前面');
    expect(await part.exists(), isFalse, reason: '转正后 .part 不应残留');
  });

  test('HTTP 503 连续失败后按 500ms / 1s 退避重试成功，不死在单次抖动', () async {
    const folder = '/有声书/测试书';
    final entry = makeEntry(fsId: 8802, name: '02.mp3');
    mockDlinkFor(entry.fsId, '/02.mp3');
    var hits = 0;
    server.listen((request) async {
      hits++;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      if (hits <= 2) {
        request.response.statusCode = 503;
        request.response.write('busy');
      } else {
        request.response.statusCode = 200;
        request.response.contentLength = body.length;
        request.response.add(body);
      }
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isTrue);
    expect(hits, 3);
    expect(backoffs, <Duration>[const Duration(milliseconds: 500), const Duration(seconds: 1)]);
    final target = await finalFileOf(folder, entry);
    expect(await target.readAsBytes(), body);
  });

  test('正文传一半连接中断：按磁盘实际落盘字节 Range 续传，最终字节完全一致', () async {
    const folder = '/有声书/测试书';
    final entry = makeEntry(fsId: 8803, name: '03.mp3');
    mockDlinkFor(entry.fsId, '/03.mp3');
    final dir = bookCacheDir(folder);
    final part = File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}.part');

    var hits = 0;
    int? secondRangeStart;
    int? partLengthAtSecondRequest;
    server.listen((request) async {
      hits++;
      if (hits == 1) {
        // 裸 socket 写不完整正文后直接断开：制造确定性的传输中途断流。
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write('HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n');
        socket.add(body.sublist(0, 8192));
        await socket.flush();
        await socket.close();
        return;
      }
      final range = request.headers.value('range');
      secondRangeStart = int.tryParse(RegExp(r'bytes=(\d+)-').firstMatch(range ?? '')?.group(1) ?? '');
      partLengthAtSecondRequest = await part.length();
      final start = secondRangeStart ?? 0;
      final slice = body.sublist(start);
      request.response.statusCode = 206;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}');
      request.response.contentLength = slice.length;
      request.response.add(slice);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isTrue, reason: '单次断流应退避并从残片断点续传成功');
    expect(hits, 2);
    expect(backoffs, <Duration>[const Duration(milliseconds: 500)]);
    expect(partLengthAtSecondRequest, greaterThan(0));
    expect(secondRangeStart, partLengthAtSecondRequest,
        reason: '续传 Range 起点必须等于断流时磁盘真实落盘长度，防止跳字节');
    final target = await finalFileOf(folder, entry);
    expect(await target.readAsBytes(), body);
  });

  test('取消中的任务即使连接被强制关闭，失败原因归类为 cancelled 且不残留任务记录', () async {
    const folder = '/有声书/测试书';
    final entry = makeEntry(fsId: 8804, name: '04.mp3');
    mockDlinkFor(entry.fsId, '/04.mp3');
    final gate = Completer<void>();
    releaseServer = gate;
    final startedSending = Completer<void>();
    server.listen((request) async {
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.contentLength = body.length;
      request.response.add(body.sublist(0, 4096));
      await request.response.flush();
      if (!startedSending.isCompleted) startedSending.complete();
      await gate.future; // 挂起正文不关闭，直到测试结束强制收尾
      try {
        await request.response.close();
      } catch (_) {}
    });

    final future = BaiduCacheManager.instance.cacheOne(folder, entry);
    await startedSending.future.timeout(const Duration(seconds: 3));
    BaiduCacheManager.instance.cancelManualCacheOf(folder);
    await future.timeout(const Duration(seconds: 5));
    await BaiduCacheManager.instance.debugWaitIdle();

    expect(BaiduCacheManager.instance.lastFailure, BaiduCacheFailure.cancelled,
        reason: '用户取消时连接被关闭不能被误报成 network/unknown');
  });

  test('预置同尺寸完整 .part（上次下满后崩溃未改名）：零网络请求直接校验转正', () async {
    const folder = '/有声书/测试书';
    final entry = makeEntry(fsId: 8805, name: '05.mp3');
    var apiCalls = 0;
    BaiduPanApi.httpGetJson = (url) async {
      apiCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': <Map<String, dynamic>>[
          <String, dynamic>{'fs_id': entry.fsId, 'dlink': 'http://127.0.0.1:${server.port}/05.mp3'},
        ],
      };
    };
    final dir = bookCacheDir(folder);
    await dir.create(recursive: true);
    final part = File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}.part');
    await part.writeAsBytes(body, flush: true);
    await File('${part.path}.meta').writeAsString('${entry.fsId}:${entry.size}', flush: true);

    var serverHits = 0;
    server.listen((request) async {
      serverHits++;
      request.response.statusCode = 200;
      request.response.add(body);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isTrue);
    expect(serverHits, 0, reason: '完整残片直接转正，不重下整集');
    expect(apiCalls, 0, reason: '完整残片无需解析 dlink');
    final target = await finalFileOf(folder, entry);
    expect(await target.exists(), isTrue);
    expect(await target.readAsBytes(), body);
    expect(await part.exists(), isFalse);
    expect(await File('${part.path}.meta').exists(), isFalse);
  });

  test('预置同尺寸但内容损坏的完整 .part：md5 不符绝不转正并清掉坏残片', () async {
    const folder = '/有声书/测试书';
    final baseEntry = makeEntry(fsId: 8806, name: '06.mp3');
    final entry = BaiduEntry(
      fsId: baseEntry.fsId,
      path: baseEntry.path,
      name: baseEntry.name,
      isDirectory: false,
      size: baseEntry.size,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
    mockDlinkFor(entry.fsId, '/06.mp3');
    final dir = bookCacheDir(folder);
    await dir.create(recursive: true);
    final part = File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}.part');
    await part.writeAsBytes(List<int>.filled(body.length, 0x77), flush: true);
    await File('${part.path}.meta').writeAsString('${entry.fsId}:${entry.size}', flush: true);

    var serverHits = 0;
    server.listen((request) async {
      serverHits++;
      request.response.statusCode = 200;
      request.response.add(body);
      await request.response.close();
    });

    final ok = await BaiduCacheManager.instance.cacheOne(folder, entry);
    expect(ok, isFalse);
    expect(serverHits, 0, reason: '完整 .part 直接做本地 md5 校验，不应发起 HTTP 下载请求');
    final target = await finalFileOf(folder, entry);
    expect(await target.exists(), isFalse, reason: 'md5 不符的坏文件绝不能改名进缓存');
    expect(await part.exists(), isFalse, reason: '坏残片应被删除，下轮干净重下');
  });
}
