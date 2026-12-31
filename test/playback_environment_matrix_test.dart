import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// StreamAudioResponse 是 just_audio 的实验接口，与源文件同样豁免。
// ignore_for_file: experimental_member_use
import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart' show eventBus, player;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放环境矩阵（各环境一键复核）：
///
/// | 环境 | 期望 |
/// |---|---|
/// | WebDAV × 在线 Wi-Fi / Range 206 | 正确返回窗口字节与 offset |
/// | WebDAV × 公共 Wi-Fi 认证页 200 text/html | 拒绝播放并标记 unexpectedContent |
/// | WebDAV × 离线且整本已缓存 | 启动续播直接走 file: 本地源 |
/// | 百度 × 在线 Wi-Fi / dlink 206 | 正确返回窗口字节与 offset |
/// | 百度 × 离线且已缓存 | 直接读本地文件，不请求 dlink API |
/// | 百度 × 公共 Wi-Fi 认证页 200 text/html | 拒绝播放，不重试第二次 |
/// | 百度 × 授权被吊销 | 显式信号使 handleError 停下并提示重新授权 |
/// | 跨源切换 WebDAV ↔ 百度 | 两侧 lastPlaying 互斥 |
/// | 仅 Wi-Fi × 蜂窝/离线门控 | 自动门控拦截 |
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _MatrixFakePlatform();
  JustAudioPlatform.instance = fake;

  late Directory temp;
  late HttpServer server;
  final body = Uint8List.fromList(List<int>.generate(64 * 1024, (i) => (i * 7 + 3) & 0xFF));
  var serveHtml = false;
  var dlinkCalls = 0;

  WebDavConfig webdavConfig() => WebDavConfig(
        scheme: WebDavConfig.schemeHttp,
        host: '127.0.0.1',
        port: server.port,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: true,
      );

  WebDavEntry webdavEntry() => WebDavEntry(
        hrefPath: '/dav/book/a.mp3',
        name: 'a.mp3',
        isCollection: false,
        contentLength: body.length,
        etag: '"v1"',
      );

  setUp(() async {
    HttpOverrides.global = null;
    serveHtml = false;
    dlinkCalls = 0;
    WebDavStreamAudioSource.lastErrorType = null;
    WebDavStreamAudioSource.lastErrorKey = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    PlaybackIoGate.resetForTesting();
    WebDavEnergySaver.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    BaiduStore.resetForTesting();
    await BaiduStore.saveTokens(
      const BaiduTokens(
        accessToken: 'at.matrix',
        refreshToken: 'rt.matrix',
        expiresInSeconds: 30 * 24 * 3600,
        scope: 'basic,netdisk',
      ),
      issuedAt: DateTime.now(),
    );
    BaiduPlayback.resetForTesting();
    BaiduCacheManager.instance.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    temp = await Directory.systemTemp.createTemp('playback_matrix_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}baidu_cache');
    BaiduStreamAudioSource.clientFactory = http.Client.new;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    BaiduPanApi.httpGetJson = (url) async {
      dlinkCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {'fs_id': 7001, 'dlink': 'http://127.0.0.1:${server.port}/baidu.mp3'},
        ],
      };
    };
    server.listen((request) async {
      final response = request.response;
      if (serveHtml) {
        response.statusCode = 200;
        response.headers.contentType = ContentType.html;
        response.write('<html>wifi portal</html>');
        await response.close();
        return;
      }
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final end = match?.group(2) == null || match!.group(2)!.isEmpty
          ? body.length - 1
          : int.parse(match.group(2)!).clamp(0, body.length - 1);
      response.statusCode = 206;
      response.headers.set('etag', '"v1"');
      response.headers.set('content-range', 'bytes $start-$end/${body.length}');
      response.headers.contentType = ContentType('audio', 'mpeg');
      response.contentLength = end - start + 1;
      response.add(body.sublist(start, end + 1));
      await response.close();
    });
    await player.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/blank.mp3'))]);
    fake.reset();
  });

  tearDown(() async {
    WebDavEnergySaver.resetForTesting();
    BaiduPlayback.resetForTesting();
    BaiduCacheManager.instance.resetForTesting();
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    WebDavPlayback.resetNetworkWatcherForTesting();
    await WebDavCacheManager.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await server.close(force: true);
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<Uint8List> readAll(Stream<List<int>> stream) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      out.add(chunk);
    }
    return out.takeBytes();
  }

  test('WebDAV × 在线 Wi-Fi：206 Range 流式播放字节与窗口一致', () async {
    final source = WebDavStreamAudioSource(config: webdavConfig(), entry: webdavEntry());
    final resp = await source.request(1000, 5000);
    expect(resp.offset, 1000);
    expect(resp.contentLength, 4000);
    expect(await readAll(resp.stream), body.sublist(1000, 5000));
  });

  test('WebDAV × 公共 Wi-Fi 认证页：拒绝 200 text/html', () async {
    serveHtml = true;
    final source = WebDavStreamAudioSource(config: webdavConfig(), entry: webdavEntry());
    await expectLater(source.request(0, 1024), throwsA(isA<WebDavSourceException>()));
    expect(WebDavStreamAudioSource.lastErrorType, WebDavSourceExceptionType.unexpectedContent);
  });

  test('WebDAV × 离线且整本已缓存：启动续播直接使用本地文件', () async {
    WebDavCacheManager.cacheRootOverride =
        '${temp.path}${Platform.pathSeparator}webdav_cache';
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}${WebDavApi(webdavConfig()).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName('/dav/book')}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes([1, 2, 3, 4]);
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': '/dav/book',
      'bookName': 'book',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 1,
      'expected': ['01.mp3'],
      'files': {
        '01.mp3': {'size': 4, 'listed': 4, 'etag': '"v1"', 'lm': ''},
      },
    }));
    SPUtils.prefs!.setString('webdav_config', jsonEncode(webdavConfig().toJson()));
    SPUtils.prefs!.setString('webdav_last_playing', jsonEncode({'bookPath': '/dav/book', 'bookName': 'book'}));
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    await player.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/blank.mp3'))]);
    fake.reset();

    await WebDavPlayback.resumeLastOnLaunch(autoPlay: false);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final uris = _urisIn(fake.loadSourceMaps.isEmpty ? null : fake.loadSourceMaps.last);
    expect(uris, isNotEmpty);
    expect(uris.every((u) => u.startsWith('file:')), isTrue);
  });

  test('百度 × 在线 Wi-Fi：dlink 206 Range 流式播放字节与窗口一致', () async {
    final source = BaiduStreamAudioSource(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', size: body.length);
    final resp = await source.request(2048, 6144);
    expect(resp.offset, 2048);
    expect(resp.contentLength, 4096);
    expect(await readAll(resp.stream), body.sublist(2048, 6144));
  });

  test('百度 × 离线且已缓存：读本地文件，不请求 dlink API', () async {
    final entry = BaiduEntry(
      fsId: 7001,
      path: '/f/a.mp3',
      name: 'a.mp3',
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
    expect(await BaiduCacheManager.instance.cacheOne('/f', entry), isTrue);
    dlinkCalls = 0;
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final source = BaiduStreamAudioSource(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', size: body.length);
    final resp = await source.request(512, 1536);
    expect(resp.contentLength, 1024);
    expect(await readAll(resp.stream), body.sublist(512, 1536));
    expect(dlinkCalls, 0, reason: '本地已缓存时不应请求 dlink');
  });

  test('百度 × 公共 Wi-Fi 认证页：拒绝 text/html 且不做无谓重试', () async {
    serveHtml = true;
    final source = BaiduStreamAudioSource(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', size: body.length);
    await expectLater(source.request(0, 1024), throwsA(isA<Object>()));
    expect(dlinkCalls, 1, reason: 'HTML 认证页重试也不会变好');
  });

  test('百度 × 授权被吊销：显式信号让 handleError 停下并提示重新授权', () async {
    final entries = [
      BaiduEntry(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', isDirectory: false, size: body.length),
    ];
    await player.setAudioSources([
      BaiduStreamAudioSource(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', size: body.length),
    ]);
    BaiduPlayback.rememberQueue('/f', entries);
    final errors = <PlayErrorEvent>[];
    final sub = eventBus.on<PlayErrorEvent>().listen(errors.add);
    addTearDown(sub.cancel);
    BaiduStore.noteAuthRequired();
    expect(BaiduPlayback.handleError(PlayerException(-1, 'native error text', 0)), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(1));
    expect(errors.single.message, 'webdav.baidu_need_reauth');
  });

  test('百度 × 重新授权成功后自动恢复被授权失效打断的队列', () async {
    final entries = [
      BaiduEntry(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', isDirectory: false, size: body.length),
    ];
    await player.setAudioSources([
      BaiduStreamAudioSource(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', size: body.length),
    ]);
    BaiduPlayback.rememberQueue('/f', entries);
    fake.reset();
    BaiduStore.noteAuthRequired();
    expect(BaiduPlayback.handleError(PlayerException(-1, 'native error text', 0)), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(fake.loadSourceMaps, isEmpty, reason: '授权失效时只停下，不做无谓重试');

    BaiduPlayback.onReauthorized();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fake.loadSourceMaps, isNotEmpty, reason: '重新授权成功应重装队列续播，不必用户手动点播放');
  });

  test('跨源切换：WebDAV 与百度的 lastPlaying 互斥', () async {
    BaiduPlayback.saveLastPlaying(
      folderPath: '/f',
      entries: [
        BaiduEntry(fsId: 7001, path: '/f/a.mp3', name: 'a.mp3', isDirectory: false, size: 10),
      ],
      index: 0,
    );
    expect(BaiduPlayback.hasLastPlaying, isTrue);
    expect(SPUtils.prefs!.getString('webdav_last_playing'), isNull);

    WebDavStore.saveLastPlaying(bookPath: '/dav/book', bookName: 'book');
    expect(BaiduPlayback.hasLastPlaying, isFalse);
  });

  test('仅 Wi-Fi × 蜂窝/离线门控：自动缓存门控拦截', () async {
    expect(WebDavNetwork.allowsAutoDownload(), isTrue);
    WebDavPrefs.setWifiOnly(true);
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    expect(WebDavNetwork.allowsAutoDownload(), isTrue);
  });

  // -------------------------------------------------- 第七轮：书架 / 百度 端到端环境矩阵

  Future<void> seedWebDavBook(String book, Map<String, List<int>> files,
      {String etag = '"v1"', int? total}) async {
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}webdav_cache';
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}${WebDavApi(webdavConfig()).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    final meta = <String, dynamic>{};
    for (final entry in files.entries) {
      await File('${dir.path}${Platform.pathSeparator}${entry.key}').writeAsBytes(entry.value);
      meta[entry.key] = {'size': entry.value.length, 'listed': entry.value.length, 'etag': etag, 'lm': ''};
    }
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': book.split('/').last,
      'updatedAt': DateTime.now().toIso8601String(),
      'total': total ?? files.length,
      'expected': files.keys.toList(),
      'files': meta,
    }));
  }

  BaiduEntry baiduEntry(int fsId, String name) => BaiduEntry(
        fsId: fsId,
        path: '/f/$name',
        name: name,
        isDirectory: false,
        size: body.length,
      );

  test('书架 × 在线 Wi-Fi + 整本缓存：直接播本地文件，不再走网络流', () async {
    const book = '/dav/book';
    await seedWebDavBook(book, {'a.mp3': body});
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    final result = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'book',
      audioFiles: [entry],
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris, isNotEmpty);
    expect(uris.every((u) => u.startsWith('file:')), isTrue,
        reason: '版本一致的整本缓存：应直接走本地文件，不再发网络流');
  });

  test('书架 × 离线 + 整本缓存：照常起播，走本地文件', () async {
    const book = '/dav/book';
    await seedWebDavBook(book, {'a.mp3': body});
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    final result = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'book',
      audioFiles: [entry],
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    expect(_urisIn(fake.loadSourceMaps.last).every((u) => u.startsWith('file:')), isTrue,
        reason: '离线时整本已缓存的书必须能照常播本地文件');
  });

  test('书架 × 离线 + 无缓存：明确失败不挂起；回网后重新点播成功', () async {
    const book = '/dav/book2';
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    fake.failRemoteLoads = true;
    final offline = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'book2',
      audioFiles: [entry],
      autoPlay: true,
    ).timeout(const Duration(seconds: 15));
    expect(offline, WebDavPlayResult.failed, reason: '离线且没有缓存：应明确失败，不能挂住');
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    fake.failRemoteLoads = false;
    final online = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'book2',
      audioFiles: [entry],
      autoPlay: true,
    );
    expect(online, WebDavPlayResult.ok, reason: '回网后重新点播应恢复正常');
    expect(WebDavPlayback.nowPlaying()?.bookPath, book);
  });

  test('书架 × 蜂窝 + 仅 Wi-Fi 开：未缓存书仍能流式起播，自动缓存让路', () async {
    const book = '/dav/cell';
    WebDavPrefs.setWifiOnly(true);
    WebDavPrefs.setAutoCache(true);
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    final result = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'cell',
      audioFiles: [entry],
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    expect(_urisIn(fake.loadSourceMaps.last).any((u) => u.startsWith('http')), isTrue,
        reason: '用户手点的流式播放不受「仅 Wi-Fi」门控限制');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final summary = await WebDavCacheManager.cacheSummaryOf(book, scopeKey: WebDavApi(webdavConfig()).scopeKey);
    expect(summary?.cached ?? 0, 0, reason: '仅 Wi-Fi 下的蜂窝网络：自动缓存不能偷跑');
  });

  test('书架 × 低电量模式：播放照常，自动缓存让路', () async {
    const book = '/dav/lowpow';
    WebDavPrefs.setAutoCache(true);
    WebDavEnergySaver.overrideForTesting = () => true;
    WebDavEnergySaver.ensureFresh();
    expect(WebDavEnergySaver.blocking, isTrue);
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    final result = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'lowpow',
      audioFiles: [entry],
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok, reason: '低电量模式只让后台自动缓存让路，用户点播必须照常');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final summary = await WebDavCacheManager.cacheSummaryOf(book, scopeKey: WebDavApi(webdavConfig()).scopeKey);
    expect(summary?.cached ?? 0, 0, reason: '低电量模式下自动缓存不能偷跑');
  });

  test('书架 × 在线 Wi-Fi + 整本缓存：恢复备份后重载正在播的书走本地文件，不回退网络流', () async {
    const book = '/dav/book';
    await seedWebDavBook(book, {'a.mp3': body});
    final entry = WebDavEntry.under(book, 'a.mp3', size: body.length, etag: '"v1"');
    final first = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'book',
      audioFiles: [entry],
      autoPlay: false,
    );
    expect(first, WebDavPlayResult.ok);
    fake.reset();
    // 恢复备份后重载：内部走 prepareResume（缓存兜底清单，无 ETag）→ play。
    await WebDavPlayback.onProgressRestored();
    expect(fake.loadSourceMaps, isNotEmpty, reason: '恢复后应重载正在播的书');
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris, isNotEmpty);
    expect(uris.every((u) => u.startsWith('file:')), isTrue,
        reason: '缓存兜底重建的清单没有 ETag：在线也不能回退网络流（否则整本缓存白下）');
  });

  test('书架 × 离线 + 部分缓存（离线兜底清单）：part 子集照常播本地文件', () async {
    const book = '/dav/part';
    // 整本 2 集，只缓存了第 1 集：离线时是「缓存子集」。
    await seedWebDavBook(book, {'a.mp3': body}, total: 2);
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final prepared = await WebDavPlayback.prepareResume(webdavConfig(), book);
    expect(prepared.usedCache, isTrue);
    expect(prepared.partial, isTrue, reason: '离线只缓存了一部分：必须标成部分清单');
    final result = await WebDavPlayback.play(
      config: webdavConfig(),
      bookPath: book,
      bookName: 'part',
      audioFiles: prepared.files,
      resume: true,
      partialList: prepared.partial,
      preferLocalCache: prepared.usedCache,
    );
    expect(result, WebDavPlayResult.ok);
    expect(_urisIn(fake.loadSourceMaps.last).every((u) => u.startsWith('file:')), isTrue);
  });

  test('百度 × 在线 Wi-Fi + 未缓存：正常装队列并起播（dlink 流）', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entries = [baiduEntry(7001, 'a.mp3')];
    final ok = await BaiduPlayback.playQueue(folderPath: '/f', audio: entries, index: 0);
    expect(ok, isTrue);
    expect(player.sequenceState.currentSource, isA<BaiduStreamAudioSource>());
    expect(BaiduPlayback.isCurrentSource, isTrue);
  });

  test('百度 × 蜂窝 + 仅 Wi-Fi 开：dlink 流式播放照常，自动缓存让路', () async {
    WebDavPrefs.setWifiOnly(true);
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);
    final entries = [baiduEntry(7001, 'a.mp3')];
    final ok = await BaiduPlayback.playQueue(folderPath: '/f', audio: entries, index: 0);
    expect(ok, isTrue, reason: '「仅 Wi-Fi」只拦自动缓存，用户手点的播放不能被拦');
    expect(player.sequenceState.currentSource, isA<BaiduStreamAudioSource>());
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await BaiduCacheManager.instance.cachedRecordsFor('/f'), isEmpty,
        reason: '仅 Wi-Fi 下的蜂窝网络：百度自动预取不能偷跑');
  });

  test('百度 × 低电量模式：播放照常，自动缓存让路', () async {
    WebDavEnergySaver.overrideForTesting = () => true;
    WebDavEnergySaver.ensureFresh();
    expect(WebDavEnergySaver.blocking, isTrue);
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final entries = [baiduEntry(7002, 'b.mp3')];
    final ok = await BaiduPlayback.playQueue(folderPath: '/f', audio: entries, index: 0);
    expect(ok, isTrue, reason: '低电量模式只让后台自动缓存让路，用户点播必须照常');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(await BaiduCacheManager.instance.cachedRecordsFor('/f'), isEmpty);
  });
}

List<String> _urisIn(Object? node) {
  final result = <String>[];
  void visit(Object? value) {
    if (value is Map) {
      final uri = value['uri'];
      if (uri is String) result.add(uri);
      for (final child in value.values) {
        visit(child);
      }
    } else if (value is List) {
      for (final child in value) {
        visit(child);
      }
    }
  }

  visit(node);
  return result;
}

class _MatrixFakePlatform extends JustAudioPlatform {
  final List<Map<dynamic, dynamic>> loadSourceMaps = [];

  /// 模拟「远程流打不开」（弱网/断网/认证页）：只让 http/https 源装载失败，
  /// 本地 file 源照常成功——和真机上的失败面一致。
  bool failRemoteLoads = false;
  int remoteFailures = 0;

  void reset() {
    loadSourceMaps.clear();
    failRemoteLoads = false;
    remoteFailures = 0;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async => _MatrixFakePlayer(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _MatrixFakePlayer extends AudioPlayerPlatform {
  _MatrixFakePlayer(this.platform, super.id);
  final _MatrixFakePlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final sourceMap = request.audioSourceMessage.toMap();
    platform.loadSourceMaps.add(sourceMap);
    if (platform.failRemoteLoads && _urisIn(sourceMap).any((u) => u.startsWith('http'))) {
      platform.remoteFailures++;
      throw PlatformException(code: 'remote_load_failed', message: 'fake remote load failure');
    }
    _events.add(PlaybackEventMessage(
      processingState: ProcessingStateMessage.ready,
      updatePosition: Duration.zero,
      updateTime: DateTime.now(),
      bufferedPosition: Duration.zero,
      icyMetadata: null,
      duration: const Duration(minutes: 10),
      currentIndex: request.initialIndex ?? 0,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
    return LoadResponse(duration: const Duration(minutes: 10));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();
  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();
  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();
  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async => SetVolumeResponse();
  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async => SetSpeedResponse();
  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async => SetPitchResponse();
  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async => SetSkipSilenceResponse();
  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async => SetLoopModeResponse();
  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async => SetShuffleModeResponse();
}
