import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/player_queue_sheet.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放列表面板布局回归：行高是固定 itemExtent（定位滚动依赖它），
/// 但两行文字（标题 + 专辑）在系统最大字号下会超过固定行高而溢出。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  JustAudioPlatform.instance = _FakeJustAudioPlatform();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    if (PlayerUtils.getCurrentMediaItem() == null) {
      await player.setAudioSources([
        for (var i = 0; i < 6; i++)
          AudioSource.uri(
            Uri.parse('https://example.com/book/0$i.mp3'),
            tag: MediaItem(
              id: 'ep$i',
              album: '测试书',
              title: '第 $i 集 标题很长很长很长很长很长很长',
            ),
          ),
      ]);
    }
  });

  Future<void> pumpSheet(WidgetTester tester, {required double textScale}) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: const Scaffold(body: PlayerQueueSheet()),
      ),
    );
    await tester.pump();
  }

  testWidgets('系统最大字号 2.0x 下队列行不溢出', (tester) async {
    tester.view.physicalSize = const Size(430 * 3, 932 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await pumpSheet(tester, textScale: 2.0);
    expect(
      tester.takeException(),
      isNull,
      reason: '固定行高在大字号下必须跟着放大，否则两行文字会溢出',
    );
    // 行内容仍然渲染出来（不是被裁成空白）。
    expect(find.text('第 0 集 标题很长很长很长很长很长很长'), findsOneWidget);
  });

  testWidgets('默认字号下队列行正常渲染', (tester) async {
    tester.view.physicalSize = const Size(430 * 3, 932 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await pumpSheet(tester, textScale: 1.0);
    expect(tester.takeException(), isNull);
    expect(find.text('第 0 集 标题很长很长很长很长很长很长'), findsOneWidget);
  });
}

class _FakeJustAudioPlatform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _FakePlayerPlatform(request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

/// 不出声的播放器：所有调用直接成功，载入后广播一次 ready。
class _FakePlayerPlatform extends AudioPlayerPlatform {
  _FakePlayerPlatform(super.id);

  static const Duration _duration = Duration(minutes: 20);
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updatePosition: Duration.zero,
        updateTime: DateTime.now(),
        bufferedPosition: _duration,
        icyMetadata: null,
        duration: _duration,
        currentIndex: request.initialIndex ?? 0,
        androidAudioSessionId: null,
        errorCode: null,
        errorMessage: null,
      ),
    );
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async => SetSpeedResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async => SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(SetShuffleOrderRequest request) async =>
      SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
        SetAutomaticallyWaitsToMinimizeStallingRequest request,
      ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
