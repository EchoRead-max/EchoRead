import 'dart:async';
import 'dart:io';

import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_audio_scan.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_silence_skipper.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/main.dart' show player;
import 'package:flutter_test/flutter_test.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 2026-12-28 第二轮深度审计的三个批次回归：
///
/// P0-1：`player.stop()` 的 Future 超时不等于原生操作取消。旧代码超时后照样
///       `setAudioSources()`，新队列装好之后那条 stop 才落地 → 新集显示在播、
///       实际被停成 idle（无声）。现在 stop 记进账本，没等到平台回话就不许装队列。
/// P0-2：WebDAV 与百度各锁各的，改的却是同一个全局 AudioPlayer → 跨源顶队列。
///       现在共用 PlayerQueueCoordinator.runWrite 一把全局锁（FIFO）。
/// P1  ：静音跳转直接 player.seek()，绕过统一播放器控制器 → 与切集 seek 交错。
///       现在走 PlaybackController.serialized，并在执行时核对「还是算它的那一集」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _QueueTestPlatform();
  JustAudioPlatform.instance = fake;

  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  const bookA = '/dav/A';
  const bookB = '/dav/B';

  List<WebDavEntry> filesOf(String book) => [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '02.mp3', size: 100),
      ];

  Future<void> settle([int milliseconds = 60]) => Future<void>.delayed(Duration(milliseconds: milliseconds));

  Future<WebDavPlayResult> play(String book, {bool autoPlay = true}) => WebDavPlayback.play(
        config: config,
        bookPath: book,
        bookName: book,
        audioFiles: filesOf(book),
        autoPlay: autoPlay,
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_queue_test_').path;
    fake.reset();
    PlaybackController.resetForTesting();
    PlayerQueueCoordinator.resetForTesting();
    // 超时压力测试：把「等平台回话」的默认时限调小，测试不用等 5 秒。
    PlayerQueueCoordinator.stopConfirmTimeout = const Duration(milliseconds: 250);
  });

  tearDown(() async {
    fake.reset();
    PlaybackController.resetForTesting();
    PlayerQueueCoordinator.resetForTesting();
    WebDavSilenceSkipper.resetRuntime();
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('P0-1：stop 超时后不得继续装新队列', () {
    test('stop 没被平台确认 → 拒绝 setAudioSources，返回 failed', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      final loadsAfterA = fake.loadCalls;
      expect(loadsAfterA, greaterThan(0));

      fake.hangStop();
      final result = await play(bookB);
      expect(result, WebDavPlayResult.failed, reason: 'stop 没确认就不能报成功');
      expect(fake.loadCalls, loadsAfterA, reason: '旧 stop 还在途时绝不能 setAudioSources');
      expect(PlayerQueueCoordinator.hasPendingNativeStop, isTrue, reason: '超时只是没回话，stop 仍挂账');
    });

    test('旧 stop 迟到落地时没有任何新队列会被它停掉；平台回话后才恢复正常', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      final loadsAfterA = fake.loadCalls;

      fake.hangStop();
      expect(await play(bookB), WebDavPlayResult.failed);
      // 挂账期间再点一次：仍然拒绝，不叠装队列。
      expect(await play(bookB), WebDavPlayResult.failed);
      expect(fake.loadCalls, loadsAfterA);

      // 平台迟到回话：那条 stop 现在才真的落地。
      fake.releaseStop();
      await settle(120);
      expect(PlayerQueueCoordinator.hasPendingNativeStop, isFalse, reason: '平台回话后应销账');
      expect(fake.loadCalls, loadsAfterA, reason: '迟到的 stop 落地时没有新队列可被它停掉');
      expect(WebDavPlayback.nowPlaying()?.bookPath, isNot(bookB), reason: 'B 必须没有被「装好又被停掉」');

      // 确认干净之后：切书恢复正常。
      expect(await play(bookB), WebDavPlayResult.ok);
      expect(WebDavPlayback.nowPlaying()?.bookPath, bookB);
    });

    test('等不到回话的 stop 会让后面的队列请求一直拒绝（不会盲目放行）', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      fake.hangStop();
      final before = fake.loadCalls;
      for (var i = 0; i < 3; i++) {
        expect(await play(bookB), WebDavPlayResult.failed, reason: '第 ${i + 1} 次仍应拒绝');
      }
      expect(fake.loadCalls, before);
      expect(PlayerQueueCoordinator.hasPendingNativeStop, isTrue);
    });
  });

  group('P0-2：全局队列写锁（跨音源）', () {
    test('WebDAV 装载持锁期间，百度队列写排在后面（不交错）', () async {
      fake.loadDelay = const Duration(milliseconds: 250);
      final a = play(bookA);
      await settle(40);
      expect(PlayerQueueCoordinator.busy, isTrue, reason: '前置：WebDAV 正在持锁装载');

      var baiduRan = false;
      final baiduWrite = BaiduPlayback.runQueueWrite(() async {
        baiduRan = true;
        return 'done';
      });
      await settle(80);
      expect(baiduRan, isFalse, reason: 'WebDAV 还持锁，百度不得开始写队列');

      expect(await a, WebDavPlayResult.ok);
      expect(await baiduWrite, 'done');
      expect(baiduRan, isTrue, reason: '锁放开后百度写队列才执行');
    });

    test('全局锁 FIFO：后叫号的请求后执行（最新意图生效）', () async {
      final order = <String>[];
      final first = PlayerQueueCoordinator.runWrite('a', () async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        order.add('first');
        return 1;
      });
      final second = PlayerQueueCoordinator.runWrite('b', () async {
        order.add('second');
        return 2;
      });
      expect(await Future.wait([first, second]), [1, 2]);
      expect(order, ['first', 'second']);
    });

    test('播放控制命令与队列写共用同一条 FIFO：写锁未释放前命令不能插队', () async {
      final order = <String>[];
      final gate = Completer<void>();
      final write = PlayerQueueCoordinator.runWrite('w', () async {
        order.add('write-start');
        await gate.future;
        order.add('write-end');
        return 1;
      });
      final cmd = PlayerQueueCoordinator.runCommand('pause', () async {
        order.add('cmd');
        return true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(order, ['write-start'], reason: '写锁还在执行时控制命令不得插进原生播放器');
      gate.complete();
      expect(await write, 1);
      expect(await cmd, isTrue);
      expect(order, ['write-start', 'write-end', 'cmd']);
    });

    test('队列请求序号：每排一次写请求 +1，长任务可以据此让位', () async {
      final e0 = PlayerQueueCoordinator.epoch;
      final pending = PlayerQueueCoordinator.runWrite('a', () async => true);
      await pending;
      final e1 = PlayerQueueCoordinator.epoch;
      expect(e1, greaterThan(e0));
    });

    test('上一个源的 stop 没确认：百度队列写被拒绝（不叠装队列）', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      fake.hangStop();
      final confirmed =
          await PlayerQueueCoordinator.stopOnInterrupt(timeout: const Duration(milliseconds: 60));
      expect(confirmed, isFalse);
      expect(PlayerQueueCoordinator.hasPendingNativeStop, isTrue);

      await expectLater(
        BaiduPlayback.runQueueWrite(() async => true),
        throwsA(isA<PlayerQueueBusyException>()),
        reason: 'stop 还在途时百度不得往同一个播放器里装新队列',
      );
      fake.releaseStop();
      await settle(120);
      expect(PlayerQueueCoordinator.hasPendingNativeStop, isFalse);
      expect(await BaiduPlayback.runQueueWrite(() async => true), isTrue, reason: '确认后恢复放行');
    });
  });

  group('P1：静音跳转接入统一播放器控制器', () {
    setUp(() {
      WebDavSilenceSkipper.resetRuntime();
      WebDavSilenceSkipper.init(player);
      WebDavSilenceSkipper.settingsForTesting = (_) => const WebDavSkipSettings(skipSilence: true);
      WebDavSilenceSkipper.tableForTesting =
          (_, _) => const WebDavAudioScanTable(segments: [[1000, 5000]]);
    });

    tearDown(() {
      WebDavSilenceSkipper.resetRuntime();
      WebDavSilenceSkipper.settingsForTesting = null;
      WebDavSilenceSkipper.tableForTesting = null;
    });

    const target = Duration(milliseconds: 5080);

    test('正常路径：位置落在静音段 → 走统一队列 seek 到段尾', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      fake.seekPositions.clear();
      WebDavSilenceSkipper.tickForTesting(const Duration(milliseconds: 1200));
      await settle(120);
      expect(fake.seekPositions, contains(target));
    });

    test('静音 seek 排在统一队列里（被前面的操作挡住，不能直接插队）', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      final gate = Completer<void>();
      unawaited(PlaybackController.serialized('blocker', () async {
        await gate.future;
        return true;
      }));
      await settle(20);
      fake.seekPositions.clear();

      WebDavSilenceSkipper.tickForTesting(const Duration(milliseconds: 1200));
      await settle(60);
      expect(fake.seekPositions, isEmpty, reason: '统一队列被占住时，静音 seek 必须排队而不是直接下发');

      gate.complete();
      await settle(120);
      expect(fake.seekPositions, contains(target), reason: '队列放开后静音 seek 才执行');
    });

    test('等锁期间用户切集：上一集的静音目标不会落到新集上', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      final gate = Completer<void>();
      unawaited(PlaybackController.serialized('blocker', () async {
        await gate.future;
        return true;
      }));
      await settle(20);
      fake.seekPositions.clear();

      // 第 1 集落在静音段：目标入队（排在 blocker 后面）。
      WebDavSilenceSkipper.tickForTesting(const Duration(milliseconds: 1200));
      await settle(20);
      // 用户切到第 2 集（新的播放意图）。
      await player.seek(Duration.zero, index: 1);
      await settle(20);

      gate.complete();
      await settle(160);
      expect(fake.seekPositions.where((p) => p == target), isEmpty,
          reason: '算目标时是第 1 集，执行时已经是第 2 集：必须丢弃');
    });

    test('等锁期间用户拖到静音段之外：旧静音目标不会把位置拉回去', () async {
      expect(await play(bookA), WebDavPlayResult.ok);
      final gate = Completer<void>();
      unawaited(PlaybackController.serialized('blocker', () async {
        await gate.future;
        return true;
      }));
      await settle(20);
      fake.seekPositions.clear();

      // 位置在静音段内：目标入队（排在 blocker 后面）。
      WebDavSilenceSkipper.tickForTesting(const Duration(milliseconds: 1200));
      await settle(20);
      // 用户把进度拖到静音段之外（8 秒），位置已先于排队中的静音 seek 生效。
      await player.seek(const Duration(milliseconds: 8000));
      await settle(30);

      gate.complete();
      await settle(160);
      expect(fake.seekPositions.where((p) => p == target), isEmpty,
          reason: '进队列时位置已经不在原静音段：旧目标必须作废');
    });
  });
}

class _QueueTestPlatform extends JustAudioPlatform {
  int loadCalls = 0;
  final List<Duration?> seekPositions = [];
  Duration? loadDelay;
  Completer<void>? _stopGate;

  /// 让原生 disposePlayer（= just_audio stop 的内部实现）卡住不回话。
  void hangStop() => _stopGate = Completer<void>();

  void releaseStop() {
    final gate = _stopGate;
    _stopGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  void reset() {
    loadCalls = 0;
    seekPositions.clear();
    loadDelay = null;
    releaseStop();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async => _QueueTestPlayer(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async {
    final gate = _stopGate;
    if (gate != null) await gate.future;
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _QueueTestPlayer extends AudioPlayerPlatform {
  _QueueTestPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _QueueTestPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _index = 0;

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
      currentIndex: index ?? _index,
      androidAudioSessionId: null,
      errorCode: null,
      errorMessage: null,
    ));
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    final delay = platform.loadDelay;
    if (delay != null) await Future<void>.delayed(delay);
    _index = request.initialIndex ?? 0;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _index);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _index);
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seekPositions.add(request.position);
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
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _events.close();
    return DisposeResponse();
  }
}