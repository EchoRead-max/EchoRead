import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/echo_audio_handler.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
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

  Future<void> waitUntil(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('waitUntil timed out');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 模拟自动预取/手动缓存在播放队列装载之后才把某一集写好。
  Future<void> seedCached(String book, String relPath, List<int> data, {required String etag}) async {
    final dir = Directory(
      '${WebDavCacheManager.cacheRootOverride}${Platform.pathSeparator}webdav_cache'
      '${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File(WebDavCacheManager.localFilePath(dir, relPath)).writeAsBytes(data);
    final manifestFile = File('${dir.path}${Platform.pathSeparator}manifest.json');
    final manifest = await manifestFile.exists()
        ? jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>
        : <String, dynamic>{
            'v': 3,
            'bookPath': book,
            'bookName': book,
            'updatedAt': DateTime.now().toIso8601String(),
            'total': 2,
            'expected': const ['01.mp3', '02.mp3'],
            'files': <String, dynamic>{},
          };
    final files = manifest['files'] as Map<String, dynamic>;
    files[relPath] = <String, dynamic>{
      'size': data.length,
      'listed': data.length,
      'etag': etag,
      'lm': '',
    };
    await manifestFile.writeAsString(jsonEncode(manifest));
  }

  setUp(() async {
    // widget-test binding 装的假 HttpOverrides 会把真连接拦成 400；本文件有
    // 用例要连本地服务器（自动缓存兜底），在最前面就把共享 HttpClient 放开，
    // 否则第一个用 mock 建的连接池会一直沿用下去。
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({
      // 自动缓存/听完清理都关掉：本测试不碰网络与缓存目录。
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();
    WebDavDirCache.clear();
    WebDavCacheManager.cacheRootOverride = Directory.systemTemp.createTempSync('wdav_replay_test_').path;
    WebDavPlayback.recoverDelaysForTesting = null;
    fake.resetCounters();
  });

  tearDown(() {
    WebDavDirCache.clear();
    WebDavPlayback.recoverDelaysForTesting = null;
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
    fake.emitCompleted(index: 1);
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

  test('从非第一集起播：一集播完主动切下一集，不依赖平台自动连播', () async {
    const book = '/dav/非第一集';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '非第一集',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    expect(player.currentIndex, 1, reason: '前置: initialIndex 应落在第二集');

    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    fake.emitCompleted();
    await settle();
    expect(player.processingState, ProcessingState.completed, reason: '前置: 应进入 completed');
    expect(WebDavPlayback.isCurrentSource, isTrue, reason: '前置: 当前应是 WebDAV 源');
    expect(player.hasNext, isTrue, reason: '前置: 第二集后面还有第三集');
    expect(player.loopMode, LoopMode.off, reason: '前置: 默认不循环');
    // 测试没有跑 main()，播放状态监听不会自动挂上：手动走一遍生产环境的 completed 分支。
    WebDavPlayback.trackState(player.playerState);
    await settle(200);

    expect(fake.seekCalls, greaterThan(seekBefore), reason: 'completed 后应 seek 到下一集');
    expect(player.currentIndex, 2, reason: '应从第二集切到第三集');
    expect(fake.playCalls, greaterThan(playBefore), reason: 'completed 后 playing 仍为 true，也必须显式重新 play');
    expect(player.processingState, ProcessingState.ready, reason: '切到下一集后应回到可播放状态');
  });

  test('锁屏连播：切到下一集途中的内部 pause 不得抹掉播放意图（否则下一集切过去却不播）', () async {
    const book = '/dav/锁屏连播';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '锁屏连播',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    // 锁屏/后台：_advanceAfterCompleted 走 direct advance，先 pause 再 seek 再 play。
    AppLifecycle.backgrounded = true;
    addTearDown(() => AppLifecycle.backgrounded = false);
    // 挂上生产环境 main() 里的状态监听：连播途中的 pause 会经它触发 trackState 的 ready 分支。
    final stateSub = player.playerStateStream.listen((state) => WebDavPlayback.trackState(state));
    addTearDown(() => stateSub.cancel());
    final playBefore = fake.playCalls;

    fake.emitCompleted();
    await settle(200);

    expect(player.currentIndex, 2, reason: '前置: 已切到下一集');
    expect(fake.playCalls, greaterThan(playBefore), reason: '前置: 已显式发起 play');
    // 关键：连播途中的 pause 触发 trackState 的 ready 分支，若把 _wantPlaying
    // 抹成 false，下一集网络流一旦缓冲失败，_recoverNow 会按 autoPlay=false
    // 恢复出「切过去了却停在暂停态」的下一集。
    expect(WebDavPlayback.wantPlayingForTesting, isTrue,
        reason: '连播切集后播放意图必须保持为 true，不能被内部 pause 抹掉');
  });

  test('锁屏连播切集后 play 静默失败时，一次性出声校验补发 play', () async {
    const book = '/dav/锁屏静默失败';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    expect(await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '锁屏静默失败',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    ), WebDavPlayResult.ok);
    await settle();

    AppLifecycle.backgrounded = true;
    addTearDown(() => AppLifecycle.backgrounded = false);
    addTearDown(() => WebDavPlayback.resetNetworkWatcherForTesting());
    final stateSub = player.playerStateStream.listen((state) => WebDavPlayback.trackState(state));
    addTearDown(() => stateSub.cancel());

    fake.emitCompleted();
    await settle(200);
    expect(player.currentIndex, 2, reason: '前置: 已切到下一集');
    final playsAfterAdvance = fake.playCalls;
    expect(playsAfterAdvance, greaterThan(0), reason: '前置: 已显式发起 play');

    // 模拟 just_audio 的 audioSession.setActive(true) 返回 false：playing 被翻回
    // false、不发平台 play，但用户并没有主动按暂停（不调 noteUserPause）。
    await player.pause();
    expect(player.playing, isFalse);
    expect(WebDavPlayback.wantPlayingForTesting, isTrue,
        reason: '连播校验窗口内的 pause 不能抹掉播放意图');

    // 1 秒后的一次性出声校验应补发 play，把「已切过去却不出声」的下一集拉起来。
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(fake.playCalls, greaterThan(playsAfterAdvance),
        reason: '校验应补发 play 兜住静默失败');
  });

  test('锁屏下平台只有当前一集：重载下一集后静默 play 失败也要补播', () async {
    const book = '/dav/锁屏重载静默失败';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    expect(await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '锁屏重载静默失败',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    ), WebDavPlayResult.ok);
    await settle();

    AppLifecycle.backgrounded = true;
    addTearDown(() => AppLifecycle.backgrounded = false);
    addTearDown(() => WebDavPlayback.resetNetworkWatcherForTesting());

    // 模拟真机 completed 时的残缺队列：平台只接了当前一集，下一集不在 sequence。
    // 后台的 _advanceAfterCompleted 只能走 _reload，而不是直接 seek。
    await player.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/02.mp3'),
        tag: const MediaItem(
          id: 'ep2',
          album: '锁屏重载静默失败',
          title: '02',
          extras: {
            'sourceType': 'webdav',
            'webdavBookPath': book,
            'webdavBookName': '锁屏重载静默失败',
            'webdavFileIndex': 1,
            'webdavFileCount': 3,
            'webdavFilePath': '02.mp3',
            'webdavFileName': '02.mp3',
          },
        ),
      ),
    ], initialIndex: 0);
    await settle();
    expect(player.hasNext, isFalse, reason: '前置: 平台侧没有下一集');

    final stateSub = player.playerStateStream.listen((state) => WebDavPlayback.trackState(state));
    addTearDown(() => stateSub.cancel());

    final loadsBefore = fake.loadSourceMaps.length;
    fake.emitCompleted(index: 0);
    await waitUntil(() => player.currentIndex == 2 && fake.loadSourceMaps.length > loadsBefore);
    await settle(200);
    final playsAfterAdvance = fake.playCalls;
    expect(playsAfterAdvance, greaterThan(0), reason: '前置: 重载后已显式发起 play');

    // 模拟重载路径的静默失败：audioSession.setActive 失败后 playing 翻回 false。
    await player.pause();
    expect(player.playing, isFalse);
    expect(WebDavPlayback.wantPlayingForTesting, isTrue,
        reason: '重载后的校验窗口内 pause 不能抹掉播放意图');

    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(fake.playCalls, greaterThan(playsAfterAdvance),
        reason: '重载路径也必须挂出声校验，否则锁屏下会停在下一集暂停态');
  });

  test('同一集连续两次出错：第二次自动跳到下一集，不在坏集上打转', () async {
    const book = '/dav/双错误';
    WebDavPlayback.recoverDelaysForTesting = const [
      Duration(milliseconds: 50),
      Duration(milliseconds: 50),
      Duration(milliseconds: 50),
    ];
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '双错误',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    // 第一集连续坏两次：第一次恢复重载失败，播放器再报同一集错误。
    fake.failLoadIndex = 0;
    fake.failLoadTimes = 2;
    WebDavPlayback.handleError(PlayerException(1, 'boom', 0));
    await waitUntil(() => fake.failedLoads >= 1, timeout: const Duration(seconds: 5));
    // 等这次重载收尾（_loading=false），否则 handleError 会被载入流程吞掉。
    await waitUntil(() => !WebDavPlayback.loadingForTesting, timeout: const Duration(seconds: 5));
    WebDavPlayback.handleError(PlayerException(1, 'boom', 0));

    await waitUntil(() => player.currentIndex == 1, timeout: const Duration(seconds: 5));
    expect(player.currentIndex, 1, reason: '同一集第二次出错必须跳过坏集，不能永远卡在第 1 集');
    expect(fake.loadSourceMaps.length, greaterThanOrEqualTo(3), reason: '初次载入 + 两次恢复载入');
  });

  test('同一本书在途 play 复用在途请求：连点两次不打断正在装载的队列', () async {
    const book = '/dav/连点';
    final files = filesOf(book);
    final first = WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '连点',
      audioFiles: files,
      autoPlay: true,
    );
    final second = WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '连点',
      audioFiles: files,
      autoPlay: true,
    );
    final results = await Future.wait([first, second]);
    expect(results, everyElement(WebDavPlayResult.ok));
    await settle();
    expect(fake.loadSourceMaps.length, 1, reason: '第二次点击应复用第一次的载入，而不是取消重装');
    expect(fake.playCalls, 1, reason: '同一份请求只开播一次');
  });

  test('播放请求身份键覆盖整份清单：集数相同、中间一集变了不复用', () {
    const book = '/dav/键变更';
    final first = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final changed = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02b.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final keyA = WebDavPlayback.playRequestKey(config: config, bookPath: book, audioFiles: first);
    final keyB = WebDavPlayback.playRequestKey(config: config, bookPath: book, audioFiles: changed);
    expect(keyA, isNot(keyB), reason: '只比首尾路径会漏判中间集变化，复用到旧队列');
    final same = WebDavPlayback.playRequestKey(config: config, bookPath: book, audioFiles: first.toList());
    expect(same, keyA, reason: '清单完全相同才允许复用');
  });

  test('音源 401/403：直接停下提示账号问题，不进入退避重试', () async {
    const book = '/dav/认证失败';
    final files = filesOf(book);
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '认证失败',
      audioFiles: files,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await waitUntil(() => !WebDavPlayback.loadingForTesting, timeout: const Duration(seconds: 5));
    final loadsBefore = fake.loadSourceMaps.length;
    final pausesBefore = fake.pauseCalls;
    WebDavStreamAudioSource.lastErrorType = WebDavSourceExceptionType.authFailed;
    WebDavStreamAudioSource.lastErrorKey = files[0].hrefPath;
    WebDavPlayback.handleError(PlayerException(1, 'HTTP 401', 0));
    await waitUntil(() => fake.pauseCalls > pausesBefore, timeout: const Duration(seconds: 5));
    await settle();
    expect(fake.loadSourceMaps.length, loadsBefore, reason: '认证失败重试同一份流没有意义，不能进入退避/等网络');
  });

  test('音源 404：跳过服务器上缺失的一集，继续播下一集', () async {
    const book = '/dav/缺集';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '缺集',
      audioFiles: files,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await waitUntil(() => !WebDavPlayback.loadingForTesting, timeout: const Duration(seconds: 5));
    final loadsBefore = fake.loadSourceMaps.length;
    WebDavStreamAudioSource.lastErrorType = WebDavSourceExceptionType.notFound;
    WebDavStreamAudioSource.lastErrorKey = files[0].hrefPath;
    WebDavPlayback.handleError(PlayerException(1, 'HTTP 404', 0));
    await waitUntil(() => player.currentIndex == 1, timeout: const Duration(seconds: 5));
    expect(fake.loadSourceMaps.length, loadsBefore + 1, reason: '缺失的一集被跳过，队列按下一集重载一次');
  });

  test('同一本书同数量但文件路径/版本变化：不能复用旧队列', () async {
    const book = '/dav/队列复用';
    final first = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '队列复用',
      audioFiles: first,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    expect(WebDavPlayback.canReuseQueue(book, first), isTrue);
    expect(
      WebDavPlayback.canReuseQueue(book, [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '03.mp3', size: 100),
      ]),
      isFalse,
      reason: '服务器原地换了一集，按同一下标 seek 会放错内容',
    );
    expect(
      WebDavPlayback.canReuseQueue(book, [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '02.mp3', size: 999),
      ]),
      isFalse,
      reason: '同路径但大小变了（服务器原地替换）也不能复用',
    );
    expect(
      WebDavPlayback.canReuseQueue(book, [
        WebDavEntry.under(book, '02.mp3', size: 100),
        WebDavEntry.under(book, '01.mp3', size: 100),
      ]),
      isFalse,
      reason: '顺序变了也不能复用',
    );
  });

  test('平台只接了当前一集：completed 后按 WebDAV 完整队列重载下一集并起播', () async {
    const book = '/dav/平台只接一集';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '平台只接一集',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    // 模拟真机故障：平台只把当前一集接进 sequence，completed 时 hasNext=false，
    // 但 WebDAV 自己的清单仍然知道第三集存在。
    await player.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/02.mp3'),
        tag: const MediaItem(
          id: 'ep2',
          album: '平台只接一集',
          title: '02',
          extras: {
            'sourceType': 'webdav',
            'webdavBookPath': book,
            'webdavBookName': '平台只接一集',
            'webdavFileIndex': 1,
            'webdavFileCount': 3,
            'webdavFilePath': '02.mp3',
            'webdavFileName': '02.mp3',
          },
        ),
      ),
    ], initialIndex: 0);
    await settle();
    expect(player.hasNext, isFalse, reason: '前置: 平台侧已经没有下一集');

    final loadBefore = fake.loadCalls;
    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await settle(300);

    expect(fake.loadCalls, greaterThan(loadBefore), reason: '应按 WebDAV 完整清单重载队列');
    expect(player.currentIndex, 2, reason: '应直接起播第三集');
    expect(player.processingState, ProcessingState.ready);
  });

  test('装载后才缓存好的下一集：completed 后按本地文件重新装载并起播', () async {
    const book = '/dav/缓存后才连播';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 4, etag: '"e1"'),
      WebDavEntry.under(book, '02.mp3', size: 4, etag: '"e2"'),
    ];
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '缓存后才连播',
      audioFiles: files,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    expect(player.sequenceState.sequence[1], isA<WebDavStreamAudioSource>(),
        reason: '前置：装载时第二集还没缓存，队列里是网络源');

    // 播放过程中自动预取/手动缓存把第二集写好：队列本身不会自己变。
    await seedCached(book, '02.mp3', [1, 2, 3, 4], etag: '"e2"');
    final loadsBefore = fake.loadSourceMaps.length;

    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await waitUntil(() => fake.loadSourceMaps.length > loadsBefore);
    await settle(200);

    expect(player.currentIndex, 1, reason: '应切到第二集');
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris.any((uri) => uri.startsWith('file:')), isTrue,
        reason: '第二集已有缓存，重载后必须用本地文件，不能继续走网络');
  });

  test('partial 队列末尾：后来才缓存好的下一集要从磁盘补进队列并起播', () async {
    const book = '/dav/partial补缓存';
    final first = WebDavEntry.under(book, '01.mp3', size: 4, etag: '"e1"');
    await seedCached(book, '01.mp3', [1, 2, 3, 4], etag: '"e1"');
    await seedCached(book, '02.mp3', [5, 6, 7, 8], etag: '"e2"');
    // 系统显示在线，但服务器不可达：这正是「明明有缓存却卡住」的场景。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: 'partial补缓存',
      audioFiles: [first],
      autoPlay: true,
      partialList: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    expect(WebDavPlayback.filesForTesting, hasLength(1));

    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await waitUntil(() => WebDavPlayback.filesForTesting.length == 2);
    await settle(200);

    expect(WebDavPlayback.partialForTesting, isTrue, reason: '补缓存后仍是部分队列，不能当整本');
    expect(player.currentIndex, 1, reason: '应接着播磁盘上有缓存的第二集');
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris.every((uri) => uri.startsWith('file:')), isTrue,
        reason: '补进来的队列必须全部用本地文件');
  });

  test('completed 后手动下一集：先清播放态，再 seek 并显式 play', () async {
    const book = '/dav/手动下一集';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 4, etag: '"e1"'),
      WebDavEntry.under(book, '02.mp3', size: 4, etag: '"e2"'),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '手动下一集',
      audioFiles: files,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed);
    final pauseBefore = fake.pauseCalls;
    final playBefore = fake.playCalls;

    final moved = await WebDavPlayback.next();
    await settle(200);

    expect(moved, isTrue);
    expect(player.currentIndex, 1, reason: '应切到第二集');
    expect(fake.pauseCalls, greaterThan(pauseBefore), reason: 'completed 时必须先 pause 清残留播放态');
    expect(fake.playCalls, greaterThan(playBefore), reason: '切集后必须显式 play，不能停在 0 秒');
  });

  testWidgets('迷你播放条：播完后播放键显示播放图标', (tester) async {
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

    await tester.pumpWidget(GetMaterialApp(
      home: const Scaffold(body: SizedBox.expand(), bottomNavigationBar: WebDavMiniPlayer()),
    ));
    await tester.pump();
    // 重播链路由下面的 replayFromStart 用例覆盖；这里只锁 completed 时不能显示成暂停。
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget, reason: 'completed 时播放键不应显示为暂停');
  });

  test('completed 后 replayFromStart 必须 seek 回 0 并显式 play', () async {
    await player.setAudioSources([
      AudioSource.uri(
        Uri.parse('https://example.com/书/01.mp3'),
        tag: const MediaItem(id: 'ep_replay', album: '书一', title: '01'),
      ),
    ]);
    unawaited(player.play());
    await settle();
    fake.emitCompleted();
    await settle();
    expect(player.processingState, ProcessingState.completed);

    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    await WebDavPlayback.replayFromStart();
    await settle(300);

    expect(fake.seekCalls, greaterThan(seekBefore), reason: '应 seek 回 0');
    expect(fake.playCalls, greaterThan(playBefore), reason: 'completed 后 play() 必须先清播放态再调用');
    expect(player.currentIndex, 0);
  });

  test('completed 态 resetProgress：先 pause 清播放态，再回到第 1 集 0 秒', () async {
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: bookA,
      bookName: '书一',
      audioFiles: filesOf(bookA),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    fake.emitCompleted(index: 1);
    await settle();
    expect(player.processingState, ProcessingState.completed);
    expect(player.playing, isTrue, reason: '前置: completed 后 playing 仍是残留 true');

    final pauseBefore = fake.pauseCalls;
    await WebDavPlayback.resetProgress(bookA, scopeKey: WebDavApi(config).scopeKey);
    await settle();

    expect(fake.pauseCalls, greaterThan(pauseBefore),
        reason: 'completed 态重置必须先 pause，否则 seek 只切条目不出声，界面却显示在播');
    expect(player.currentIndex, 0, reason: '重置进度应回到第一集');
    expect(player.position, Duration.zero);
    expect(player.playing, isFalse, reason: '重置后不自动开播');
  });

  test('completed 后手动切下一集：必须真正出声（skipEpisode 补 play 回归）', () async {
    const book = '/dav/切集书';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '切集书',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    expect(player.currentIndex, 1, reason: '前置: 应落在第二集');

    // 自动连播可能被载入窗口让过：第一集播完停在 completed，用户手动点「下一集」。
    fake.emitCompleted();
    await settle();
    expect(player.processingState, ProcessingState.completed);
    expect(player.playing, isTrue, reason: '前置: just_audio 的 playing 在 completed 后是残留 true');

    final playBefore = fake.playCalls;
    final seekBefore = fake.seekCalls;
    await WebDavPlayback.skipEpisode(1);
    await settle();

    expect(fake.seekCalls, greaterThan(seekBefore), reason: '应 seek 到下一集');
    expect(player.currentIndex, 2, reason: '应切到下一集');
    expect(fake.playCalls, greaterThan(playBefore),
        reason: 'completed 后切集必须经过 ensureAudibleAfterSkip 补 play——'
            'playing 是残留 true，直接 play() 会在 just_audio 里 if (playing) return 短路');
  });

  test('断网时当前集无缓存：从当前集之后第一个缓存集继续，并给出跳集提示', () async {
    const book = '/dav/离线书二';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
    ];

    // 只缓存第二、三集：在线时第一集是远程源（当前集无缓存）。
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}02.mp3').writeAsBytes(<int>[1, 2, 3]);
    await File('${dir.path}${Platform.pathSeparator}03.mp3').writeAsBytes(<int>[1, 2, 3]);

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '离线书二',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    expect(_urisIn(fake.loadSourceMaps.last).any((uri) => uri.startsWith('http')), isTrue,
        reason: '前置: 第一集应当走网络');

    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (fake.loadSourceMaps.length <= 1 && DateTime.now().isBefore(deadline)) {
      await settle(100);
    }

    expect(fake.loadSourceMaps.length, greaterThan(1), reason: '断网后应重装缓存队列');
    final uris = _urisIn(fake.loadSourceMaps.last);
    expect(uris.any((uri) => uri.contains('02.mp3')), isTrue,
        reason: '当前集无缓存时应从下一集缓存（02）继续，而不是干等网络');
    expect(uris.every((uri) => !uri.contains('01.mp3')), isTrue,
        reason: '未缓存的第一集不应出现在断网队列里');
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

  test('清单 expected 漏登记当前集：断网仍然用磁盘上的缓存接着播', () async {
    const book = '/dav/清单漏登记';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(<int>[1, 2, 3]);
    // 旧清单只登记了 02（01 已经缓存但没进 expected）：不能因此把 01 当没缓存。
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': '清单漏登记',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 2,
      'expected': ['02.mp3'],
      'files': <String, dynamic>{},
    }));

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '清单漏登记',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (fake.loadSourceMaps.length <= 1 && DateTime.now().isBefore(deadline)) {
      await settle(100);
    }
    expect(fake.loadSourceMaps.length, greaterThan(1), reason: '断网后应切到磁盘上实际存在的缓存');
    final offlineUris = _urisIn(fake.loadSourceMaps.last);
    expect(offlineUris, hasLength(1));
    expect(offlineUris.single.startsWith('file:'), isTrue);
  });

  test('电梯断网恢复：降级到缓存后联网补升级回完整队列', () async {
    const book = '/dav/电梯恢复';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
      WebDavEntry.under(book, '03.mp3', size: 100),
      WebDavEntry.under(book, '04.mp3', size: 100),
    ];
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(List.filled(100, 1));
    await File('${dir.path}${Platform.pathSeparator}02.mp3').writeAsBytes(List.filled(100, 2));

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '电梯恢复',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle(200);
    expect(WebDavPlayback.partialForTesting, isFalse, reason: '前置: 在线应是完整队列');

    // 升级用的完整清单：服务器暂时不可达时 listBookPlaylist 会命中目录缓存。
    WebDavDirCache.put(WebDavApi(config), book, files);

    // 进电梯：断网 → 降级到磁盘上已有的 01/02 两集。
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    await waitUntil(() => WebDavPlayback.partialForTesting, timeout: const Duration(seconds: 20));
    expect(WebDavPlayback.filesForTesting, hasLength(2));
    expect(WebDavPlayback.currentItem?.extras?['webdavPartial'], isTrue);

    // 出电梯：网络恢复 → 监听器应把 partial 队列补升级回完整 4 集。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitUntil(() => !WebDavPlayback.partialForTesting, timeout: const Duration(seconds: 20));
    expect(WebDavPlayback.filesForTesting, hasLength(4), reason: '联网后不能永远停在缓存子集');
    expect(WebDavPlayback.currentItem?.extras?['webdavPartial'], isFalse);
    expect(player.playing, isTrue, reason: '升级后应继续播放');
  });

  test('跨启动 UNKNOWN 缓存：在线走流，离线才降级本地', () async {
    const book = '/dav/未验证缓存';
    final files = [WebDavEntry.under(book, '01.mp3', size: 3)];
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory(
      '${root.path}${Platform.pathSeparator}${WebDavApi(config).scopeKey}'
      '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(book)}',
    );
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(<int>[1, 2, 3]);
    // 旧会话写下、没有 ETag/Last-Modified：跨启动无法证明同版本 → UNKNOWN。
    await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString(jsonEncode({
      'v': 3,
      'bookPath': book,
      'bookName': '未验证缓存',
      'updatedAt': DateTime.now().toIso8601String(),
      'total': 1,
      'expected': ['01.mp3'],
      'files': {
        '01.mp3': {
          'size': 3,
          'at': DateTime.now().toIso8601String(),
          'listed': 3,
          'etag': '',
          'lm': '',
          'session': 'old-session',
        },
      },
    }));

    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '未验证缓存',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    final onlineUris = _urisIn(fake.loadSourceMaps.last);
    expect(onlineUris, isNotEmpty);
    expect(
      onlineUris.every((uri) => uri.startsWith('http')),
      isTrue,
      reason: 'UNKNOWN 在线必须走流，不能播旧文件',
    );

    WebDavNetwork.status.value = WebDavNetworkType.offline;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (fake.loadSourceMaps.length <= 1 && DateTime.now().isBefore(deadline)) {
      await settle(100);
    }
    expect(fake.loadSourceMaps.length, greaterThan(1), reason: '离线应降级到本地');
    final offlineUris = _urisIn(fake.loadSourceMaps.last);
    expect(offlineUris, hasLength(1));
    expect(offlineUris.single.startsWith('file:'), isTrue);
  });

  test('「章节结束」睡眠定时武装时，WebDAV 这一集播完必须停下，不得先切下一集通宵播放', () async {
    const book = '/dav/定时章末';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '定时章末',
      audioFiles: files,
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.armChapterEnd();
    expect(WebDavSleepTimer.chapterEndArmed.value, isTrue);

    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await settle(200);

    expect(fake.seekCalls, seekBefore, reason: '章末定时不能先 seek 切到下一集');
    expect(fake.playCalls, playBefore, reason: '章末定时不能再次起播下一集');
    expect(player.currentIndex, 0);
    expect(WebDavSleepTimer.chapterEndArmed.value, isFalse, reason: '定时应已收尾解除');
    WebDavSleepTimer.cancel();
  });

  test('列表循环播到末集 completed：主动回到第一集继续连播', () async {
    const book = '/dav/列表循环';
    final files = [
      WebDavEntry.under(book, '01.mp3', size: 100),
      WebDavEntry.under(book, '02.mp3', size: 100),
    ];
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '列表循环',
      audioFiles: files,
      startIndex: 1,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    await player.setLoopMode(LoopMode.all);
    fake.emitCompleted(index: 1);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await settle(200);

    expect(player.currentIndex, 0, reason: '列表循环末集应回到第 1 集');
    expect(player.playing, isTrue, reason: '回绕后应继续出声');
  });

  test('锁屏连播：内部 pause 的状态事件晚到，也不得抹掉播放意图', () async {
    const book = '/dav/锁屏连播';
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '锁屏连播',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();

    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    // 等连播出声校验的 1s/2s 定时器都走完，模拟锁屏下内部 pause 的
    // playing=false/ready 事件在 _advancingAfterCompleted 清掉后才到达。
    await settle(4500);
    expect(WebDavPlayback.wantPlayingForTesting, isTrue, reason: '前置：下一集应保持播放意图');

    await player.pause();
    WebDavPlayback.trackState(player.playerState);
    expect(WebDavPlayback.wantPlayingForTesting, isTrue,
        reason: '自动连播内部 pause 的晚到事件不能当用户暂停，否则下一集恢复会停在暂停态');
    expect(player.currentIndex, 1, reason: '应已切到下一集');
  });

  test('睡眠定时已停下：completed 晚到也不得自动连播下一集', () async {
    const book = '/dav/定时停下';
    addTearDown(() {
      WebDavSleepTimer.cancel();
      WebDavSleepTimer.resetFiresForTesting();
      WebDavPlayback.resetNetworkWatcherForTesting();
    });
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '定时停下',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.resetFiresForTesting();
    WebDavSleepTimer.start(const Duration(milliseconds: 50));
    for (var i = 0; i < 40 && !WebDavSleepTimer.stoppedByTimer; i++) {
      await settle(50);
    }
    expect(WebDavSleepTimer.stoppedByTimer, isTrue, reason: '前置: 定时应已暂停播放');
    expect(player.playing, isFalse, reason: '前置: 定时已把播放停下');

    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    fake.emitCompleted(index: 0);
    await settle();
    WebDavPlayback.trackState(player.playerState);
    await settle(300);

    expect(player.currentIndex, 0, reason: '定时已收尾，不能切到下一集');
    expect(fake.seekCalls, seekBefore, reason: '定时已收尾，不能下发切集 seek');
    expect(fake.playCalls, playBefore, reason: '定时已收尾，不能再次起播');
  });

  test('播到末尾用户按暂停：completed 事件不得再自动连播下一集', () async {
    const book = '/dav/末尾暂停';
    addTearDown(() {
      WebDavSleepTimer.cancel();
      WebDavPlayback.resetNetworkWatcherForTesting();
      AudioRouteGuard.dispose();
    });
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '末尾暂停',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed, reason: '前置: 已播完');

    // 用户在末尾明确按暂停。
    WebDavPlayback.noteUserPause();
    final seekBefore = fake.seekCalls;
    final playBefore = fake.playCalls;
    WebDavPlayback.trackState(player.playerState);
    await settle(300);

    expect(player.currentIndex, 0, reason: '用户已在末尾按停，不能自动切下一集');
    expect(fake.seekCalls, seekBefore, reason: '用户已在末尾按停，不能下发切集 seek');
    expect(fake.playCalls, playBefore, reason: '用户已在末尾按停，不能重新起播');
  });

  test('锁屏拖动进度（暂停态）：立刻落盘，并清掉暂停回退基线', () async {
    const book = '/dav/锁屏拖动';
    // 生产环境 main() 里的状态监听：暂停时刻（暂停回退的基准）由 trackState 记。
    final stateSub = player.playerStateStream.listen((state) => WebDavPlayback.trackState(state));
    addTearDown(() {
      stateSub.cancel();
      WebDavSleepTimer.cancel();
      WebDavPlayback.resetNetworkWatcherForTesting();
      AudioRouteGuard.dispose();
    });
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '锁屏拖动',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle(150);
    await handleAppIntent('pause');
    await settle(150);
    expect(player.playing, isFalse);
    expect(WebDavPlayback.pausedAtForTesting, isNotNull, reason: '前置: 暂停后记了暂停时刻（恢复播放时用于回退）');

    final handler = EchoAudioHandler(player: player, onCommand: handleAppIntent);
    await handler.seek(const Duration(seconds: 40));
    await settle(150);

    expect(player.position, const Duration(seconds: 40));
    expect(WebDavPlayback.pausedAtForTesting, isNull,
        reason: '用户刚把位置拖到 40 秒：恢复播放时不能再按暂停回退把位置拉回去');
    final saved = WebDavStore.loadProgress(book, scopeKey: WebDavApi(config).scopeKey);
    expect(saved?.positionInFile, closeTo(40, 1),
        reason: '暂停态拖动后立刻落盘：杀进程/被系统回收也不会回到旧进度');
    await handler.dispose();
  });

  test('装载期间用户按暂停：队列装好但不自动开播', () async {
    const book = '/dav/装载暂停';
    addTearDown(() {
      WebDavSleepTimer.cancel();
      WebDavPlayback.resetNetworkWatcherForTesting();
      AudioRouteGuard.dispose();
    });
    final future = WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '装载暂停',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    // play() 在第一个 await 前已记下暂停基线；此时用户按停。
    WebDavPlayback.noteUserPause();
    final result = await future;
    expect(result, WebDavPlayResult.ok);
    await settle(200);

    expect(player.currentIndex, 0);
    expect(fake.playCalls, 0, reason: '装载期间按过暂停，载入完成不得自动起播');
    expect(WebDavPlayback.wantPlayingForTesting, isFalse, reason: '载入后播放意图应保持为否');
  });

  test('replayFromStart 期间用户按暂停：seek 完成后不得再起播', () async {
    const book = '/dav/重播暂停';
    addTearDown(() {
      fake.seekDelay = Duration.zero;
      WebDavSleepTimer.cancel();
      WebDavPlayback.resetNetworkWatcherForTesting();
      AudioRouteGuard.dispose();
    });
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: book,
      bookName: '重播暂停',
      audioFiles: filesOf(book),
      startIndex: 0,
      autoPlay: true,
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
    fake.emitCompleted(index: 0);
    await settle();
    expect(player.processingState, ProcessingState.completed, reason: '前置: 已播完');

    fake.seekDelay = const Duration(milliseconds: 150);
    final playBefore = fake.playCalls;
    final future = WebDavPlayback.replayFromStart();
    // 重播的 pause → seek 还在进行中：用户明确按停。
    await settle(40);
    WebDavPlayback.noteUserPause();
    await future;
    await settle(150);

    expect(fake.playCalls, playBefore, reason: '重播途中用户已按停，seek 完成也不能重新起播');
  });

  test('在线流打不开：自动缓存当前集在队列写锁外等，不堵用户命令；缓存好后重装走本地文件', () async {
    const book = '/dav/自动缓存兑底';
    final body = List<int>.generate(64 * 1024, (i) => i & 0xFF);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      WebDavNetwork.status.value = WebDavNetworkType.unknown;
    });
    server.listen((request) async {
      // 故意让下载慢一点：自动缓存的等待窗口足够让探针命令跑一次。
      await Future<void>.delayed(const Duration(milliseconds: 900));
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final endRaw = match?.group(2) ?? '';
      final end = endRaw.isEmpty
          ? body.length - 1
          : (int.parse(endRaw) > body.length - 1 ? body.length - 1 : int.parse(endRaw));
      final slice = body.sublist(start, end + 1);
      request.response.headers.set('content-type', 'audio/mpeg');
      request.response.headers.set('etag', '"v1"');
      if (range == null) {
        request.response.statusCode = 200;
        request.response.contentLength = body.length;
        request.response.add(body);
      } else {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-$end/${body.length}');
        request.response.contentLength = slice.length;
        request.response.add(slice);
      }
      await request.response.close();
    });
    final liveConfig = WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: '127.0.0.1',
      port: server.port,
      rootPath: '/',
      username: 'u',
      password: 'p',
      rememberPassword: true,
    );
    final files = [
      WebDavEntry.under(book, '01.mp3', size: body.length, etag: '"v1"'),
    ];
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    fake.failLoadIndex = 0;
    fake.failLoadTimes = 1;

    final playFuture = WebDavPlayback.play(
      config: liveConfig,
      bookPath: book,
      bookName: '自动缓存兑底',
      audioFiles: files,
      autoPlay: true,
    );
    // 等第一次装载失败（经典在线流出错），此时正在等自动缓存落盘。
    await waitUntil(() => fake.failedLoads >= 1, timeout: const Duration(seconds: 5));
    final watch = Stopwatch()..start();
    final probed = await PlayerQueueCoordinator.runCommand('probe', () async => true);
    watch.stop();
    expect(probed, isTrue);
    expect(watch.elapsedMilliseconds, lessThan(500),
        reason: '自动缓存等待期间不得占着全局队列写锁：用户的暂停/切集不能被堵住');

    final result = await playFuture;
    expect(result, WebDavPlayResult.ok);
    expect(fake.loadCalls, 2, reason: '失败后自动缓存当前集，再重装一次');
    await settle();
    expect(WebDavPlayback.nowPlaying()?.bookPath, book);
    final lastLoadUris = _urisIn(fake.loadSourceMaps.last);
    expect(lastLoadUris.any((u) => u.startsWith('file://')), isTrue,
        reason: '重装后这一集应该走本地缓存文件，不再发网络流');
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
  int failLoadIndex = 0;
  int failLoadTimes = 0;
  int failedLoads = 0;
  /// 测试注入：让 seek 慢一点，用于验证 seek 期间用户暂停的让位守卫。
  Duration seekDelay = Duration.zero;
  final List<Map<dynamic, dynamic>> loadSourceMaps = [];
  _RecordingPlayer? _current;

  void resetCounters() {
    playCalls = 0;
    pauseCalls = 0;
    seekCalls = 0;
    loadCalls = 0;
    failLoadIndex = 0;
    failLoadTimes = 0;
    failedLoads = 0;
    seekDelay = Duration.zero;
    loadSourceMaps.clear();
  }

  void emitCompleted({int? index}) => _current?.emitCompleted(index: index);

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
  int _currentIndex = 0;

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

  void emitCompleted({int? index}) => _emit(ProcessingStateMessage.completed, _duration, index: index ?? _currentIndex);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loadCalls++;
    platform.loadSourceMaps.add(request.audioSourceMessage.toMap());
    _currentIndex = request.initialIndex ?? 0;
    if (platform.failLoadTimes > 0 && _currentIndex == platform.failLoadIndex) {
      platform.failLoadTimes--;
      platform.failedLoads++;
      throw PlayerException(1, 'fake load failure', _currentIndex);
    }
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _currentIndex);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    // 模拟真实播放器：play 后进度开始推进（出声验收要求目标集进度 > 0）。
    _emit(ProcessingStateMessage.ready, const Duration(milliseconds: 500), index: _currentIndex);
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
    if (platform.seekDelay > Duration.zero) await Future<void>.delayed(platform.seekDelay);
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
