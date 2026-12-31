import 'dart:async';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_folder_browse_page.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 文件夹视图面包屑布局回归：面包屑是横向可滚的一行，文字随系统字号放大后
/// 不能被固定行高挤爆。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  JustAudioPlatform.instance = _FakeJustAudioPlatform();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  WebDavConfig config() => WebDavConfig(
        scheme: WebDavConfig.schemeHttp,
        host: '127.0.0.1',
        // 关着的端口：列目录立刻失败，页面停在错误态——面包屑照样要渲染。
        port: 1,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: true,
      );

  Future<void> pumpPage(WidgetTester tester, {required double textScale}) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: WebDavFolderBrowsePage(
            config: config(),
            initialPath: '/有声书/第一季/很长很长的目录名字',
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('系统最大字号 2.0x 下面包屑不溢出', (tester) async {
    tester.view.physicalSize = const Size(430 * 3, 932 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await pumpPage(tester, textScale: 2.0);
    expect(
      tester.takeException(),
      isNull,
      reason: '面包屑行高必须跟着字号放大，不能固定 34',
    );
  });

  testWidgets('默认字号下面包屑正常渲染', (tester) async {
    tester.view.physicalSize = const Size(430 * 3, 932 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await pumpPage(tester, textScale: 1.0);
    expect(tester.takeException(), isNull);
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
