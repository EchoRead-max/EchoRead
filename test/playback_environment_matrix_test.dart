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
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart' show eventBus, player;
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

  void reset() => loadSourceMaps.clear();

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
    platform.loadSourceMaps.add(request.audioSourceMessage.toMap());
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
