import 'dart:async';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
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

/// 睡眠定时「暂停确认窗口」（await pauseWithResult）内的并发交错回归：
/// 原生暂停回话可能要几百毫秒甚至超时（最长 3s）。在这段窗口里用户可能：
/// 1) 取消定时 → 迟到成功的 pause 不能再把 stoppedByTimer 置上（否则后续连播/回网续播全被挡）；
/// 2) 延长定时 → 迟到的旧触发不能 cancel() 掉刚延长的新定时、也不能写停止记录；
/// 3) 章末模式下取消后重新武装 → 迟到的旧收尾不能解掉新武装；
/// 4) 无操作暂停在途时用户显式设了倒计时 → 迟到的 idle 收尾不能取消新倒计时。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _SleepRaceJustAudioPlatform();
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

  List<WebDavEntry> filesOf(String book) => [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '02.mp3', size: 100),
      ];

  Future<void> settle([int milliseconds = 150]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
      'webdav_idle_sleep': true,
      'webdav_idle_sleep_minutes': 90,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride =
        Directory.systemTemp.createTempSync('wdav_sleep_race_').path;
    fake.reset();
    WebDavListenLog.resetSession();
    await player.stop();
    WebDavSleepTimer.idleDurationForTesting = null;
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.resetFiresForTesting();
    await player.setVolume(0.8);
  });

  tearDown(() async {
    fake.releasePause();
    fake.pauseGate = null;
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.idleDurationForTesting = null;
    WebDavListenLog.resetSession();
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> playTwoEpisodeBook() async {
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: '/dav/睡眠竞态书',
      bookName: '睡眠竞态书',
      audioFiles: filesOf('/dav/睡眠竞态书'),
    );
    expect(result, WebDavPlayResult.ok);
    await settle(200);
    expect(player.playing, isTrue, reason: '前置：WebDAV 书在播');
  }

  test('倒计时到点暂停确认期间用户取消：迟到成功不得残留 stoppedByTimer / 停止记录，音量保持恢复值', () async {
    await playTwoEpisodeBook();
    fake.pauseGate = Completer<void>();
    fake.pauseEntered = Completer<void>();

    WebDavSleepTimer.start(const Duration(milliseconds: 60));
    await fake.pauseEntered.future.timeout(const Duration(seconds: 5));
    expect(WebDavSleepTimer.isActive, isTrue, reason: '前置：暂停在途、定时尚未收尾');
    expect(WebDavSleepTimer.isFading, isTrue, reason: '前置：短定时进渐弱窗口，原音量已记下');

    // 原生暂停还没回话时用户取消定时：cancel 会恢复音量并解除定时。
    WebDavSleepTimer.cancel();
    fake.releasePause();
    await settle(200);

    expect(WebDavSleepTimer.isActive, isFalse);
    expect(WebDavSleepTimer.stoppedByTimer, isFalse,
        reason: '用户已经取消定时，迟到的暂停成功不能再标记「定时已停下」去阻断后续连播');
    expect(WebDavStore.loadSleepStop(), isNull, reason: '已取消的定时不应写停止记录');
    expect(player.volume, closeTo(0.8, 0.001), reason: '音量应恢复渐弱前的 0.8，不能停在 0');
    expect(WebDavSleepTimer.shakeResumeWindowActiveForTesting, isFalse);
  });

  test('倒计时到点暂停确认期间用户延长定时：迟到成功不得取消新定时或写停止记录', () async {
    await playTwoEpisodeBook();
    fake.pauseGate = Completer<void>();
    fake.pauseEntered = Completer<void>();

    WebDavSleepTimer.start(const Duration(milliseconds: 60));
    await fake.pauseEntered.future.timeout(const Duration(seconds: 5));

    // 用户在旧触发等暂停时延长 10 分钟。
    WebDavSleepTimer.extend(const Duration(minutes: 10));
    final endBefore = DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    fake.releasePause();
    await settle(200);

    expect(WebDavSleepTimer.isActive, isTrue, reason: '延长后的新倒计时必须保留，不能被旧 fire 的 cancel 清掉');
    final remainingMs = WebDavSleepTimer.remaining.value?.inMilliseconds;
    expect(remainingMs, isNotNull);
    expect((remainingMs! - const Duration(minutes: 10).inMilliseconds).abs(), lessThan(5000),
        reason: '剩余时间应约为延长后的 10 分钟');
    final persisted = SPUtils.prefs!.getInt('webdav_sleep_timer_end_v1');
    expect(persisted, isNotNull);
    expect((persisted! - endBefore).abs(), lessThan(5000), reason: '落盘的截止时间也是延长后的新时间');
    expect(WebDavSleepTimer.stoppedByTimer, isFalse);
    expect(WebDavStore.loadSleepStop(), isNull, reason: '被延长的新定时仍在生效，不能记成睡眠停止');
  });

  test('章末暂停确认期间用户取消并重新武装：迟到收尾不得解掉新武装', () async {
    await playTwoEpisodeBook();
    WebDavSleepTimer.armChapterEnd();
    await settle(50);
    fake.pauseGate = Completer<void>();
    fake.pauseEntered = Completer<void>();

    final firing = WebDavSleepTimer.notifyEpisodeCompleted();
    await fake.pauseEntered.future.timeout(const Duration(seconds: 5));

    WebDavSleepTimer.cancel();
    WebDavSleepTimer.armChapterEnd();
    fake.releasePause();
    await firing.timeout(const Duration(seconds: 5));
    await settle(100);

    expect(WebDavSleepTimer.chapterEndArmed.value, isTrue,
        reason: '用户重新武装的章末定时不能被上一次在途 fire 的收尾解除');
    expect(WebDavSleepTimer.isActive, isTrue);
    expect(WebDavSleepTimer.stoppedByTimer, isFalse);
    expect(WebDavStore.loadSleepStop(), isNull);
  });

  test('无操作暂停确认期间用户显式启动倒计时：迟到的 idle 收尾不得取消新倒计时', () async {
    await playTwoEpisodeBook();
    fake.pauseGate = Completer<void>();
    fake.pauseEntered = Completer<void>();
    WebDavSleepTimer.idleDurationForTesting = const Duration(milliseconds: 150);
    WebDavSleepTimer.refreshIdleTimer();

    await fake.pauseEntered.future.timeout(const Duration(seconds: 6));
    expect(WebDavSleepTimer.isActive, isFalse, reason: '前置：触发的是无操作 idle 暂停（无显式定时）');

    // 暂停还没确认回来，用户主动设了一个 20 分钟睡眠定时。
    WebDavSleepTimer.start(const Duration(minutes: 20));
    fake.releasePause();
    await settle(200);

    expect(WebDavSleepTimer.isActive, isTrue, reason: '用户刚设的 20 分钟倒计时不能被迟到的 idle 收尾 cancel 掉');
    expect(WebDavSleepTimer.remaining.value, isNotNull);
    expect(WebDavSleepTimer.stoppedByTimer, isFalse);
    expect(WebDavStore.loadSleepStop(), isNull);
  });
}

class _SleepRaceJustAudioPlatform extends JustAudioPlatform {
  int pauseCalls = 0;
  Completer<void>? pauseGate;
  Completer<void> pauseEntered = Completer<void>();

  void reset() {
    pauseCalls = 0;
    pauseGate = null;
    pauseEntered = Completer<void>();
  }

  void releasePause() {
    final gate = pauseGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _SleepRacePlayer(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _SleepRacePlayer extends AudioPlayerPlatform {
  _SleepRacePlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _SleepRaceJustAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _index = 0;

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
      currentIndex: index ?? _index,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero, index: request.initialIndex ?? 0);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    final gate = platform.pauseGate;
    if (gate != null) {
      if (!platform.pauseEntered.isCompleted) platform.pauseEntered.complete();
      await gate.future;
    }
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
    if (request.index != null) _index = request.index!;
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero, index: _index);
    return SeekResponse();
  }
}
