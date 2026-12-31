import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show AudioSource, ProcessingState;
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 部分播放列表升级为完整列表的竞态回归（T029/T030，D12）：
/// * flush 期间切书：旧升级必须作废，不能覆盖新书；
/// * flush 期间暂停：升级后不能抢着自动播放；
/// * flush 期间切集：升级要保留切换后的当前集与位置；
/// * 升级后使用最新 playlist.files（数量/路径/ETag/partial），不是旧的 _files。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _UpgradeJustAudioPlatform();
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

  const bookA = '/dav/upgrade-A';
  const bookB = '/dav/upgrade-B';

  List<WebDavEntry> entriesOf(String book, int count, {String etagPrefix = '"v1-'}) => [
        for (var i = 0; i < count; i++)
          WebDavEntry.under(
            book,
            '${(i + 1).toString().padLeft(2, '0')}.mp3',
            size: 1024,
            etag: '$etagPrefix$i"',
          ),
      ];

  Future<void> settle([int milliseconds = 120]) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  Future<void> waitUntil(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('waitUntil timed out');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': false,
      }),
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavPlayback.resetNetworkWatcherForTesting();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_upgrade_test_').path;
    WebDavDirCache.clear();
    fake.reset();
  });

  tearDown(() async {
    WebDavPlayback.resetNetworkWatcherForTesting();
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
    WebDavDirCache.clear();
    fake.reset();
  });

  Future<void> startPartial(String book) async {
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: book,
      audioFiles: entriesOf(book, 2),
      autoPlay: false,
      partialList: true,
    );
    expect(result, WebDavPlayResult.ok);
    expect(WebDavPlayback.partialForTesting, isTrue);
  }

  void seedFullList(String book, {int count = 4, String etagPrefix = '"v1-'}) {
    WebDavDirCache.put(WebDavApi(config), book, entriesOf(book, count, etagPrefix: etagPrefix));
  }

  test('升级使用最新 playlist.files：路径/数量/ETag/partial 全部更新', () async {
    await startPartial(bookA);
    seedFullList(bookA);
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => !WebDavPlayback.partialForTesting);

    final now = WebDavPlayback.nowPlaying();
    expect(now, isNotNull);
    expect(now!.fileCount, 4);
    expect(now.partial, isFalse);
    expect(now.filePath, '01.mp3');
    expect(WebDavPlayback.filesForTesting.map((e) => e.name), ['01.mp3', '02.mp3', '03.mp3', '04.mp3']);
    expect(WebDavPlayback.filesForTesting.every((e) => e.etag.startsWith('"v1-')), isTrue,
        reason: '升级后媒体条目要来自最新 playlist.files');
    expect(WebDavPlayback.currentItem?.extras?['webdavPartial'], isFalse);
  });

  test('partial 队列 completed 时升级：从下一集起播，不能重载回本集末尾', () async {
    const book = '/dav/upgrade-at-completed';
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: book,
      audioFiles: entriesOf(book, 1),
      autoPlay: false,
      partialList: true,
    );
    expect(result, WebDavPlayResult.ok);
    seedFullList(book, count: 4);

    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed);
    WebDavPlayback.trackState(player.playerState);

    // 网络回来触发 partial 升级；此时播放器正停在 completed，必须从下一集起播。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => !WebDavPlayback.partialForTesting);
    await settle(200);

    expect(player.currentIndex, 1, reason: '升级不能把同一集重载到末尾');
    expect(WebDavPlayback.filesForTesting, hasLength(4));
    expect(fake.playCalls, greaterThan(0), reason: '升级后必须真正起播下一集');
  });

  test('partial 队列临近结尾时网络恢复：不重载当前集，播完后从下一集起播', () async {
    const book = '/dav/upgrade-near-end';
    await startPartial(book);
    seedFullList(book, count: 4);
    fake.emitPosition(const Duration(minutes: 19, seconds: 50));
    await settle();
    final loadsBefore = fake.loadCalls;

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await settle(250);
    expect(fake.loadCalls, loadsBefore, reason: '本集只剩十几秒：升级不能重载当前集');
    expect(WebDavPlayback.partialForTesting, isTrue);

    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed);
    WebDavPlayback.trackState(player.playerState);
    await settle(200);

    expect(player.currentIndex, 1, reason: '播完后仍应从下一集起播');
    expect(fake.playCalls, greaterThan(0), reason: '下一集必须真正起播');
  });

  test('completed 与升级载入并发：载入结束仍补切下一集', () async {
    const book = '/dav/upgrade-completed-during-load';
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: book,
      audioFiles: entriesOf(book, 1),
      autoPlay: false,
      partialList: true,
    );
    expect(result, WebDavPlayResult.ok);
    seedFullList(book, count: 4);

    final loadsBefore = fake.loadCalls;
    fake.loadGate = Completer<void>();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => fake.loadCalls > loadsBefore);
    await settle();

    // 升级重载还在路上时本集播完：_loading 会挡住当场切集，载入结束必须补上。
    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed);
    WebDavPlayback.trackState(player.playerState);

    fake.loadGate!.complete();
    fake.loadGate = null;
    await waitUntil(() => !WebDavPlayback.partialForTesting);
    await waitUntil(() => player.currentIndex == 1);
    await settle(200);

    expect(player.currentIndex, 1, reason: '载入期间的 completed 不能被吞掉');
    expect(WebDavPlayback.filesForTesting, hasLength(4));
  });

  test('平台清空当前队列（extras 为空）时 partial 升级仍能继续', () async {
    const book = '/dav/upgrade-empty-extras';
    await startPartial(book);
    // 模拟 iOS 出错后平台把队列 removeAll：currentSource 没 tag，extras 全空。
    await player.setAudioSources([
      AudioSource.uri(Uri.parse('https://example.com/no-tag.mp3')),
    ]);
    await settle();
    expect(WebDavPlayback.nowPlaying(), isNull, reason: '前置：平台队列已无 WebDAV tag');

    seedFullList(book, count: 4);
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => !WebDavPlayback.partialForTesting);

    expect(WebDavPlayback.filesForTesting, hasLength(4), reason: '应换回完整清单，而不是因为拿不到 extras 放弃');
    expect(player.currentIndex, 0);
  });

  test('flush 期间切书：旧升级作废，不覆盖新书', () async {
    await startPartial(bookA);
    seedFullList(bookA);
    final entered = Completer<void>();
    final gate = Completer<void>();
    WebDavPlayback.flushHook = () async {
      if (!entered.isCompleted) entered.complete();
      await gate.future;
    };
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await entered.future.timeout(const Duration(seconds: 5));

    // flush 卡住时用户切到 B：B 应立刻成为当前书。
    final bResult = await WebDavPlayback.play(
      config: config,
      bookPath: bookB,
      bookName: bookB,
      audioFiles: entriesOf(bookB, 3),
      autoPlay: false,
    );
    expect(bResult, WebDavPlayResult.ok);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);

    gate.complete();
    await settle(200);
    expect(WebDavPlayback.nowPlaying()?.bookPath, bookB, reason: '旧书的升级任务不能覆盖新书');
    expect(WebDavPlayback.filesForTesting.length, 3);
  });

  test('flush 期间暂停：升级后保持暂停，不自动播放', () async {
    await startPartial(bookA);
    seedFullList(bookA);
    final entered = Completer<void>();
    final gate = Completer<void>();
    WebDavPlayback.flushHook = () async {
      if (!entered.isCompleted) entered.complete();
      await gate.future;
    };
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await entered.future.timeout(const Duration(seconds: 5));

    await player.pause();
    WebDavPlayback.trackState(player.playerState);
    final playsBefore = fake.playCalls;
    gate.complete();
    await waitUntil(() => !WebDavPlayback.partialForTesting);
    await settle();
    expect(fake.playCalls, playsBefore, reason: '用户已暂停，升级后不能自动播放');
  });

  test('flush 期间切集：升级保留切换后的当前集', () async {
    await startPartial(bookA);
    seedFullList(bookA);
    final entered = Completer<void>();
    final gate = Completer<void>();
    WebDavPlayback.flushHook = () async {
      if (!entered.isCompleted) entered.complete();
      await gate.future;
    };
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await entered.future.timeout(const Duration(seconds: 5));

    // flush 卡住时用户切到第二集：升级后必须停在这一集，不能跳回第一集。
    expect(await WebDavPlayback.seekTo(1), isTrue);
    expect(WebDavPlayback.nowPlaying()?.filePath, '02.mp3');
    gate.complete();
    await waitUntil(() => !WebDavPlayback.partialForTesting);
    expect(WebDavPlayback.nowPlaying()?.filePath, '02.mp3');
    expect(WebDavPlayback.nowPlaying()?.fileIndex, 1);
  });

  test('ETag 更新后升级：新清单版本进入后续播放元数据', () async {
    await startPartial(bookA);
    // 服务器内容更新：完整清单的 ETag 是新版本。
    seedFullList(bookA, etagPrefix: '"v2-');
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => !WebDavPlayback.partialForTesting);

    expect(WebDavPlayback.filesForTesting.every((e) => e.etag.startsWith('"v2-')), isTrue);
    expect(WebDavPlayback.currentItem?.extras?['webdavFilePath'], '01.mp3');
    expect(WebDavPlayback.currentItem?.extras?['webdavFileCount'], 4);
  });
}

class _UpgradeJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  int seekCalls = 0;
  int loadCalls = 0;
  _UpgradePlayer? _current;
  Completer<void>? loadGate;

  void emitCompleted({int? index}) => _current?.emitCompleted(index: index);

  void emitPosition(Duration position, {int? index}) => _current?.emitPosition(position, index: index);

  void reset() {
    playCalls = 0;
    pauseCalls = 0;
    seekCalls = 0;
    loadCalls = 0;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = _UpgradePlayer(this, request.id);
    _current = player;
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _UpgradePlayer extends AudioPlayerPlatform {
  _UpgradePlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _UpgradeJustAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _index = 0;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void emitCompleted({int? index}) => _emit(ProcessingStateMessage.completed, _duration, index: index ?? _index);

  void emitPosition(Duration position, {int? index}) =>
      _emit(ProcessingStateMessage.ready, position, index: index ?? _index);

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
    platform.loadCalls++;
    _index = request.initialIndex ?? 0;
    final gate = platform.loadGate;
    if (gate != null) await gate.future;
    _emit(ProcessingStateMessage.ready, request.initialPosition ?? Duration.zero, index: _index);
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
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seekCalls++;
    if (request.index != null) _index = request.index!;
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero, index: _index);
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
