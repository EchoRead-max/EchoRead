import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 睡眠定时「渐弱窗口摇一摇延时 / 停播后 30s 摇一摇恢复」集成测试。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _ShakeTestJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  late StreamController<List<double>> shakeController;
  late int haptics;

  Future<void> emitStrongShake() async {
    // 真实间隔 20ms 喂 20 帧（约 400ms 跨度），其中 75% 为高加速度峰值：
    // 超过 ShakeWindow 的 250ms 最短窗口与 60% 占比阈值。
    for (var i = 0; i < 20; i++) {
      final accel = i % 4 != 3;
      shakeController.add(accel ? <double>[16, 13, 14] : <double>[1, 1, 9.8]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 4)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!cond()) {
      if (DateTime.now().isAfter(deadline)) fail('waitUntil timed out');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'webdav_sleep_shake_extend': true,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    shakeController = StreamController<List<double>>.broadcast();
    haptics = 0;
    WebDavSleepTimer.shakeStreamForTesting = shakeController.stream;
    WebDavSleepTimer.shakeHapticForTesting = () => haptics++;

    WebDavSleepTimer.cancel();
    WebDavSleepTimer.resetFiresForTesting();
    // resetFiresForTesting 会清测试注入：重置后再注入一次。
    WebDavSleepTimer.shakeStreamForTesting = shakeController.stream;
    WebDavSleepTimer.shakeHapticForTesting = () => haptics++;

    WebDavSleepTimer.init(player);
    await player.setAudioSources(<AudioSource>[
      AudioSource.uri(
        Uri.parse('https://example.com/a.mp3'),
        tag: const MediaItem(id: 'shake-a', title: 'shake'),
      ),
    ]);
    await player.setVolume(0.8);
    unawaited(player.play());
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });

  tearDown(() async {
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.resetFiresForTesting();
    await shakeController.close();
    await player.stop();
    await player.setVolume(1.0);
  });

  test('只有渐弱窗口才监听摇晃：长定时期间摇晃无效，进入渐弱摇晃后恢复原时长并震动', () async {
    WebDavSleepTimer.start(const Duration(minutes: 10));
    expect(WebDavSleepTimer.shakeFadeWatchActiveForTesting, isFalse, reason: '长定时远离渐弱窗口不应开传感器');
    await emitStrongShake();
    expect(haptics, 0, reason: '非渐弱窗口摇晃不能触发延时');

    // 设定 12s 定时：已进入最后 30s 渐弱窗口，立刻挂起摇晃监听。
    WebDavSleepTimer.start(const Duration(seconds: 12));
    expect(WebDavSleepTimer.shakeFadeWatchActiveForTesting, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    final before = WebDavSleepTimer.remaining.value!;
    expect(before < const Duration(milliseconds: 11500), isTrue, reason: '前置：倒计时已经消耗约 1.3s');

    await emitStrongShake();
    expect(haptics, 1, reason: '有效摇晃触发一次并给出震动反馈');
    final after = WebDavSleepTimer.remaining.value!;
    expect(after.inSeconds, greaterThanOrEqualTo(11), reason: '渐弱中摇晃应把剩余时间重置回完整 12s');
    expect(WebDavPrefs.shakeToExtendSleep, isTrue);
  });

  test('定时停播后 30s 内摇晃续播并重启完整定时；用户手动恢复播放则关闭摇晃窗口', () async {
    // 第一段：让定时自然停播，再摇晃恢复。
    WebDavSleepTimer.start(const Duration(seconds: 2));
    await waitUntil(() => WebDavSleepTimer.stoppedByTimer, timeout: const Duration(seconds: 4));
    expect(player.playing, isFalse);
    expect(WebDavSleepTimer.shakeResumeWindowActiveForTesting, isTrue, reason: '停播后应开启 30s 摇晃恢复窗口');

    await emitStrongShake();
    await waitUntil(() => player.playing, timeout: const Duration(seconds: 4));
    expect(WebDavSleepTimer.stoppedByTimer, isFalse);
    expect(WebDavSleepTimer.shakeResumeWindowActiveForTesting, isFalse, reason: '恢复后摇晃窗口立即关闭');
    expect(WebDavSleepTimer.isActive, isTrue);
    expect(haptics, 1);

    // 第二段：再次等停播后用户手动点播放 -> 摇晃窗口必须被取消，后续晃动不重设定时。
    await waitUntil(() => WebDavSleepTimer.stoppedByTimer, timeout: const Duration(seconds: 4));
    expect(WebDavSleepTimer.shakeResumeWindowActiveForTesting, isTrue);
    unawaited(player.play());
    await waitUntil(() => player.playing, timeout: const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(WebDavSleepTimer.shakeResumeWindowActiveForTesting, isFalse);

    WebDavSleepTimer.cancel();
    expect(WebDavSleepTimer.isActive, isFalse);
  });

  test('关闭「摇一摇延时与唤醒」开关后不监听摇晃', () async {
    WebDavPrefs.setShakeToExtendSleep(false);
    WebDavSleepTimer.refreshShakeSetting();
    WebDavSleepTimer.start(const Duration(seconds: 3));
    expect(WebDavSleepTimer.shakeFadeWatchActiveForTesting, isFalse);
    await emitStrongShake();
    expect(haptics, 0);
  });
}

class _ShakeTestJustAudioPlatform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _ShakeTestPlayer(request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _ShakeTestPlayer extends AudioPlayerPlatform {
  _ShakeTestPlayer(super.id);

  static const Duration _duration = Duration(minutes: 20);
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
  Future<PlayResponse> play(PlayRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero);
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
