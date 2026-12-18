import 'dart:async';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 回归：just_audio 播完一整本后 `playing` 仍为 true、`play()` 直接返回不重启。
///
/// 真机表现：从文件夹视图播完一本书（或一集）后，回书架再点播放没反应——
/// 新队列装进去了但不出声，播放键还停在「暂停」图标上。
/// 这里锁两件事：
/// 1. `WebDavPlayback.play` 在 completed 状态下必须先清零播放态，新队列才会真正开播；
/// 2. 播放条在 completed 时点播放键要回卷重播，不能走 pause 分支。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 必须在任何代码第一次碰 player 之前换上假平台。
  final fake = _RecordingJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  const bookA = '/dav/书一';
  const bookB = '/dav/书二';
  const config = WebDavConfig(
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

  Future<void> settle([int milliseconds = 80]) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      // 自动缓存/听完清理都关掉：本测试不碰网络与缓存目录。
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_replay_test_').path;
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

  test('播完一整本后再载入另一本：新队列必须自己开播，而不是装好却不出声', () async {
    final first = await WebDavPlayback.play(
      config: config,
      bookPath: bookA,
      bookName: '书一',
      audioFiles: filesOf(bookA),
    );
    expect(first, WebDavPlayResult.ok);
    await settle();
    expect(fake.playCalls, 1, reason: '第一本书开播应发出一次 play');

    // 播到末尾：just_audio 的语义是 processingState=completed、playing 仍为 true。
    fake.emitCompleted();
    await settle();
    expect(player.processingState, ProcessingState.completed);
    expect(player.playing, isTrue, reason: '前置: just_audio 播完后 playing 不会自动变 false');

    final second = await WebDavPlayback.play(
      config: config,
      bookPath: bookB,
      bookName: '书二',
      audioFiles: filesOf(bookB),
    );
    expect(second, WebDavPlayResult.ok);
    await settle();
    expect(fake.pauseCalls, greaterThanOrEqualTo(1), reason: '载入前应先清掉 completed 的播放态');
    expect(fake.playCalls, 2, reason: '播完后载入的新队列必须真正开始播（completed 时 play() 是空操作）');
  });

  testWidgets('迷你播放条：播完后点播放键回卷重播，而不是只 pause', (tester) async {
    await tester.runAsync(() async {
      await player.setAudioSources([
        AudioSource.uri(
          Uri.parse('https://example.com/书/01.mp3'),
          tag: const MediaItem(id: 'ep1', album: '书一', title: '01'),
        ),
      ]);
      unawaited(player.play());
      // 组件测试的假时钟不会推进真实 Future.delayed，必须用 runAsync 等真实异步。
      await settle();
    });
    fake.emitCompleted();
    await tester.runAsync(() => settle());
    expect(player.processingState, ProcessingState.completed);
    final pauseBefore = fake.pauseCalls;
    final seekBefore = fake.seekCalls;

    await tester.pumpWidget(GetMaterialApp(
      home: const Scaffold(body: SizedBox.expand(), bottomNavigationBar: WebDavMiniPlayer()),
    ));
    await tester.pump();
    // 播完后图标应显示「播放」而不是「暂停」，点它就是从头重播。
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget, reason: 'completed 时播放键不应显示为暂停');
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await tester.runAsync(() => settle());
    await tester.pump();

    expect(fake.pauseCalls, pauseBefore, reason: '播完后点播放键不应走 pause 分支');
    expect(fake.seekCalls, greaterThan(seekBefore), reason: '应 seek 回起点触发重播');
  });

  test('断网时当前集有缓存：切到本地缓存队列继续，不再等网络', () async {
    const book = '/dav/离线书';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];

    // 只缓存第一集：在线时第二集是远程源。
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(<int>[1, 2, 3]);

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '离线书',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    final onlineUris = _urisIn(fake.loadSourceMaps.last);
    expect(onlineUris.any((uri) => uri.startsWith('file:')), isTrue);
    expect(onlineUris.any((uri) => uri.startsWith('http')), isTrue);

    WebDavNetwork.status.value = WebDavNetworkType.offline;
    // 断网重装是异步链（状态监听 → 降级到缓存 → 重新装队列）：慢 CI 上固定
    // 250ms 可能跑不完；轮询等真实信号，最长 20 秒（macOS runner 高负载时
    // 5 秒仍可能不够，实测偶发只完成 1 次 load）。
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (fake.loadSourceMaps.length <= 1 && DateTime.now().isBefore(deadline)) {
      await settle(100);
    }

    expect(fake.loadSourceMaps.length, greaterThan(1), reason: '断网后应重新装本地缓存队列');
    final offlineUris = _urisIn(fake.loadSourceMaps.last);
    expect(offlineUris, hasLength(1), reason: '缓存里只有第一集');
    expect(offlineUris.single.startsWith('file:'), isTrue, reason: '必须用本地文件，不能继续走 http');
  });
}

/// 从 just_audio 的 source map 里递归收集 uri（file:// 或 http://）。
List<String> _urisIn(Object? node) {
  final result = <String>[];
  void visit(Object? value) {
    if (value is Map) {
      final uri = value['uri'];
      if (uri is String) result.add(uri);
      for (final child in value.values) {
        visit(child);
      }
    } else if (value is List) {
      for (final child in value) {
        visit(child);
      }
    }
  }

  visit(node);
  return result;
}

// ------------------------------------------------------------------ 假音频平台

class _RecordingJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  int seekCalls = 0;
  int loadCalls = 0;
  final List<Map<dynamic, dynamic>> loadSourceMaps = [];
  _RecordingPlayer? _current;

  void resetCounters() {
    playCalls = 0;
    pauseCalls = 0;
    seekCalls = 0;
    loadCalls = 0;
    loadSourceMaps.clear();
  }

  void emitCompleted() => _current?.emitCompleted();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final playerPlatform = _RecordingPlayer(this, request.id);
    _current = playerPlatform;
    return playerPlatform;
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

  void emitCompleted() => _emit(ProcessingStateMessage.completed, _duration);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    platform.loadSourceMaps.add(request.audioSourceMessage.toMap());
    _emit(ProcessingStateMessage.ready, Duration.zero, index: request.initialIndex);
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
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
