import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart' show BaiduEntry;
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// 百度网盘音频 completed 后自动连播：复用 just_audio 的 pause+play 收尾，
/// 不依赖平台在 initialIndex>0 / 网络源上自动切集。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();
  JustAudioPlatform.instance = fake;

  MediaItem item(int i) => MediaItem(
        id: 'baidu_$i',
        title: '第 $i 集',
        album: '百度书',
        extras: const {'sourceType': 'baidu'},
      );

  setUp(() {
    fake.reset();
    // 静态控制器每个用例都从干净状态开始：上一个用例中途断言失败时留下的
    // 「连播推进中」/重试计时器/退避计数不能漏进来形成连锁红。
    BaiduPlayback.resetForTesting();
  });

  test('completed 后自动切下一集并真正 play（pause 翻掉残留 playing）', () async {
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    expect(BaiduPlayback.isCurrentSource, isTrue);
    // 模拟真实播放：playing=true，completed 后 just_audio 仍保留这个残留值。
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));

    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final playBefore = fake.playCalls;
    final pauseBefore = fake.pauseCalls;

    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(player.currentIndex, 1, reason: '应切到下一集');
    expect(fake.pauseCalls - pauseBefore, 1, reason: 'completed 只 pause 一次清残留 playing，避免锁屏下双重 pause');
    expect(fake.playCalls, greaterThan(playBefore), reason: '切集后必须真正发出 play');
  });

  test('锁屏连播静默 play 失败时补发 play', () async {
    AppLifecycle.backgrounded = true;
    addTearDown(() => AppLifecycle.backgrounded = false);
    addTearDown(BaiduPlayback.resetForTesting);
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));

    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(player.currentIndex, 1, reason: '前置: 已切到下一集');
    final playsAfterAdvance = fake.playCalls;

    // 模拟 audioSession.setActive 失败：playing 翻回 false，但用户没有主动暂停。
    await player.pause();
    expect(player.playing, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(fake.playCalls, greaterThan(playsAfterAdvance),
        reason: '锁屏连播静默失败时必须补一次 pause+play');
  });

  test('平台已无缝切到下一集且在播时：不打断播放（不发 pause）', () async {
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // 模拟迟到的 completed 快照：trackState 收到 completed 时平台已无缝切到第 1 集 ready。
    final pauseBefore = fake.pauseCalls;
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final staleCompleted = player.playerState;
    fake.emitReady(index: 1);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    BaiduPlayback.trackState(staleCompleted);
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(player.currentIndex, 1);
    expect(fake.pauseCalls, pauseBefore, reason: '平台已切到下一集并处于 ready/playing，不应再 pause 打断');
  });

  test('循环模式 all：播到最后一集后回卷到第 0 集', () async {
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 1,
    );
    await player.setLoopMode(LoopMode.all);
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));

    fake.emitCompleted(index: 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(player.currentIndex, 0, reason: 'LoopMode.all 末尾应回卷到第 0 集');
    await player.setLoopMode(LoopMode.off);
  });

  test('非百度源 completed 不抢：不自动切集', () async {
    await player.setAudioSources(
      [
        AudioSource.uri(
          Uri.parse('https://example.com/other1.mp3'),
          tag: const MediaItem(id: 'other1', title: 'other'),
        ),
        AudioSource.uri(
          Uri.parse('https://example.com/other2.mp3'),
          tag: const MediaItem(id: 'other2', title: 'other'),
        ),
      ],
      initialIndex: 0,
    );
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(player.currentIndex, 0, reason: '不是百度源，BaiduPlayback 不能介入');
  });

  test('播放中途出错：重装队列并从原集原位置续播（百度也能自动恢复）', () async {
    BaiduPlayback.setErrorDelaysForTesting(const [Duration(milliseconds: 30)]);
    addTearDown(BaiduPlayback.resetForTesting);
    BaiduPlayback.rememberQueue('/b', const [
      BaiduEntry(fsId: 1, path: '/b/01.mp3', name: '01.mp3', isDirectory: false, size: 10),
      BaiduEntry(fsId: 2, path: '/b/02.mp3', name: '02.mp3', isDirectory: false, size: 10),
    ]);
    await player.setAudioSources(
      [
        BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10),
        BaiduStreamAudioSource(fsId: 2, path: '/b/02.mp3', name: '02.mp3', size: 10),
      ],
      initialIndex: 1,
    );
    expect(BaiduPlayback.isCurrentSource, isTrue);
    final playBefore = fake.playCalls;

    final handled = BaiduPlayback.handleError(PlayerException(1, 'stream reset', null));
    expect(handled, isTrue, reason: '百度源出错要进入恢复链，而不是直接弹错');
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(player.currentIndex, 1, reason: '恢复后仍停在出错的那一集');
    expect(fake.playCalls, greaterThan(playBefore), reason: '恢复后必须重新发起播放');
  });

  test('连续出错超过上限：放弃恢复，交给界面提示', () async {
    BaiduPlayback.setErrorDelaysForTesting(const [Duration(seconds: 5)]);
    addTearDown(BaiduPlayback.resetForTesting);
    BaiduPlayback.rememberQueue('/b', const [
      BaiduEntry(fsId: 1, path: '/b/01.mp3', name: '01.mp3', isDirectory: false, size: 10),
    ]);
    await player.setAudioSources(
      [BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10)],
      initialIndex: 0,
    );
    var handled = 0;
    for (var i = 0; i < 4; i++) {
      if (BaiduPlayback.handleError(PlayerException(1, 'boom', null))) handled++;
    }
    expect(handled, 3, reason: '最多恢复 3 次，第 4 次返回 false 让界面弹错');
  });

  test('断网放弃后网络恢复：自动续播（电梯/地铁场景）', () async {
    BaiduPlayback.setErrorDelaysForTesting(const [Duration(milliseconds: 30)]);
    addTearDown(BaiduPlayback.resetForTesting);
    await WebDavNetwork.resetForTesting();
    addTearDown(WebDavNetwork.resetForTesting);
    BaiduPlayback.init();
    BaiduPlayback.rememberQueue('/b', const [
      BaiduEntry(fsId: 1, path: '/b/01.mp3', name: '01.mp3', isDirectory: false, size: 10),
    ]);
    await player.setAudioSources(
      [BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10)],
      initialIndex: 0,
    );
    // 模拟「断网时正在听」：意图基准（错误发生在播）= 回网自动续播的前提。
    await player.play();
    // 断网中连续出错：3 次退避烧完 → 放弃并挂「等网」标记。
    var handled = 0;
    for (var i = 0; i < 4; i++) {
      if (BaiduPlayback.handleError(PlayerException(1, 'offline', null))) handled++;
    }
    expect(handled, 3);
    final playBefore = fake.playCalls;

    // 网络恢复 → 自动续播。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.playCalls, greaterThan(playBefore), reason: '回网后必须自动恢复播放，不能让用户手动点');
  });

  test('断网放弃 + 用户已暂停：网络恢复不自动响', () async {
    BaiduPlayback.setErrorDelaysForTesting(const [Duration(milliseconds: 30)]);
    addTearDown(BaiduPlayback.resetForTesting);
    await WebDavNetwork.resetForTesting();
    addTearDown(WebDavNetwork.resetForTesting);
    BaiduPlayback.init();
    BaiduPlayback.rememberQueue('/b', const [
      BaiduEntry(fsId: 1, path: '/b/01.mp3', name: '01.mp3', isDirectory: false, size: 10),
    ]);
    await player.setAudioSources(
      [BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10)],
      initialIndex: 0,
    );
    for (var i = 0; i < 4; i++) {
      BaiduPlayback.handleError(PlayerException(1, 'offline', null));
    }
    // 放弃之后用户主动按了暂停。
    AudioRouteGuard.noteUserPause();
    final playBefore = fake.playCalls;
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.playCalls, playBefore, reason: '用户已表达暂停意图，回网不得自动响');
  });

  test('非百度源出错：BaiduPlayback 不介入', () async {
    BaiduPlayback.resetForTesting();
    await player.setAudioSources(
      [
        AudioSource.uri(
          Uri.parse('https://example.com/w1.mp3'),
          tag: const MediaItem(id: 'webdav_1', title: 'w', extras: {'sourceType': 'webdav'}),
        ),
      ],
      initialIndex: 0,
    );
    expect(BaiduPlayback.handleError(PlayerException(1, 'boom', null)), isFalse);
  });

  test('出错退避期间用户主动暂停：到点不自动续播', () async {
    BaiduPlayback.setErrorDelaysForTesting(const [Duration(milliseconds: 120)]);
    addTearDown(BaiduPlayback.resetForTesting);
    BaiduPlayback.rememberQueue('/b', const [
      BaiduEntry(fsId: 3, path: '/b/03.mp3', name: '03.mp3', isDirectory: false, size: 10),
    ]);
    await player.setAudioSources(
      [BaiduStreamAudioSource(fsId: 3, path: '/b/03.mp3', name: '03.mp3', size: 10)],
      initialIndex: 0,
    );
    final playBefore = fake.playCalls;
    expect(BaiduPlayback.handleError(PlayerException(1, 'boom', null)), isTrue);
    // 用户在退避窗口里按了暂停：恢复链必须尊重这个意图。
    AudioRouteGuard.noteUserPause();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fake.playCalls, playBefore, reason: '用户已暂停，到点不能再自动响');
  });

  test('睡眠定时已停下：晚到的 completed 不得自动连播下一集', () async {
    addTearDown(BaiduPlayback.resetForTesting);
    addTearDown(() {
      WebDavSleepTimer.cancel();
      WebDavSleepTimer.resetFiresForTesting();
    });
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.resetFiresForTesting();
    WebDavSleepTimer.start(const Duration(milliseconds: 50));
    for (var i = 0; i < 40 && !WebDavSleepTimer.stoppedByTimer; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(WebDavSleepTimer.stoppedByTimer, isTrue, reason: '前置: 定时应已暂停播放');
    expect(player.playing, isFalse, reason: '前置: 定时已把播放停下');

    final playBefore = fake.playCalls;
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 250));

    expect(player.currentIndex, 0, reason: '定时已收尾，不能切到下一集');
    expect(fake.playCalls, playBefore, reason: '定时已收尾，不能再次起播');
  });

  test('连播推进期间用户按暂停：不切集不起播，且 _advancing 不会卡死', () async {
    addTearDown(BaiduPlayback.resetForTesting);
    addTearDown(AudioRouteGuard.dispose);
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final playBefore = fake.playCalls;

    BaiduPlayback.trackState(player.playerState);
    // 推进还在 pause/seek 的 await 中：用户明确按停。
    AudioRouteGuard.noteUserPause();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(player.currentIndex, 0, reason: '用户已按停，不能继续切集');
    expect(fake.playCalls, playBefore, reason: '用户已按停，不能重新起播');

    // 之后用户重新要播放（UI 入口会记 noteUserPlay，解除末尾暂停标记）：
    // 连播仍能推进（入口让位不能让 _advancing 永久为 true）。
    AudioRouteGuard.noteUserPlay();
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final playsBeforeSecond = fake.playCalls;
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(player.currentIndex, 1, reason: '再次 completed 应能正常连播下一集');
    expect(fake.playCalls, greaterThan(playsBeforeSecond));
  });

  test('播到末尾点重播：回卷当前集并出声，不能跳到第 1 集', () async {
    addTearDown(BaiduPlayback.resetForTesting);
    addTearDown(AudioRouteGuard.dispose);
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
        AudioSource.uri(Uri.parse('https://example.com/3.mp3'), tag: item(3)),
      ],
      initialIndex: 1,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    fake.emitCompleted(index: 1);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.currentIndex, 1, reason: '前置: 当前停在第 2 集末尾');
    final playBefore = fake.playCalls;

    // 走统一路由：百度源必须回卷当前集，不能套用 WebDAV 的固定 index 0。
    await PlaybackRouter.replayCurrent();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(player.currentIndex, 1, reason: '重播本集，不能跳回全书第 1 集');
    expect(fake.playCalls, greaterThan(playBefore), reason: '重播必须真正发出 play');
  });

  test('末尾用户按暂停后：晚到的恢复路径不得自动续播', () async {
    addTearDown(BaiduPlayback.resetForTesting);
    addTearDown(AudioRouteGuard.dispose);
    await player.setAudioSources(
      [
        AudioSource.uri(Uri.parse('https://example.com/1.mp3'), tag: item(1)),
        AudioSource.uri(Uri.parse('https://example.com/2.mp3'), tag: item(2)),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // 用户在末尾按暂停（UI 入口同时会记 AudioRouteGuard.noteUserPause）：
    // 记下末尾暂停意图。
    AudioRouteGuard.noteUserPause();
    await player.pause();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final playBefore = fake.playCalls;
    // 晚到的 completed / 网络恢复恢复链：都不能再把下一集拉起来。
    fake.emitCompleted(index: 0);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    BaiduPlayback.trackState(player.playerState);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(player.currentIndex, 0, reason: '用户在末尾按停后，不能自动切下一集');
    expect(fake.playCalls, playBefore, reason: '用户在末尾按停后，不能重新起播');
  });
}

class _FakePlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  _FakePlayer? _current;

  void reset() {
    playCalls = 0;
    pauseCalls = 0;
  }

  void emitCompleted({int? index}) => _current?.emitCompleted(index: index);

  void emitReady({int? index}) => _current?.emitReady(index: index);

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = _FakePlayer(this, request.id);
    _current = p;
    return p;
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
  int _currentIndex = 0;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, Duration position, {int? index}) {
    _events.add(PlaybackEventMessage(
      processingState: state,
      updatePosition: position,
      updateTime: DateTime.now(),
      bufferedPosition: const Duration(minutes: 20),
      icyMetadata: null,
      duration: const Duration(minutes: 20),
      currentIndex: index ?? 0,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  void emitCompleted({int? index}) => _emit(ProcessingStateMessage.completed, const Duration(minutes: 20), index: index ?? _currentIndex);

  void emitReady({int? index}) {
    _currentIndex = index ?? _currentIndex;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _currentIndex);
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _currentIndex = request.initialIndex ?? 0;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _currentIndex);
    return LoadResponse(duration: const Duration(minutes: 20));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    // 模拟真实播放器：play 后进度开始推进（出声验收要求目标集进度 > 0）。
    _emit(ProcessingStateMessage.ready, const Duration(milliseconds: 500), index: _currentIndex);
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _currentIndex = request.index ?? _currentIndex;
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero, index: _currentIndex);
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
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
