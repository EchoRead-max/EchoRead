import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 睡眠定时「本章结束」遇到内嵌章节（整本书一个 M4B / MP3）：
/// 跨章不会切集，要靠每秒看一眼播放位置；停在章节边界上，第二天从下一章开头听。
///
/// 章节目录用真实样本（track.m4b）：0~3.25 秒第一章，3.25~7 秒第二章，7~9 秒第三章。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();
  JustAudioPlatform.instance = fake;

  final config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );
  final scope = WebDavApi(config).scopeKey;
  const book = '/dav/整本一个文件';
  const file = '雪中.m4b';
  final entry = WebDavEntry.under(book, file, size: 20670);
  late Directory temp;

  Future<void> settle([int milliseconds = 120]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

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
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await WebDavCacheManager.resetForTesting();
    temp = Directory.systemTemp.createTempSync('wdav_sleep_embedded_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    WebDavChapters.resetForTesting();
    final bytes = File('test/fixtures/chapters/track.m4b').readAsBytesSync();
    WebDavChapters.readerOverrideForTesting = (_, _) => MemoryAudioByteReader(bytes);
    fake.reset();
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
  });

  tearDown(() async {
    WebDavSleepTimer.cancel();
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  /// 整本书就是一个文件；[readChapters] 决定章节目录是不是已经在缓存里
  /// （进过详情页就有；启动后直接续播的那种还没有）。
  Future<void> playBook({bool readChapters = true}) async {
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '雪中',
      audioFiles: [entry],
    );
    expect(result, WebDavPlayResult.ok);
    if (readChapters) {
      await WebDavChapters.loadFile(config: config, bookPath: book, entry: entry);
    }
    await settle(200);
  }

  test('播到武装时那一章的终点就停，停止点记在章节边界上', () async {
    await playBook();
    // 跳到第二章快结束的地方（离章末 1 秒）。
    await player.seek(const Duration(seconds: 6));
    await settle(150);
    expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), hasLength(3));

    WebDavSleepTimer.armChapterEnd();
    await settle(150);
    expect(fake.pauseCalls, 0, reason: '武装本身不暂停');
    await settle(3500);

    expect(fake.pauseCalls, 1, reason: '跨过第二章的终点（切集事件根本不会有）要停');
    final stop = WebDavStore.loadSleepStop();
    expect(stop, isNotNull);
    expect(stop!.stopFilePath, file);
    expect(stop.stopPosition, closeTo(7.0, 0.001), reason: '停在 3.25~7 秒这一章的边界上');
    expect(stop.mode, 'chapter');
    expect(stop.scopeKey, scope);
    expect(WebDavSleepTimer.isActive, isFalse);
  });

  test('武装后手动拖回别的章：以拖过去之后那一章的终点为准', () async {
    await playBook();
    await player.seek(const Duration(seconds: 6));
    await settle(150);
    WebDavSleepTimer.armChapterEnd();
    await settle(200);
    // 用户拖回第一章（0~3.25 秒）重听。
    await player.seek(const Duration(seconds: 1));
    await settle(5000);

    expect(fake.pauseCalls, 1);
    final stop = WebDavStore.loadSleepStop();
    expect(stop!.stopPosition, closeTo(3.25, 0.001), reason: '停在第一章的边界上，不是原来那一章的');
  });

  test('章节目录还没读到（启动后直接续播）：后台读，读到后下一秒就用上', () async {
    await playBook(readChapters: false);
    await player.seek(const Duration(seconds: 6));
    await settle(150);
    WebDavSleepTimer.armChapterEnd();
    await settle(5000);

    expect(fake.pauseCalls, 1);
    final stop = WebDavStore.loadSleepStop();
    // 读到目录时已经播进第三章（7~9 秒）：以第三章的终点为准。
    expect(stop!.stopPosition, closeTo(9.0, 0.001));
    expect(stop.stopFilePath, file);
  });
}

// ------------------------------------------------------------------ 假音频平台

class _FakePlatform extends JustAudioPlatform {
  int pauseCalls = 0;

  void reset() {
    pauseCalls = 0;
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

  static const Duration _duration = Duration(minutes: 20);

  final _FakePlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, Duration position) {
    _events.add(PlaybackEventMessage(
      processingState: state,
      updatePosition: position,
      updateTime: DateTime.now(),
      bufferedPosition: _duration,
      icyMetadata: null,
      duration: _duration,
      currentIndex: 0,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async => SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async => SetSpeedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async => SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero);
    return SeekResponse();
  }
}
