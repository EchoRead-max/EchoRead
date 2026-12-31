import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 百度离线冷启：只用有本地缓存的集建临时队列，上次那集没缓存就退回第一个
/// 缓存集；网络恢复后按 fsId 找回当前集、升级回完整队列。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _FakePlatform();
  JustAudioPlatform.instance = fake;

  const folder = '/听书/离线书';
  late Directory temp;
  late HttpServer dlinkServer;
  final bodies = <String, Uint8List>{};
  final dlinkByFs = <int, String>{};

  Uint8List bodyOf(int i) {
    final key = 'b$i.mp3';
    return bodies.putIfAbsent(
      key,
      () => Uint8List.fromList(List<int>.generate(64 * 1024, (n) => (n + i * 31) & 0xFF)),
    );
  }

  BaiduEntry entryOf(int i) {
    final body = bodyOf(i);
    final name = 'b$i.mp3';
    final fsId = 5000 + i;
    dlinkByFs[fsId] = name;
    return BaiduEntry(
      fsId: fsId,
      path: '$folder/$name',
      name: name,
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
  }

  final entries = [for (var i = 0; i < 3; i++) entryOf(i)];

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    BaiduStore.resetForTesting();
    await BaiduStore.saveTokens(
      const BaiduTokens(
        accessToken: 'at.live',
        refreshToken: 'rt.live',
        expiresInSeconds: 30 * 24 * 3600,
        scope: 'basic,netdisk',
      ),
      issuedAt: DateTime.now(),
    );
    BaiduPlayback.resetForTesting();
    BaiduCacheManager.instance.resetForTesting();

    temp = await Directory.systemTemp.createTemp('baidu_offline_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');

    bodies.clear();
    dlinkByFs.clear();
    dlinkServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dlinkServer.listen((request) async {
      final name = request.uri.path.substring(1);
      final body = bodies[name];
      final response = request.response;
      if (body == null) {
        response.statusCode = 404;
        await response.close();
        return;
      }
      response.headers.set('content-type', 'audio/mpeg');
      response.statusCode = 200;
      response.contentLength = body.length;
      response.add(body);
      await response.close();
    });
    BaiduPanApi.httpGetJson = (url) async {
      final fsids = Uri.parse(url).queryParameters['fsids'] ?? '[]';
      final fsId = int.parse(RegExp(r'\d+').firstMatch(fsids)?.group(0) ?? '0');
      final name = dlinkByFs[fsId];
      if (name == null) throw StateError('未知 fsId: $fsId');
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {'fs_id': fsId, 'dlink': 'http://127.0.0.1:${dlinkServer.port}/$name'},
        ],
      };
    };

    // 清掉播放器里的上一个音源，避免 resume 的「已有别的源占住」守卫误判。
    await player.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/blank.mp3'))]);
    fake.reset();
  });

  tearDown(() async {
    BaiduPlayback.resetForTesting();
    BaiduCacheManager.instance.resetForTesting();
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await dlinkServer.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<void> cacheOnly(List<int> indexes) async {
    for (final i in indexes) {
      expect(await BaiduCacheManager.instance.cacheOne(folder, entryOf(i)), isTrue);
    }
  }

  test('离线冷启：上次那集没缓存 → 用缓存子集，从第一个缓存集开始', () async {
    await cacheOnly([0, 2]);
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1);
    WebDavNetwork.status.value = WebDavNetworkType.offline;

    final ok = await BaiduPlayback.resumeLastOnLaunch(autoPlay: false);

    expect(ok, isTrue);
    expect(BaiduPlayback.partialForTesting, isTrue);
    expect(player.sequenceState.sequence.length, 2, reason: '只装真能播的集');
    expect(player.currentIndex, 0, reason: '当前集没缓存：安全退回第一个缓存集');
  });

  test('离线冷启：上次那集有缓存 → 从它开始', () async {
    await cacheOnly([1, 2]);
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1);
    WebDavNetwork.status.value = WebDavNetworkType.offline;

    final ok = await BaiduPlayback.resumeLastOnLaunch(autoPlay: false);

    expect(ok, isTrue);
    expect(BaiduPlayback.partialForTesting, isTrue);
    expect(player.sequenceState.sequence.length, 2);
    expect(player.currentIndex, 0, reason: '子集里 b1 排第一');
    expect(fake.lastLoadInitialIndex, 0);
  });

  test('离线冷启：一集都没缓存 → 不装队列，等网', () async {
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1);
    WebDavNetwork.status.value = WebDavNetworkType.offline;

    final ok = await BaiduPlayback.resumeLastOnLaunch(autoPlay: false);

    expect(ok, isFalse);
    expect(BaiduPlayback.partialForTesting, isFalse);
  });

  test('网络恢复：缓存子集升级回完整队列，保持当前集', () async {
    await cacheOnly([0, 2]);
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1);
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    expect(await BaiduPlayback.resumeLastOnLaunch(autoPlay: false), isTrue);
    expect(player.sequenceState.sequence.length, 2);
    expect(player.currentIndex, 0);

    BaiduPlayback.init(); // 网络监听（幂等）
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(BaiduPlayback.partialForTesting, isFalse);
    expect(player.sequenceState.sequence.length, 3, reason: '升级回完整队列');
    expect(player.currentIndex, 0, reason: '当前集按 fsId 找回，不乱跳');
    expect(BaiduPlayback.queueLengthForTesting, 3);
  });

  test('队列写锁：并发装载按序执行，后发起的换书不被先发起的旧队列覆盖', () async {
    final order = <String>[];
    final slow = BaiduPlayback.runQueueWrite(() async {
      order.add('slow-start');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      order.add('slow-end');
      return 'old';
    });
    // 等慢任务已进入临界区，再发起新任务；锁必须让新任务排在后面。
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final fast = BaiduPlayback.runQueueWrite(() async {
      order.add('fast-start');
      order.add('fast-end');
      return 'new';
    });
    final results = await Future.wait([slow, fast]);
    expect(results, ['old', 'new']);
    expect(order, ['slow-start', 'slow-end', 'fast-start', 'fast-end']);
  });

  test('换集后立即允许落盘位置，不被上次的 5 秒节流挡住', () async {
    await player.setAudioSources([
      BaiduStreamAudioSource(fsId: entries[0].fsId, path: entries[0].path, name: entries[0].name, size: entries[0].size),
    ]);
    BaiduPlayback.rememberQueue(folder, entries);
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 0, position: const Duration(seconds: 3));
    BaiduPlayback.saveProgress(force: true);
    final prefs = SPUtils.prefs!;
    final payload = jsonDecode(prefs.getString('baidu_last_playing')!) as Map<String, dynamic>;
    payload['positionMs'] = -1;
    await prefs.setString('baidu_last_playing', jsonEncode(payload));

    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1);
    BaiduPlayback.saveProgress();
    final after = jsonDecode(prefs.getString('baidu_last_playing')!) as Map<String, dynamic>;
    expect(after['positionMs'], isNot(-1), reason: '换集后应立刻刷新位置，而不是被上一集的节流挡住');
  });

  test('缓存页离线点播缓存子集：partial 标记不丢，回网按在线清单升级回整本', () async {
    await cacheOnly([0, 2]);
    // 在线列目录（升级时现取权威清单用）+ 下载直链沿用 setUp 的桩。
    BaiduPanApi.httpGetJson = (url) async {
      final uri = Uri.parse(url);
      if (uri.queryParameters['method'] == 'list') {
        return <String, dynamic>{
          'errno': 0,
          'list': [
            for (final e in entries)
              {
                'fs_id': e.fsId,
                'path': e.path,
                'server_filename': e.name,
                'isdir': 0,
                'size': e.size,
              },
          ],
        };
      }
      final fsidsRaw = uri.queryParameters['fsids'] ?? '[]';
      final fsId = int.parse(RegExp(r'\d+').firstMatch(fsidsRaw)?.group(0) ?? '0');
      final name = dlinkByFs[fsId];
      if (name == null) throw StateError('未知 fsId: $fsId');
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {'fs_id': fsId, 'dlink': 'http://127.0.0.1:${dlinkServer.port}/$name'},
        ],
      };
    };

    WebDavNetwork.status.value = WebDavNetworkType.offline;
    // 模拟缓存页在离线时把「已缓存子集」交给 playQueue（data.partial = true）。
    final subset = [entries[0], entries[2]];
    final ok = await BaiduPlayback.playQueue(folderPath: folder, audio: subset, index: 0, partial: true);
    expect(ok, isTrue);
    expect(BaiduPlayback.partialForTesting, isTrue, reason: '缓存子集起播必须保留 partial 标记');
    expect(player.sequenceState.sequence.length, 2);
    expect(SPUtils.prefs!.getString('baidu_last_playing'), isNull,
        reason: '缓存子集不写「上次在听」：子集下标与完整队列无关，写了会把完整快照覆盖成只剩缓存的那几集');

    // 回网：这条路径没有全本快照 → 现取在线目录清单，按 fsId 找回当前集升级回整本。
    BaiduPlayback.init();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (BaiduPlayback.partialForTesting && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(BaiduPlayback.partialForTesting, isFalse, reason: '回网后应升级回完整队列');
    expect(player.sequenceState.sequence.length, 3, reason: '完整清单 3 集');
    expect(player.currentIndex, 0, reason: '按 fsId 找回当前集');
    final saved = SPUtils.prefs!.getString('baidu_last_playing');
    expect(saved, isNotNull, reason: '升级成整本后恢复写「上次在听」');
  });

  test('百度进度恢复：冷启按上次保存的秒数续播；离线退回别的集时从 0 秒开始', () async {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    BaiduPlayback.saveLastPlaying(
      folderPath: folder,
      entries: entries,
      index: 1,
      position: const Duration(seconds: 12, milliseconds: 500),
    );
    fake.reset();
    expect(await BaiduPlayback.resumeLastOnLaunch(autoPlay: false), isTrue);
    expect(fake.lastLoadInitialIndex, 1);
    expect(fake.lastLoadInitialPosition, const Duration(seconds: 12, milliseconds: 500));

    // 离线时只缓存了第 0 集，上次听的是第 1 集：退回第 0 集必须从 0 秒起播。
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');
    await cacheOnly([0]);
    BaiduPlayback.saveLastPlaying(folderPath: folder, entries: entries, index: 1,
        position: const Duration(seconds: 12, milliseconds: 500));
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    await player.setAudioSources([AudioSource.uri(Uri.parse('https://example.com/blank.mp3'))]);
    fake.reset();
    expect(await BaiduPlayback.resumeLastOnLaunch(autoPlay: false), isTrue);
    expect(fake.lastLoadInitialIndex, 0);
    expect(fake.lastLoadInitialPosition, Duration.zero);
  });
}

class _FakePlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  int? lastLoadInitialIndex;
  Duration? lastLoadInitialPosition;

  void reset() {
    playCalls = 0;
    pauseCalls = 0;
    lastLoadInitialIndex = null;
    lastLoadInitialPosition = null;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _FakePlayer(this, request.id);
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

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _currentIndex = request.initialIndex ?? 0;
    platform.lastLoadInitialIndex = _currentIndex;
    platform.lastLoadInitialPosition = request.initialPosition;
    _emit(ProcessingStateMessage.ready, request.initialPosition ?? Duration.zero, index: _currentIndex);
    return LoadResponse(duration: const Duration(minutes: 20));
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
