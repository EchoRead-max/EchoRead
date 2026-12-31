import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

// StreamAudioResponse 是 just_audio 的实验接口，与源文件同样豁免。
// ignore_for_file: experimental_member_use
import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_http.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 多网络可靠性回归（百度侧）：
/// * sendWithRedirects 多跳总耗时上限（不再 30s×6 无限叠加）
/// * 离线且无缓存时点播早停（不双打 _resolveDlink / API）
/// * 200 text/html（公共 Wi-Fi 认证页）播放与缓存双双拒绝
/// * 自动预取下载途中断网/切网立即停流保留残片，回 Wi-Fi 自动续传
/// * 同一集 3 路并发缓存只开一个写盘任务，不双写坏 .part
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer server;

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
    temp = await Directory.systemTemp.createTemp('baidu_net_rel_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');
    BaiduStreamAudioSource.clientFactory = http.Client.new;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    BaiduCacheManager.instance.resetForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 120));
    BaiduStreamAudioSource.clientFactory = http.Client.new;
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

  Future<void> waitUntil(bool Function() condition, {Duration timeout = const Duration(seconds: 8)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('waitUntil timed out');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<File> onlyFinalFile() async {
    final cacheDir = Directory('${temp.path}${Platform.pathSeparator}cache');
    final files = <File>[];
    if (await cacheDir.exists()) {
      await for (final e in cacheDir.list(recursive: true)) {
        if (e is File && e.path.endsWith('.mp3') && !e.path.contains('.part')) files.add(e);
      }
    }
    expect(files.length, 1, reason: '应恰好有一个转正音频文件');
    return files.single;
  }

  BaiduEntry makeEntry(int fsId, int size, {String folder = '/f'}) => BaiduEntry(
        fsId: fsId,
        path: '$folder/f$fsId.mp3',
        name: 'f$fsId.mp3',
        isDirectory: false,
        size: size,
      );

  void mockDlink(int fsId, String path) {
    BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
          'errno': 0,
          'list': [
            {
              'fs_id': fsId,
              'dlink': 'http://127.0.0.1:${server.port}$path',
            },
          ],
        };
  }

  test('sendWithRedirects 多跳慢响应受总耗时上限约束', () async {
    server.listen((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      request.response.statusCode = 302;
      request.response.headers.set('location', 'http://127.0.0.1:${server.port}${request.uri.path}2');
      await request.response.close();
    });
    final client = http.Client();
    addTearDown(client.close);
    final sw = Stopwatch()..start();
    await expectLater(
      BaiduHttp.sendWithRedirects(
        client,
        Uri.parse('http://127.0.0.1:${server.port}/0'),
        timeout: const Duration(seconds: 5),
        totalTimeout: const Duration(milliseconds: 230),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(sw.elapsedMilliseconds, lessThan(1500), reason: '总耗时上限应在 ~230ms 熔断，而非每跳各等 5s');
  });

  test('离线且无本地缓存时点播立即失败，不请求 dlink API', () async {
    var apiCalls = 0;
    BaiduPanApi.httpGetJson = (url) async {
      apiCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {'fs_id': 42, 'dlink': 'http://127.0.0.1:${server.port}/f42.mp3'},
        ],
      };
    };
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final source = BaiduStreamAudioSource(fsId: 42, path: '/f/f42.mp3', name: 'f42.mp3', size: 4096);
    await expectLater(source.request(0, 100), throwsA(isA<BaiduApiError>()));
    expect(apiCalls, 0, reason: '离线时应在 _resolveDlink 之前就早停');
  });

  test('百度播放拒绝 200 text/html 认证页且不做无谓第二次重试', () async {
    mockDlink(43, '/html.mp3');
    var requestsOnServer = 0;
    server.listen((request) async {
      requestsOnServer++;
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.html;
      request.response.write('<html><body>portal login</body></html>');
      await request.response.close();
    });
    final source = BaiduStreamAudioSource(fsId: 43, path: '/f/html.mp3', name: 'html.mp3', size: 4096);
    await expectLater(source.request(0, 100), throwsA(anything));
    expect(requestsOnServer, 1, reason: 'HTML 登录页属于确定性非音频，不应重打第二次');
  });

  test('自动预取下载途中断网立即停流保留残片，回 Wi-Fi 自动续传完整文件', () async {
    final body = Uint8List.fromList(List<int>.generate(1024 * 1024, (i) => (i * 13) & 0xFF));
    var requests = 0;
    var bytesSent = 0;
    final requestedStarts = <int>[];
    server.listen((request) async {
      requests++;
      final range = request.headers.value('range');
      final start = range == null ? 0 : int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      requestedStarts.add(start);
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      if (start > 0) {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}');
      }
      final chunkSize = 32 * 1024;
      for (var pos = start; pos < body.length; pos += chunkSize) {
        final end = (pos + chunkSize < body.length) ? pos + chunkSize : body.length;
        try {
          request.response.add(body.sublist(pos, end));
          await request.response.flush();
          bytesSent += end - pos;
          await Future<void>.delayed(const Duration(milliseconds: 12));
        } catch (_) {
          break; // 客户端中途断开后写端报错属正常
        }
      }
      try {
        await request.response.close();
      } catch (_) {}
    });
    final entry = makeEntry(1001, body.length, folder: '/book');
    final current = makeEntry(1000, body.length, folder: '/book');
    mockDlink(1001, '/01.mp3');

    // 自动预取只下后续集：当前集 + 下一集，真正下载的是 entry。
    BaiduCacheManager.instance.setPlaylist(folderPath: '/book', entries: [current, entry], startIndex: 0);
    await waitUntil(() => bytesSent >= 2 * 32 * 1024 && bytesSent < body.length);
    WebDavNetwork.status.value = WebDavNetworkType.offline;

    // 断网后自动任务应很快停流（残片存在、未转正），而不是把 1MB 全下完。
    await waitUntil(() {
      final dir = Directory('${temp.path}${Platform.pathSeparator}cache');
      return dir.existsSync() &&
          dir.listSync(recursive: true).whereType<File>().any((f) => f.path.endsWith('.part'));
    });
    final afterStopBytes = bytesSent;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(bytesSent, lessThan(body.length), reason: '断网后不能继续把整集下完');

    // 记录回网前磁盘上残片的真实字节数：续传请求的 Range 起点必须与它严格一致。
    final cacheDir = Directory('${temp.path}${Platform.pathSeparator}cache');
    final partBeforeResume = cacheDir
        .listSync(recursive: true)
        .whereType<File>()
        .firstWhere((f) => f.path.endsWith('.part'))
        .lengthSync();

    // 恢复 Wi-Fi：自动续传并从残片断点往后拉（残片为 0 字节时从头等价拉取）。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() {
      return cacheDir.listSync(recursive: true).whereType<File>().any((f) => f.path.endsWith('.mp3'));
    }, timeout: const Duration(seconds: 10));
    final file = await onlyFinalFile();
    expect(file.lengthSync(), body.length);
    expect(file.readAsBytesSync(), body);
    expect(requestedStarts.last, partBeforeResume,
        reason: '续传请求起点($requestedStarts)必须等于磁盘残片长度 $partBeforeResume');
    expect(requests, greaterThanOrEqualTo(2));
    expect(afterStopBytes, greaterThan(0));
  });

  test('3 路并发缓存同一集不双写 .part，结果完整一致', () async {
    final body = Uint8List.fromList(List<int>.generate(256 * 1024, (i) => (i * 7 + 3) & 0xFF));
    var hits = 0;
    server.listen((request) async {
      hits++;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.contentLength = body.length;
      request.response.add(body);
      await request.response.close();
    });
    final entry = makeEntry(1002, body.length, folder: '/book');
    mockDlink(1002, '/02.mp3');

    final results = await Future.wait([
      BaiduCacheManager.instance.cacheOne('/book', entry),
      BaiduCacheManager.instance.cacheOne('/book', entry),
      BaiduCacheManager.instance.cacheOne('/book', entry),
    ]);
    expect(results, everyElement(isTrue));
    final file = await onlyFinalFile();
    expect(file.lengthSync(), body.length);
    expect(hits, 1, reason: '3 个并发调用应共享同一次在途下载');
  });

  test('百度缓存遇 416 自动删残片从头重下；拒绝 text/html 缓存', () async {
    final body = Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xFF));
    var force416Once = true;
    server.listen((request) async {
      final name = request.uri.path.substring(1);
      if (name == 'html.mp3') {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.html;
        request.response.contentLength = body.length;
        request.response.add(body);
        await request.response.close();
        return;
      }
      if (force416Once && request.headers.value('range') != null) {
        force416Once = false;
        request.response.statusCode = 416;
        await request.response.close();
        return;
      }
      final range = request.headers.value('range');
      final start = range == null ? 0 : int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.statusCode = start > 0 ? 206 : 200;
      if (start > 0) request.response.headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}');
      request.response.contentLength = body.length - start;
      request.response.add(body.sublist(start));
      await request.response.close();
    });

    final htmlEntry = makeEntry(1003, body.length, folder: '/book');
    mockDlink(1003, '/html.mp3');
    expect(await BaiduCacheManager.instance.cacheOne('/book', htmlEntry), isFalse);
    final afterHtml = Directory('${temp.path}${Platform.pathSeparator}cache');
    if (afterHtml.existsSync()) {
      expect(afterHtml.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.mp3')), isEmpty);
    }

    // 预置合法身份的 .part 让下载从 offset>0 发起 Range，触发服务端 416 后清残片重下。
    final goodEntry = makeEntry(1004, body.length, folder: '/book');
    final targetDir = Directory(
      '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/book')}',
    );
    await targetDir.create(recursive: true);
    final partFile = File('${targetDir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(goodEntry)}.part');
    await partFile.writeAsBytes(body.sublist(0, 1024), flush: true);
    await File('${partFile.path}.meta').writeAsString('${goodEntry.fsId}:${goodEntry.size}', flush: true);
    mockDlink(1004, '/ok.mp3');
    force416Once = true;

    expect(await BaiduCacheManager.instance.cacheOne('/book', goodEntry), isTrue);
    final done = await onlyFinalFile();
    expect(done.readAsBytesSync(), body);
  });

  test('safeRedirect 跨主机剥离令牌 query，同主机保留', () {
    final current = Uri.parse('https://dlink.baidu.com/file?access_token=secret&sign=abc');
    final crossHost = current.resolve('https://cdn.bcebos.com/audio?x=1&access_token=secret');
    final cleaned = BaiduHttp.safeRedirect(current, crossHost);
    expect(cleaned.host, 'cdn.bcebos.com');
    expect(cleaned.queryParameters['x'], '1');
    expect(cleaned.queryParameters.containsKey('access_token'), isFalse);

    final tokenEndpoint = Uri.parse('https://openapi.baidu.com/oauth/2.0/token?client_secret=topsecret&grant_type=refresh_token');
    final tokenRedirect = tokenEndpoint.resolve('https://openapi.baidu.com/oauth/2.0/token?client_secret=topsecret&grant_type=refresh_token');
    expect(BaiduHttp.safeRedirect(tokenEndpoint, tokenRedirect).queryParameters['client_secret'], 'topsecret');

    final oauthRedirect = tokenEndpoint.resolve('https://third.example.com/cb?client_secret=topsecret&refresh_token=rt');
    final oauthCleaned = BaiduHttp.safeRedirect(tokenEndpoint, oauthRedirect);
    expect(oauthCleaned.queryParameters.containsKey('client_secret'), isFalse);
    expect(oauthCleaned.queryParameters.containsKey('refresh_token'), isFalse);
  });
}
