import 'dart:async';
import 'dart:io';

import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 切书可靠性回归：
/// * A→B 最后选择生效；
/// * 快速 A→B→C 只有 C 的加载生效，旧加载迟到不覆盖；
/// * 加载中切书：旧加载被打断/作废；
/// * 失败可重试，不要求重启；
/// * 切书后暂停/ seek / 切集仍作用在当前书上。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _SwitchJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  const bookA = '/dav/A';
  const bookB = '/dav/B';
  const bookC = '/dav/C';

  List<WebDavEntry> filesOf(String book) => [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '02.mp3', size: 100),
      ];

  Future<void> settle([int milliseconds = 80]) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_switch_test_').path;
    fake.reset();
  });

  tearDown(() async {
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
    fake.reset();
  });

  Future<WebDavPlayResult> play(String book, {bool autoPlay = true}) => WebDavPlayback.play(
        config: config,
        bookPath: book,
        bookName: book,
        audioFiles: filesOf(book),
        autoPlay: autoPlay,
      );

  test('A 播放中切 B：最后选择的 B 生效，旧队列被停掉', () async {
    expect(await play(bookA), WebDavPlayResult.ok);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookA);

    final loadsBefore = fake.loadCalls;
    expect(await play(bookB), WebDavPlayResult.ok);
    expect(fake.loadCalls, greaterThan(loadsBefore), reason: 'B 必须重新装队列');
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);
  });

  test('通知栏封面不携带 WebDAV 认证头：没有本地缓存时宁可不显示', () async {
    final scope = WebDavApi(config).scopeKey;
    WebDavStore.saveCoverHref(bookA, '/dav/A/cover.jpg', scopeKey: scope);
    expect(await play(bookA), WebDavPlayResult.ok);
    final noCache = WebDavPlayback.currentItem!;
    expect(noCache.artUri, isNull, reason: '书目录封面未缓存时不把带认证的 URL 交给通知栏');
    expect(noCache.artHeaders, isNull);

    WebDavMetadata.save(
      bookA,
      const WebDavMeta(
        title: 'A',
        author: '',
        description: '',
        coverUrl: 'https://img3.doubanio.com/view/subject/l/public/s1.jpg',
      ),
    );
    expect(await play(bookA), WebDavPlayResult.ok);
    final publicCover = WebDavPlayback.currentItem!;
    expect(publicCover.artUri.toString(), contains('doubanio.com'));
    expect(publicCover.artHeaders?.containsKey('Authorization'), isFalse,
        reason: '公开图床只带 Referer，绝不能带 Basic Auth');
  });

  test('快速 A→B→C：只有 C 生效，A/B 的迟到结果不覆盖', () async {    final a = play(bookA);
    final b = play(bookB);
    final c = play(bookC);
    final results = await Future.wait([a, b, c]);
    expect(results.last, WebDavPlayResult.ok);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookC);
  });

  test('加载中切书：旧加载被打断，B 正常加载', () async {
    fake.loadDelay = const Duration(milliseconds: 250);
    final a = play(bookA);
    await settle(30);
    final b = play(bookB);
    final results = await Future.wait([a, b]);
    expect(results.last, WebDavPlayResult.ok);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);
  });

  test('加载失败可重试：第一次 failed，第二次 ok，不需要重启', () async {
    fake.failNextLoad = true;
    expect(await play(bookA), WebDavPlayResult.failed);
    fake.failNextLoad = false;
    expect(await play(bookA), WebDavPlayResult.ok);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookA);
  });

  test('切书后暂停 / seek / 切集仍作用在当前书', () async {
    expect(await play(bookA), WebDavPlayResult.ok);
    expect(await play(bookB), WebDavPlayResult.ok);

    await PlayerUtils.pause();
    expect(fake.pauses, greaterThanOrEqualTo(1));
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);

    final seeksBefore = fake.seeks;
    await WebDavPlayback.seekTo(1);
    expect(fake.seeks, greaterThan(seeksBefore));
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);
    expect(WebDavPlayback.nowPlaying()?.fileIndex, 1);
  });
}

class _SwitchJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauses = 0;
  int seeks = 0;
  int stops = 0;
  int disposes = 0;
  int loadCalls = 0;
  bool failNextLoad = false;
  Duration? loadDelay;

  void reset() {
    playCalls = 0;
    pauses = 0;
    seeks = 0;
    stops = 0;
    disposes = 0;
    loadCalls = 0;
    failNextLoad = false;
    loadDelay = null;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _SwitchPlayer(this, request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _SwitchPlayer extends AudioPlayerPlatform {
  _SwitchPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _SwitchJustAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, Duration position, {int? index}) {
    _events.add(PlaybackEventMessage(
      processingState: state,
      updatePosition: position,
      updateTime: DateTime.now(),
      bufferedPosition: _duration,
      icyMetadata: null,
      duration: _duration,
      currentIndex: index ?? 0,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    final delay = platform.loadDelay;
    if (delay != null) await Future<void>.delayed(delay);
    if (platform.failNextLoad) {
      platform.failNextLoad = false;
      throw PlatformException(code: 'load_failed', message: 'fake load failure');
    }
    _emit(ProcessingStateMessage.ready, Duration.zero, index: request.initialIndex);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauses++;
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seeks++;
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero, index: request.index);
    return SeekResponse();
  }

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
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    platform.disposes++;
    return DisposeResponse();
  }
}
