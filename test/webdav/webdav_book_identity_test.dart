import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 多服务器身份回归（T026/T027/T028，D1/FR-013）：
/// 同一路径、同一集数放在两台服务器上，是两本不同的书——详情页、快速选集、
/// 重置进度、睡眠恢复、统计段、封面缓存都必须按 [BookIdentity] 区分。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _IdentityJustAudioPlatform();
  JustAudioPlatform.instance = fake;

  const book = '/dav/same-path-book';
  final secureChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  final pathChannel = MethodChannel('plugins.flutter.io/path_provider');

  WebDavConfig config(String host) => WebDavConfig(
    scheme: WebDavConfig.schemeHttps,
    host: host,
    port: 8443,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  final a = config('a.example.com');
  final b = config('b.example.com');
  final scopeA = WebDavApi(a).scopeKey;
  final scopeB = WebDavApi(b).scopeKey;

  List<WebDavEntry> files() => [
    WebDavEntry.under(book, '01.mp3', size: 100),
    WebDavEntry.under(book, '02.mp3', size: 100),
  ];

  BookIdentity identity(String scope) =>
      BookIdentity(scopeKey: scope, bookPath: book);

  Future<void> settle([int milliseconds = 120]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  void storeConfig(WebDavConfig cfg) {
    SPUtils.prefs!.setString('webdav_config', jsonEncode(cfg.toJson()));
  }

  WebDavProgress progress(double position) => WebDavProgress(
    bookPath: book,
    fileIndex: 0,
    fileName: '01.mp3',
    filePath: '01.mp3',
    positionInFile: position,
    fileDuration: 600,
    fileCount: 2,
    updatedAt: '2026-12-18T10:00:00.000',
  );

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode(a.toJson()),
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavPlayback.resetNetworkWatcherForTesting();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp
        .createTempSync('wdav_identity_test_')
        .path;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          pathChannel,
          (call) async => WebDavCacheManager.cacheRootOverride,
        );
    WebDavDirCache.clear();
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    WebDavListenLog.useTimer = false;
    fake.reset();
  });

  tearDown(() async {
    WebDavPlayback.resetNetworkWatcherForTesting();
    await WebDavCacheManager.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, null);
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
    WebDavDirCache.clear();
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    fake.reset();
  });

  group('BookIdentity 值语义', () {
    test('同路径不同 scope 是两本书；旧数据按当前 scope 兼容', () {
      expect(identity(scopeA).matches(identity(scopeB)), isFalse);
      expect(identity(scopeA) == identity(scopeA), isTrue);
      expect(identity(scopeA).hashCode, identity(scopeA).hashCode);
      const legacy = BookIdentity(scopeKey: '', bookPath: book);
      expect(legacy.matches(identity(scopeA), currentScopeKey: scopeA), isTrue);
      expect(legacy.matches(identity(scopeB), currentScopeKey: scopeB), isTrue);
    });
  });

  group('播放/详情身份', () {
    test('A 播放中：同路径的 B 不是当前书；切到 B 后 A 不再是', () async {
      expect(
        await WebDavPlayback.play(
          config: a,
          bookPath: book,
          bookName: '书',
          audioFiles: files(),
          autoPlay: false,
        ),
        WebDavPlayResult.ok,
      );
      expect(WebDavPlayback.isPlaying(identity(scopeA)), isTrue);
      expect(WebDavPlayback.isPlaying(identity(scopeB)), isFalse);
      expect(WebDavPlayback.nowPlaying()?.scopeKey, scopeA);

      expect(
        await WebDavPlayback.play(
          config: b,
          bookPath: book,
          bookName: '书',
          audioFiles: files(),
          autoPlay: false,
        ),
        WebDavPlayResult.ok,
      );
      expect(WebDavPlayback.isPlaying(identity(scopeA)), isFalse);
      expect(WebDavPlayback.isPlaying(identity(scopeB)), isTrue);
    });

    testWidgets('打开 B 的详情页不会把 A 的队列当成当前队列；点章节播 B', (tester) async {
      // A 正在播放同一路径的书（真实异步 IO，必须在 runAsync 里跑）。
      await tester.runAsync(() async {
        expect(
          await WebDavPlayback.play(
            config: a,
            bookPath: book,
            bookName: '书',
            audioFiles: files(),
            autoPlay: false,
          ),
          WebDavPlayResult.ok,
        );
      });
      // B 的目录缓存与元数据（避免真实网络/豆瓣）。
      WebDavDirCache.put(WebDavApi(b), book, files());
      WebDavMetadata.save(
        book,
        const WebDavMeta(title: '书', author: '', description: '', coverUrl: ''),
      );

      await tester.pumpWidget(
        GetMaterialApp(
          home: WebDavBookDetailPage(config: b, bookPath: book, bookName: '书'),
        ),
      );
      // 详情页加载要读磁盘；用真实异步时间让它跑完，再回到测试时钟。
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)),
      );
      await tester.pump();

      // 主操作只在底部续播栏（头图不放播放按钮）。
      final action = find.byKey(const ValueKey<String>('detail_bottom_action'));
      expect(action, findsOneWidget);
      expect(
        find.descendant(of: action, matching: find.text('webdav.now_playing')),
        findsNothing,
        reason: 'B 的详情页不能认为 A 的同路径队列是当前队列',
      );
      expect(find.byType(PlayingIndicator), findsNothing);
      expect(find.text('01'), findsOneWidget, reason: 'B 的章节列表正常加载');
    });

    test('快速选集用目标书库：A 播放中不影响 B 的起播集', () async {
      expect(
        await WebDavPlayback.play(
          config: a,
          bookPath: book,
          bookName: '书',
          audioFiles: files(),
          autoPlay: false,
        ),
        WebDavPlayResult.ok,
      );
      // B 自己的进度在第 2 集；A 正在播第 2 集也不该影响 B 的缓存起点判断。
      WebDavStore.saveProgress(
        WebDavProgress(
          bookPath: book,
          fileIndex: 1,
          fileName: '02.mp3',
          filePath: '02.mp3',
          positionInFile: 30,
          fileDuration: 600,
          fileCount: 2,
          updatedAt: '2026-12-18T10:00:00.000',
        ),
        scopeKey: scopeB,
      );
      await WebDavStore.flushWrites();
      expect(WebDavPlayback.cacheStartIndex(b, book, files()), 1);

      final result = await WebDavPlayback.play(
        config: b,
        bookPath: book,
        bookName: '书',
        audioFiles: files(),
        startIndex: 1,
        autoPlay: false,
      );
      expect(result, WebDavPlayResult.ok);
      expect(WebDavPlayback.nowPlaying()?.scopeKey, scopeB);
      expect(WebDavPlayback.nowPlaying()?.fileIndex, 1);
      expect(WebDavPlayback.isPlaying(identity(scopeA)), isFalse);
    });
  });

  group('进度/睡眠/统计', () {
    test('重置 B 的进度不会重置正在播放的 A', () async {
      storeConfig(a);
      WebDavStore.saveProgress(progress(120), scopeKey: scopeA);
      WebDavStore.saveProgress(progress(30), scopeKey: scopeB);
      await WebDavStore.flushWrites();

      expect(
        await WebDavPlayback.play(
          config: a,
          bookPath: book,
          bookName: '书',
          audioFiles: files(),
          autoPlay: false,
        ),
        WebDavPlayResult.ok,
      );
      // play() 的异步链（resolveStart→seek）在慢机器/全量套件下会晚于返回
      // 才落 seek：先等它落定，再采样基线，否则把启动 seek 误记到重置头上
      // （全量套件下的偶发失败就是这条）。
      await settle(300);

      final seeksBefore = fake.seeks;

      await WebDavPlayback.resetProgress(book, scopeKey: scopeB);
      await WebDavStore.flushWrites();

      expect(
        WebDavStore.loadProgress(book, scopeKey: scopeB),
        isNull,
        reason: 'B 的进度要清掉',
      );
      expect(
        WebDavStore.loadProgress(book, scopeKey: scopeA)?.positionInFile,
        120,
        reason: 'A 的进度不能被 B 的重置影响',
      );
      expect(fake.seeks, seeksBefore, reason: 'A 的播放器不能被 B 的重置 seek');
    });

    test('睡眠恢复比较 scope：A 的队列不能拿来恢复 B 的停止记录', () async {
      // A 同路径正在播放。
      expect(
        await WebDavPlayback.play(
          config: a,
          bookPath: book,
          bookName: '书',
          audioFiles: files(),
          autoPlay: false,
        ),
        WebDavPlayResult.ok,
      );
      // 当前配置切到 B，并在 B 下保存睡眠停止记录。
      storeConfig(b);
      WebDavStore.saveSleepStop(
        WebDavSleepStop(
          bookPath: book,
          bookName: '书',
          scopeKey: scopeB,
          startFilePath: '02.mp3',
          startPosition: 0,
          stopFilePath: '02.mp3',
          stopPosition: 10,
          mode: 'timer',
          stoppedAt: '2026-12-18T23:00:00.000',
        ),
      );
      // sleep stop 写入是异步的；等它可读。
      for (var i = 0; i < 50 && WebDavStore.loadSleepStop() == null; i++) {
        await settle(10);
      }
      expect(WebDavStore.loadSleepStop(), isNotNull);
      WebDavDirCache.put(WebDavApi(b), book, files());

      final loadsBefore = fake.loadCalls;
      final ok = await WebDavPlayback.restartFromSleepStop();
      expect(ok, isTrue);
      expect(
        fake.loadCalls,
        greaterThan(loadsBefore),
        reason: '不能用 A 的队列直接 seek',
      );
      expect(WebDavPlayback.nowPlaying()?.scopeKey, scopeB);
      expect(WebDavPlayback.isPlaying(identity(scopeB)), isTrue);
      expect(WebDavStore.loadSleepStop(), isNull, reason: '恢复成功才清除记录');
    });

    test('统计段多次换服务器：每段时长精确结算进各自书库，不重复不丢失', () async {
      var clock = DateTime(2026, 12, 18, 10);
      WebDavListenLog.now = () => clock;

      // A 播 5 秒。
      storeConfig(a);
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeA));
      clock = clock.add(const Duration(seconds: 5));

      // 切到 B：B 播 7 秒（切书库时 A 那段要结算进 A）。
      storeConfig(b);
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeB));
      clock = clock.add(const Duration(seconds: 7));

      // 切回 A：A 再播 3 秒。
      storeConfig(a);
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeA));
      clock = clock.add(const Duration(seconds: 3));
      WebDavListenLog.onPlayerState(false, _mediaItem(book, '01.mp3', scopeA));

      // 暂停后续播同一集再听 2 秒。
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeA));
      clock = clock.add(const Duration(seconds: 2));
      WebDavListenLog.onPlayerState(false, _mediaItem(book, '01.mp3', scopeA));

      final today = DateTime(2026, 12, 18);
      // A = 5 + 3 + 2 = 10 秒（结算过程不得重复计入同一段）。
      expect(WebDavListenLog.secondsOf(today), 10);
      expect(WebDavListenLog.bookSecondsBetween(today, today), {book: 10});

      // B = 7 秒。
      storeConfig(b);
      expect(WebDavListenLog.secondsOf(today), 7);
      expect(WebDavListenLog.bookSecondsBetween(today, today), {book: 7});
    });

    test('统计段按 scope 隔离：换服务器时旧段结算进旧书库', () async {
      var clock = DateTime(2026, 12, 18, 10);
      WebDavListenLog.now = () => clock;

      storeConfig(a);
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeA));
      clock = clock.add(const Duration(seconds: 5));

      // 在 A 的段还开着时切到 B：旧段必须结算到 A，而不是记到 B。
      storeConfig(b);
      WebDavListenLog.onPlayerState(true, _mediaItem(book, '01.mp3', scopeB));
      clock = clock.add(const Duration(seconds: 7));
      WebDavListenLog.onPlayerState(false, _mediaItem(book, '01.mp3', scopeB));

      final today = DateTime(2026, 12, 18);
      // 当前书库 B：只有 B 的 7 秒。
      expect(WebDavListenLog.secondsOf(today), 7);
      expect(WebDavListenLog.bookSecondsBetween(today, today), {book: 7});

      // 切回 A：A 的 5 秒还在自己的书库里。
      storeConfig(a);
      expect(WebDavListenLog.secondsOf(today), 5);
      expect(WebDavListenLog.bookSecondsBetween(today, today), {book: 5});
    });
  });

  group('封面缓存', () {
    test('两服务器同路径封面文件各自隔离', () async {
      await WebDavCacheManager.saveCoverBytes(
        '/dav/same-path-book/cover.jpg',
        Uint8List.fromList([1, 2, 3]),
        scopeKey: scopeA,
      );
      WebDavStore.saveCoverHref(
        book,
        '/dav/same-path-book/cover.jpg',
        scopeKey: scopeA,
      );
      expect(await BookCover.resolveLocalCover(book, scopeA), isNotNull);
      expect(
        await BookCover.resolveLocalCover(book, scopeB),
        isNull,
        reason: 'B 不能复用 A 的封面',
      );
    });
  });
}

MediaItem _mediaItem(String bookPath, String filePath, String scopeKey) =>
    MediaItem(
      id: 'webdav_${bookPath}_$filePath',
      title: '第1集',
      album: '书',
      extras: {
        'sourceType': WebDavPlayback.sourceType,
        'webdavBookPath': bookPath,
        'webdavBookName': '书',
        'webdavScopeKey': scopeKey,
        'webdavFileIndex': 0,
        'webdavFilePath': filePath,
      },
    );

class _IdentityJustAudioPlatform extends JustAudioPlatform {
  int loadCalls = 0;
  int seeks = 0;
  int playCalls = 0;

  void reset() {
    loadCalls = 0;
    seeks = 0;
    playCalls = 0;
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    return _IdentityPlayer(this, request.id);
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async => DisposeAllPlayersResponse();
}

class _IdentityPlayer extends AudioPlayerPlatform {
  _IdentityPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _IdentityJustAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  int _index = 0;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, Duration position, {int? index}) {
    _events.add(
      PlaybackEventMessage(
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
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    _index = request.initialIndex ?? 0;
    _emit(
      ProcessingStateMessage.ready,
      request.initialPosition ?? Duration.zero,
      index: _index,
    );
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    _emit(ProcessingStateMessage.ready, Duration.zero);
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seeks++;
    if (request.index != null) _index = request.index!;
    _emit(
      ProcessingStateMessage.ready,
      request.position ?? Duration.zero,
      index: _index,
    );
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async =>
      SetPitchResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
    SetSkipSilenceRequest request,
  ) async => SetSkipSilenceResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async => SetShuffleOrderResponse();

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
  setAutomaticallyWaitsToMinimizeStalling(
    SetAutomaticallyWaitsToMinimizeStallingRequest request,
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async =>
      DisposeResponse();
}
