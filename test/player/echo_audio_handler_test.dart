import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/echo_audio_handler.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// 锁屏 / 控制中心 / 通知栏媒体按钮回归：
/// audio_service 原生端只按 controls 里的 MediaAction 启用按钮与远程指令，
/// 空 controls 会让 Android 通知栏零按钮、iOS 锁屏播放/暂停/切集键 disabled。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _HandlerJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

  test('controls 非空：上一集 / 播放 / 下一集，compact 下标 [0,1,2]，切集位在 systemActions', () async {
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await settle();

    final s = handler.playbackState.value;
    expect(s.controls.length, 3);
    expect(s.controls.map((c) => c.action).toList(), [
      MediaAction.skipToPrevious,
      MediaAction.play,
      MediaAction.skipToNext,
    ]);
    expect(s.androidCompactActionIndices, [0, 1, 2]);
    expect(s.systemActions, containsAll(<MediaAction>{
      MediaAction.seek,
      MediaAction.play,
      MediaAction.pause,
      MediaAction.playPause,
      MediaAction.skipToPrevious,
      MediaAction.skipToNext,
    }));
    expect(s.playing, isFalse);

    // 模拟 iOS AudioServicePlugin.m 的 actionBits 计算：播放/切集位必须置 1。
    var actionBits = 0;
    for (final c in s.controls) {
      actionBits |= 1 << c.action.index;
    }
    for (final a in s.systemActions) {
      actionBits |= 1 << a.index;
    }
    expect(actionBits & (1 << MediaAction.play.index), isNonZero);
    expect(actionBits & (1 << MediaAction.skipToPrevious.index), isNonZero);
    expect(actionBits & (1 << MediaAction.skipToNext.index), isNonZero);

    await handler.dispose();
    await p.dispose();
  });

  test('播放中中间按钮切为 pause；completed 后按未播放报且按钮回到 play', () async {
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await p.setAudioSources([
      AudioSource.uri(Uri.parse('https://example.com/a.mp3')),
      AudioSource.uri(Uri.parse('https://example.com/b.mp3')),
    ]);
    await p.play();
    await settle();

    var s = handler.playbackState.value;
    expect(s.playing, isTrue);
    expect(s.controls[1].action, MediaAction.pause);

    fake.emitCompleted();
    await settle();
    s = handler.playbackState.value;
    expect(s.playing, isFalse);
    expect(s.controls[1].action, MediaAction.play);

    await handler.dispose();
    await p.dispose();
  });

  test('锁屏指令分发到 onCommand；skipToQueueItem 切到对应集，越界忽略', () async {
    final p = AudioPlayer();
    final calls = <String>[];
    final handler = EchoAudioHandler(player: p, onCommand: (m) async => calls.add(m));
    await p.setAudioSources([
      AudioSource.uri(Uri.parse('https://example.com/a.mp3')),
      AudioSource.uri(Uri.parse('https://example.com/b.mp3')),
    ]);
    await settle();

    await handler.play();
    await handler.pause();
    await handler.skipToNext();
    await handler.skipToPrevious();
    expect(calls, ['play', 'pause', 'next', 'prev']);

    await handler.skipToQueueItem(1);
    await settle();
    expect(p.currentIndex, 1);

    await handler.skipToQueueItem(99);
    await handler.skipToQueueItem(-1);
    await settle();
    expect(p.currentIndex, 1);

    await handler.dispose();
    await p.dispose();
  });

  test('锁屏进度条在 loading 态拖动：等 loading 结束再下发 seek，不被静默吞掉', () async {
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await p.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/a.mp3'))]);
    await settle();
    fake.emitLoading();
    await settle();
    expect(p.processingState, ProcessingState.loading, reason: '前置: 处于 loading');

    final seekBefore = fake.seekCalls;
    final future = handler.seek(const Duration(seconds: 30));
    await settle(150);
    expect(fake.seekCalls, seekBefore, reason: 'loading 期间不得下发会被 just_audio 静默吞掉的 seek');

    fake.emitReady();
    await future;
    expect(fake.seekCalls, seekBefore + 1, reason: 'loading 结束后应真正下发 seek');
    expect(fake.lastSeekPosition, const Duration(seconds: 30));

    await handler.dispose();
    await p.dispose();
  });

  test('锁屏拖动进度走统一串行队列，不和 pause/切集交错', () async {
    PlaybackController.resetForTesting();
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await p.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/a.mp3'))]);
    await settle();

    final gate = Completer<void>();
    unawaited(PlaybackController.serialized('blocker', () async {
      await gate.future;
      return true;
    }));
    await settle(20);
    final seekBefore = fake.seekCalls;
    final future = handler.seek(const Duration(seconds: 20));
    await settle(80);
    expect(fake.seekCalls, seekBefore, reason: '统一队列被占住时不得直接下发 seek');

    gate.complete();
    await future;
    expect(fake.seekCalls, seekBefore + 1, reason: '队列放开后才真正 seek');
    expect(fake.lastSeekPosition, const Duration(seconds: 20));

    await handler.dispose();
    await p.dispose();
    PlaybackController.resetForTesting();
  });

  test('锁屏媒体条目带时长：duration 从播放器补齐（缺了它锁屏进度条 0:00 拖不动）', () async {
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await p.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/a.mp3'),
        tag: const MediaItem(id: 'w1', title: '第一集'),
      ),
    ]);
    await p.play();
    await settle();
    expect(handler.mediaItem.value?.id, 'w1');
    expect(handler.mediaItem.value?.duration, const Duration(minutes: 10),
        reason: 'iOS 的 MPMediaItemPropertyPlaybackDuration / Android 的 MediaMetadata 时长都取自这里');
    await handler.dispose();
    await p.dispose();
  });

  test('队列重建途中的内部 stop 不报 idle：按 loading 报，写锁收尾后补报 idle', () async {
    PlayerQueueCoordinator.resetForTesting();
    final p = AudioPlayer();
    final handler = EchoAudioHandler(player: p, onCommand: (_) async {});
    await p.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/a.mp3'))]);
    await settle();

    final states = <AudioProcessingState>[];
    final sub = handler.playbackState.listen((s) => states.add(s.processingState));

    final gate = Completer<void>();
    final write = PlayerQueueCoordinator.runWrite('reload', () async {
      await p.stop();
      await gate.future;
      return true;
    });
    await settle(80);
    expect(handler.playbackState.value.processingState, AudioProcessingState.loading,
        reason: '写锁内 player.stop() 的 idle 不是用户要停：报 idle 会让 audio_service 拆掉通知/MediaSession');
    expect(states, isNot(contains(AudioProcessingState.idle)));

    gate.complete();
    await write;
    await settle(80);
    expect(handler.playbackState.value.processingState, AudioProcessingState.idle,
        reason: '写锁收尾后确实停在 idle：要报回 idle，锁屏不能一直转圈');

    await sub.cancel();
    await handler.dispose();
    await p.dispose();
    PlayerQueueCoordinator.resetForTesting();
  });
}

class _HandlerJustAudioPlatform extends JustAudioPlatform {
  _HandlerPlayer? _current;
  int seekCalls = 0;
  Duration? lastSeekPosition;

  void emitCompleted() => _current?.emitCompleted();

  void emitLoading() => _current?.emitLoading();

  void emitReady() => _current?.emitReady();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = _HandlerPlayer(this, request.id);
    _current = p;
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _HandlerPlayer extends AudioPlayerPlatform {
  _HandlerPlayer(this.platform, super.id);

  final _HandlerJustAudioPlatform platform;

  static const Duration _duration = Duration(minutes: 10);

  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _currentIndex = 0;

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
      currentIndex: _currentIndex,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  void emitCompleted() => _emit(ProcessingStateMessage.completed, _duration);

  void emitLoading() => _emit(ProcessingStateMessage.loading, Duration.zero);

  void emitReady() => _emit(ProcessingStateMessage.ready, Duration.zero);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _currentIndex = request.initialIndex ?? 0;
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    // 模拟真实播放：play 后进度开始推进（切集出声验收要求目标集进度 > 0）。
    _emit(ProcessingStateMessage.ready, const Duration(milliseconds: 500));
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seekCalls++;
    platform.lastSeekPosition = request.position;
    _currentIndex = request.index ?? _currentIndex;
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
