import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/main.dart' show player;
import 'package:just_audio/just_audio.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 启动续播：整本缓存在线时也必须直接播本地文件。
///
/// prepareResume 用缓存清单重建的条目不带 ETag/LM，_load 在线会判成 UNKNOWN
/// 并回退网络流；resumeLastOnLaunch 必须带上 preferLocalCache，否则「整本已
/// 缓存」的启动续播会悄悄走网络（NAS 关机时直接失败）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();
  JustAudioPlatform.instance = fake;

  const book = '/dav/启动续播';
  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': false,
      }),
      'webdav_last_playing': jsonEncode({'bookPath': book, 'bookName': '启动续播'}),
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavPlayback.resetNetworkWatcherForTesting();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_launch_').path;
    fake.reset();
  });

  tearDown(() {
    WebDavPlayback.resetNetworkWatcherForTesting();
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  test('整本缓存启动续播：在线也使用本地文件，不走网络流', () async {
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes([1, 2, 3, 4]);
    await File('${dir.path}${Platform.pathSeparator}02.mp3').writeAsBytes([5, 6, 7, 8]);
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': '启动续播',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 2,
      'expected': ['01.mp3', '02.mp3'],
      'files': {
        '01.mp3': {'size': 4, 'listed': 4, 'etag': '"e1"', 'lm': ''},
        '02.mp3': {'size': 4, 'listed': 4, 'etag': '"e2"', 'lm': ''},
      },
    }));

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await WebDavPlayback.resumeLastOnLaunch(autoPlay: false);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(fake.loadSourceMaps, isNotEmpty, reason: '启动续播应已装好队列');
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris, hasLength(2));
    expect(uris.every((uri) => uri.startsWith('file:')), isTrue,
        reason: '整本缓存续播必须直接用本地文件，不能因为在线就回退网络流');
  });

  test('启动续播期间用户已点了百度书：不拿上次的 WebDAV 队列把它顶掉', () async {
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes([1, 2, 3, 4]);
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': '启动续播',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 1,
      'expected': ['01.mp3'],
      'files': {
        '01.mp3': {'size': 4, 'listed': 4, 'etag': '"e1"', 'lm': ''},
      },
    }));
    WebDavNetwork.status.value = WebDavNetworkType.wifi;

    // 用户先点了百度书：播放器里已经有别的源。
    await player.setAudioSources(
      [
        AudioSource.uri(
          Uri.parse('https://example.com/baidu.mp3'),
          tag: const MediaItem(id: 'baidu_1', title: '百度书', album: '百度网盘'),
        ),
      ],
      initialIndex: 0,
    );
    final loadsBefore = fake.loadSourceMaps.length;

    await WebDavPlayback.resumeLastOnLaunch(autoPlay: false);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(fake.loadSourceMaps.length, loadsBefore, reason: '启动续播必须让位，不能再装一份队列');
    final tag = player.sequenceState.currentSource?.tag;
    final stillBaiduItem = tag is MediaItem && tag.id == 'baidu_1';
    expect(stillBaiduItem, isTrue, reason: '当前还应是用户点的百度书');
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

class _FakePlatform extends JustAudioPlatform {
  final List<Map<dynamic, dynamic>> loadSourceMaps = [];

  void reset() {
    loadSourceMaps.clear();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _FakePlayer(this, request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _FakePlayer extends AudioPlayerPlatform {
  _FakePlayer(this.platform, super.id);

  final _FakePlatform platform;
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
      bufferedPosition: const Duration(minutes: 20),
      icyMetadata: null,
      duration: const Duration(minutes: 20),
      currentIndex: request.initialIndex ?? 0,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
    return LoadResponse(duration: const Duration(minutes: 20));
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

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(SetShuffleOrderRequest request) async => SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse> setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async =>
      SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
