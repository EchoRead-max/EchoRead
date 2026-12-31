import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_network.dart';

/// 蓝牙 / Siri 快捷指令意图分发回归：play/pause 必须幂等，playpause 保持切换。
///
/// 背景：蓝牙连接自动化绑「EchoRead 播放」，旧版把播放/暂停/继续听三个语义全绑到
/// playpause（按状态翻转）上——正在播时执行「播放」反而暂停了。现在 play/pause 是
/// 独立幂等意图，playpause 保留给真正的切换场景。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 必须在任何代码第一次碰 player 之前换上假平台。
  final fake = _IntentJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  Future<void> settle([int ms = 80]) => Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride =
        Directory.systemTemp.createTempSync('wdav_intent_test_').path;
    fake.resetCounters();
  });

  tearDown(() {
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> loadOneEpisode() async {
    await player.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/书/01.mp3'),
        tag: const MediaItem(id: 'ep1', album: '书一', title: '01'),
      ),
    ]);
  }

  test('正在播 + play：继续播，绝不暂停，也不重装队列', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    expect(player.playing, isTrue, reason: '前置: 应在播');

    final pauseBefore = fake.pauseCalls;
    final loadBefore = fake.loadCalls;
    await handleAppIntent('play');
    await settle();

    expect(player.playing, isTrue, reason: '正在播时执行「播放」必须继续播');
    expect(fake.pauseCalls, pauseBefore, reason: '幂等 play 不允许把在播变成暂停（本次故障）');
    expect(fake.loadCalls, loadBefore, reason: 'play 不得重装播放队列/重置进度');
  });

  test('已暂停 + play：开始播放', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    await player.pause();
    await settle();
    expect(player.playing, isFalse, reason: '前置: 应已暂停');

    final playBefore = fake.playCalls;
    await handleAppIntent('play');
    await settle();

    expect(fake.playCalls, greaterThan(playBefore), reason: '暂停时执行「播放」应开播');
    expect(player.playing, isTrue);
  });

  test('播放完成 + play：按既定规则回卷重播', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    fake.emitCompleted();
    await settle();
    expect(player.processingState, ProcessingState.completed);

    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    await handleAppIntent('play');
    await settle(200);

    expect(fake.seekCalls, greaterThan(seekBefore), reason: 'completed 后 play 应回卷重播');
    expect(fake.playCalls, greaterThan(playBefore), reason: '重播要真正补 play');
    expect(player.currentIndex, 0);
  });

  test('正在播 + pause：暂停', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    expect(player.playing, isTrue, reason: '前置: 应在播');

    await handleAppIntent('pause');
    await settle();

    expect(player.playing, isFalse, reason: '在播时执行「暂停」应暂停');
  });

  test('已暂停 + pause：保持暂停，绝不意外开播', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    await player.pause();
    await settle();

    final playBefore = fake.playCalls;
    await handleAppIntent('pause');
    await settle();

    expect(fake.playCalls, playBefore, reason: '幂等 pause 不允许把已暂停变成播放');
    expect(player.playing, isFalse);
  });

  test('装载/缓冲中（loading）执行 pause：也要真正下发暂停并记录用户意图', () async {
    addTearDown(AudioRouteGuard.dispose);
    await loadOneEpisode();
    unawaited(player.play());
    await settle();
    fake.emitLoading();
    await settle();
    expect(player.processingState, ProcessingState.loading, reason: '前置: 处于 loading');
    expect(player.playing, isTrue, reason: '前置: 播放态仍为 true');

    final pauseBefore = fake.pauseCalls;
    await handleAppIntent('pause');
    await settle();

    expect(fake.pauseCalls, greaterThan(pauseBefore), reason: 'loading 期间按暂停也必须真正下发暂停');
    expect(player.playing, isFalse);
    expect(AudioRouteGuard.lastUserPauseAt, isNotNull, reason: '必须记录用户暂停意图');
  });

  test('拔耳机/蓝牙断开：just_audio 已同步把 playing 置 false，仍要记下暂停时刻', () async {
    addTearDown(AudioRouteGuard.dispose);
    AudioRouteGuard.dispose();
    await AudioRouteGuard.initAsync();
    AudioRouteGuard.attachPlayer();
    await loadOneEpisode();
    unawaited(player.play());
    await settle(150);
    expect(player.playing, isTrue, reason: '前置: 应在播');

    // 模拟系统 becomingNoisy：just_audio 的监听器先注册先执行，并同步 pause()
    // （playing 当场变 false）；随后才轮到 AudioRouteGuard 的记录回调。
    unawaited(player.pause());
    expect(player.playing, isFalse);
    AudioRouteGuard.debugNoteRouteLoss();
    expect(AudioRouteGuard.pausedByRouteLossAtForTesting, isNotNull,
        reason: '拔断前在播就必须记下暂停时刻，否则蓝牙/耳机重连的「继续播放？」永远不弹');
  });

  test('playpause 保持切换语义：在播→暂停，暂停→播放', () async {
    await loadOneEpisode();
    unawaited(player.play());
    await settle();

    await handleAppIntent('playpause');
    await settle();
    expect(player.playing, isFalse, reason: '在播时 toggle 应暂停');

    final playBefore = fake.playCalls;
    await handleAppIntent('playpause');
    await settle();
    expect(fake.playCalls, greaterThan(playBefore), reason: '暂停时 toggle 应开播');
    expect(player.playing, isTrue);
  });
}

class _IntentJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  int seekCalls = 0;
  int loadCalls = 0;
  final List<Map<dynamic, dynamic>> loadSourceMaps = [];
  _IntentPlayer? _current;

  void resetCounters() {
    playCalls = 0;
    pauseCalls = 0;
    seekCalls = 0;
    loadCalls = 0;
    loadSourceMaps.clear();
  }

  void emitCompleted({int? index}) => _current?.emitCompleted(index: index);

  void emitLoading() => _current?.emitLoading();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final playerPlatform = _IntentPlayer(this, request.id);
    _current = playerPlatform;
    return playerPlatform;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _IntentPlayer extends AudioPlayerPlatform {
  _IntentPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _IntentJustAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _currentIndex = 0;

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
      currentIndex: index ?? _currentIndex,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  void emitCompleted({int? index}) =>
      _emit(ProcessingStateMessage.completed, _duration, index: index ?? _currentIndex);

  void emitLoading() => _emit(ProcessingStateMessage.loading, Duration.zero);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    platform.loadSourceMaps.add(request.audioSourceMessage.toMap());
    _currentIndex = request.initialIndex ?? 0;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _currentIndex);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seekCalls++;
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
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async => SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
          SetAutomaticallyWaitsToMinimizeStallingRequest request) async =>
      SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
