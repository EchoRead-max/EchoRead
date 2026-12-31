import 'dart:async';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 无操作自动暂停：播放中长时间没有播放/暂停/拖动就停；用户操作会重置计时。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _RecordingJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_idle_sleep': true,
      'webdav_idle_sleep_minutes': 90,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    fake.resetCounters();
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.idleDurationForTesting = const Duration(milliseconds: 2000);
    WebDavSleepTimer.init(player);
    await player.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/a.mp3'),
        tag: const MediaItem(id: 'a', title: 'a'),
      ),
    ]);
    await player.pause();
  });

  tearDown(() async {
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.idleDurationForTesting = null;
    await player.stop();
  });

  test('播放中无操作超时：自动暂停', () async {
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(player.playing, isTrue, reason: '前置：应该在播');
    await Future<void>.delayed(const Duration(milliseconds: 1900));
    expect(fake.pauseCalls, greaterThanOrEqualTo(1));
    expect(player.playing, isFalse);
  });

  test('用户操作（播放/暂停/拖动）会重置无操作计时', () async {
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    WebDavSleepTimer.noteInteraction();
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(fake.pauseCalls, 0, reason: '重置后还没到 2000ms');
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(fake.pauseCalls, greaterThanOrEqualTo(1));
  });

  test('无操作暂停失败后的重试：用户一操作就取消，不再把播放按停', () async {
    fake.failPause = true;
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    expect(fake.pauseCalls, 1, reason: '到点尝试暂停一次（失败）');
    // 用户此刻操作（比如重新点播放）：失败重试（1 秒后）必须被取消，
    // 不能挂在全局 _endTimer 上把用户刚恢复的播放又按停。
    WebDavSleepTimer.noteInteraction();
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(fake.pauseCalls, 1, reason: '交互后重试应被取消');
  });
}

class _RecordingJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  bool failPause = false;

  void resetCounters() {
    playCalls = 0;
    pauseCalls = 0;
    failPause = false;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _RecordingPlayer(this, request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _RecordingPlayer extends AudioPlayerPlatform {
  _RecordingPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _RecordingJustAudioPlatform platform;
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
    platform.pauseCalls++;
    if (platform.failPause) throw Exception('pause failed');
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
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
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse> setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async =>
      SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
