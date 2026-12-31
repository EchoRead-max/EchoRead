import 'dart:async';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 片尾自动跳过（userInitiated: false）与手动切集（userInitiated: true）的意图边界回归。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();
  JustAudioPlatform.instance = fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    PlaybackController.audioOutputReadyHook = () async => true;
    fake.reset();
    BaiduPlayback.resetForTesting();
  });

  tearDown(() async {
    PlaybackController.audioOutputReadyHook = null;
    await player.pause();
    BaiduPlayback.resetForTesting();
  });

  Future<void> loadBaiduQueue() async {
    await player.setAudioSources(
      [
        AudioSource.uri(
          Uri.parse('https://example.com/1.mp3'),
          tag: const MediaItem(id: 'baidu_101', title: '第1集'),
        ),
        AudioSource.uri(
          Uri.parse('https://example.com/2.mp3'),
          tag: const MediaItem(id: 'baidu_102', title: '第2集'),
        ),
      ],
      initialIndex: 0,
    );
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  test('自动跳片尾传 userInitiated: false：真切到下一集，但不刷新用户播放意图时间戳', () async {
    await loadBaiduQueue();
    expect(BaiduPlayback.isCurrentSource, isTrue, reason: '前置：tag 为 baidu_ 前缀时识别为百度源');

    AudioRouteGuard.noteUserPlay();
    final intentBefore = AudioRouteGuard.lastUserPlayAt;
    expect(intentBefore, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 15));

    final ok = await BaiduPlayback.skipEpisode(1, userInitiated: false);
    expect(ok, isTrue);
    expect(player.currentIndex, 1, reason: '自动跳片尾必须切到第 2 集');
    expect(identical(AudioRouteGuard.lastUserPlayAt, intentBefore), isTrue,
        reason: '自动跳片尾不能把旧集片尾当成用户新的播放意图（防干扰错误退避/睡眠定时）');
  });

  test('手动切集默认 userInitiated: true：会正常记录用户播放意图', () async {
    await loadBaiduQueue();
    AudioRouteGuard.noteUserPlay();
    final intentBefore = AudioRouteGuard.lastUserPlayAt;
    await Future<void>.delayed(const Duration(milliseconds: 15));

    final ok = await BaiduPlayback.skipEpisode(1);
    expect(ok, isTrue);
    expect(player.currentIndex, 1);
    expect(AudioRouteGuard.lastUserPlayAt, isNotNull);
    expect(identical(AudioRouteGuard.lastUserPlayAt, intentBefore), isFalse,
        reason: '手动切集对照组：必须刷新 lastUserPlayAt');
  });

  test('退出登录/清队列 forgetQueue：同步清空内嵌 token 的 dlink 缓存防串号', () async {
    final cache = BaiduPlayback.dlinkCacheForTesting;
    await cache.resolve(9001, (id) async => 'https://d.example.com/$id?access_token=old_user');
    expect(cache.length, 1);
    BaiduPlayback.forgetQueue();
    expect(cache.length, 0);
    expect(cache.peekFresh(9001), isNull);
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
  int _posMs = 0;
  Timer? _progressTimer;

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      _posMs += 300;
      _emit(ProcessingStateMessage.ready, Duration(milliseconds: _posMs), index: _currentIndex);
    });
  }

  void _stopProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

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
    _posMs = 0;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _currentIndex);
    return LoadResponse(duration: const Duration(minutes: 20));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    // 模拟真实播放器持续走动：周期推进位置，满足 PlaybackProgressProbe 连续推进 >=800ms 验收。
    _posMs = _posMs > 0 ? _posMs : 500;
    _emit(ProcessingStateMessage.ready, Duration(milliseconds: _posMs), index: _currentIndex);
    _startProgressTimer();
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    _stopProgressTimer();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _stopProgressTimer();
    _currentIndex = request.index ?? _currentIndex;
    _posMs = (request.position ?? Duration.zero).inMilliseconds;
    _emit(ProcessingStateMessage.ready, Duration(milliseconds: _posMs), index: _currentIndex);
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
    _stopProgressTimer();
    return DisposeResponse();
  }
}
