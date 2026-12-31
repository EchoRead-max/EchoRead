import 'dart:async';
import 'dart:convert';

import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player.dart';
import 'package:echoread/business/player/player_cover_info_section.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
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

/// 「回到首页却是白屏、迷你播放条悬在屏幕正中」的回归测试。
///
/// 真机根因不是导航：书架确实回到了，但迷你播放条在「有内容载入」时被撑成了整屏高，
/// 白色卡片像幕布一样盖住书架，播放条内容垂直居中——看起来就是白页 + 正中的播放条。
/// 这里用假音频平台造出「有书载入」的状态，按真机尺寸 (430×932, 底部安全区 34) 量矩形。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 必须在任何代码第一次碰 player 之前换上假平台。
  JustAudioPlatform.instance = _FakeJustAudioPlatform();
  // 页面间跳转走 Get.to：每个用例结束清掉 GetX 的全局路由栈，别让上一个用例的
  // 页面留到下一个。
  tearDown(Get.reset);

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': true,
      }),
      'webdav_last_playing': jsonEncode({
        'bookPath': '/dav/测试书',
        'bookName': '测试书',
        'updatedAt': '2026-12-12T10:00:00.000',
      }),
      'webdav_shelf': jsonEncode({
        'at': '2026-12-12T10:00:00.000',
        'top': {'/dav': 'book'},
        'books': [
          {'p': '/dav/测试书', 'n': '测试书', 's': '测试书'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  /// 模拟 iPhone Pro Max：430×932 逻辑像素，刘海 59pt、底部手势区 34pt。
  void usePhoneSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(1290, 2796);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
    addTearDown(tester.view.reset);
  }

  /// 等同「点了一集开始播放」：往播放器载入一个带 MediaItem 标签的音频源。
  /// 必须走 runAsync：just_audio 激活播放平台的过程依赖真实计时，在测试的
  /// 假时钟里 await 会永远挂起。
  Future<void> loadBook(WidgetTester tester) async {
    if (PlayerUtils.getCurrentMediaItem() != null) return;
    await tester.runAsync(() async {
      await player.setAudioSources([
        AudioSource.uri(
          Uri.parse('https://example.com/book/01.mp3'),
          tag: MediaItem(id: 'ep1', album: '测试书', title: '0000-0500'),
        ),
      ]);
    });
    expect(PlayerUtils.getCurrentMediaItem(), isNotNull, reason: '前置: 播放器应已载入内容');
  }

  /// 渲染书架首屏。多泵一段时间：书架的下拉刷新控件会挂零时长定时器，
  /// 不让它们走完，测试收尾会报「有定时器未结束」。
  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('无播放内容时: 迷你播放条不渲染内容、不占位', (tester) async {
    usePhoneSize(tester);
    await pumpApp(tester);

    // 无内容时组件退化为零尺寸，不占底栏上方空间。
    expect(tester.getSize(find.byType(WebDavMiniPlayer)).height, 0);
    expect(
      find.descendant(of: find.byType(WebDavMiniPlayer), matching: find.byType(LinearProgressIndicator)),
      findsNothing,
    );
  });

  testWidgets('有书载入时: 迷你播放条是贴底的小条, 不遮挡顶栏/视图切换/书名', (tester) async {
    usePhoneSize(tester);
    await loadBook(tester);
    await pumpApp(tester);

    final mini = tester.getRect(find.byType(WebDavMiniPlayer));
    final appBar = tester.getRect(find.byType(AppBar));
    final book = tester.getRect(find.text('测试书').first);
    final navIcon = tester.getRect(find.byIcon(Icons.settings_rounded));

    // 播放条：在五 Tab 底栏上方、不到 120pt 高。
    expect(mini.height, lessThan(120), reason: '迷你播放条被撑高了（整屏幕布）');
    expect(mini.bottom, lessThanOrEqualTo(navIcon.top + 1), reason: '迷你播放条应在 Tab 栏上方，不能盖住底栏');
    // 顶部 2px 细进度线在播放条内部。
    final line = tester.widget<LinearProgressIndicator>(
      find.descendant(of: find.byType(WebDavMiniPlayer), matching: find.byType(LinearProgressIndicator)),
    );
    expect(line.minHeight, 2);
    // 播放条不能压住任何书架内容。
    expect(mini.overlaps(appBar), isFalse, reason: '迷你播放条盖住了顶栏');
    expect(mini.overlaps(book), isFalse, reason: '迷你播放条盖住了书名');
    // 书名必须真的能点到的（没被播放条的手势层挡住）。
    expect(find.text('测试书').hitTestable(), findsWidgets, reason: '书名被遮挡，点不到');
  });

  testWidgets('播放页按小房子回首页: 有书在播时书架仍然完整可见、可点', (tester) async {
    usePhoneSize(tester);
    await loadBook(tester);
    await pumpApp(tester);

    unawaited(Get.to<void>(() => const Player()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Player), findsOneWidget, reason: '前置: 播放页应在栈顶');

    await tester.tap(find.byIcon(Icons.home_outlined));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));

    expect(find.byType(Player), findsNothing, reason: '播放页应已退出');
    expect(find.byType(WebDavLibraryPage), findsOneWidget, reason: '应回到书架首页');

    final mini = tester.getRect(find.byType(WebDavMiniPlayer));
    expect(mini.height, lessThan(120), reason: '回到首页后迷你播放条被撑成整屏（白屏现象）');
    expect(find.byType(AppBar).hitTestable(), findsOneWidget, reason: '回到首页后顶栏应可见可点');
    expect(find.text('测试书').hitTestable(), findsWidgets, reason: '回到首页后书名应可见可点');
  });

  testWidgets('播放状态变化后, 已在书架上的播放条同样保持小条', (tester) async {
    usePhoneSize(tester);
    // 先进书架（此时没载入，播放条是隐藏的），再载入书并广播一次状态——
    // 等同「在书架上直接从别处开播」。
    await pumpApp(tester);
    await loadBook(tester);
    eventBus.fire(PlayStatusEvent(state: PlayButtonState.paused));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final mini = tester.getRect(find.byType(WebDavMiniPlayer));
    expect(mini.height, lessThan(120), reason: '状态刷新后迷你播放条被撑高了');
    expect(find.text('测试书').hitTestable(), findsWidgets, reason: '书名被遮挡，点不到');
  });

  testWidgets('隐私模式：迷你播放条显示「播放中」，不显示 App 名', (tester) async {
    usePhoneSize(tester);
    await tester.runAsync(() async {
      await player.setAudioSources([
        AudioSource.uri(
          Uri.parse('https://example.com/book/01.mp3'),
          tag: const MediaItem(
            id: 'ep1',
            album: 'EchoRead',
            title: '♪ 1/10',
            extras: {'webdavPrivacy': true},
          ),
        ),
      ]);
    });
    await pumpApp(tester);

    expect(find.text('webdav.now_playing'), findsOneWidget);
    expect(find.text('EchoRead'), findsNothing, reason: '迷你播放条不能显示 App 品牌名');
  });

  testWidgets('播放页：正常模式超长文件名不把封面缩成小方块', (tester) async {
    usePhoneSize(tester);
    const rawTitle =
        'H | 侯-卫-东-官-场-笔-记 | 韩-长-生 | /01 | 初-R-官-C / 12 | --------更多免费素材--唯心阁【VXg点CN】--------公众号【唯心鸽】';
    await tester.runAsync(() async {
      await player.setAudioSources([
        AudioSource.uri(
          Uri.parse('https://example.com/book/01.mp3'),
          tag: const MediaItem(
            id: 'ep1',
            album: '侯卫东官场笔记',
            artist: '韩长生',
            title: rawTitle,
          ),
        ),
      ]);
    });
    await tester.pumpWidget(GetMaterialApp(home: const Player()));
    await tester.pump();

    final cover = find.descendant(
      of: find.byType(PlayerCoverInfoSection),
      matching: find.byType(AspectRatio),
    );
    expect(cover, findsOneWidget);
    final rect = tester.getRect(cover);
    expect(rect.width, greaterThan(180), reason: '封面被长标题/FittedBox 缩成小方块');
    expect(rect.height, greaterThan(240), reason: '封面应保持 3:4 竖版');
  });

  testWidgets('播放页：正常模式带刮削封面时，长标题也不缩封面', (tester) async {
    usePhoneSize(tester);
    const book = '/dav/侯卫东官场笔记';
    WebDavMetadata.save(
      book,
      const WebDavMeta(
        title: '侯卫东官场笔记',
        author: '韩长生',
        description: '',
        coverUrl: 'https://example.com/cover.jpg',
      ),
    );
    const rawTitle =
        'H | 侯-卫-东-官-场-笔-记 | 韩-长-生 | /01 | 初-R-官-C / 12 | --------更多免费素材--唯心阁【VXg点CN】--------公众号【唯心鸽】';
    await tester.runAsync(() async {
      await player.setAudioSources([
        AudioSource.uri(
          Uri.parse('https://example.com/book/01.mp3'),
          tag: const MediaItem(
            id: 'ep1',
            album: '侯卫东官场笔记',
            artist: '韩长生',
            title: rawTitle,
            extras: {
              'webdavBookPath': book,
              'webdavScopeKey': '',
              'webdavFileIndex': 0,
              'webdavFileCount': 10,
              'webdavFileName': '01.mp3',
            },
          ),
        ),
      ]);
    });
    await tester.pumpWidget(GetMaterialApp(home: const Player()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final cover = find.descendant(
      of: find.byType(PlayerCoverInfoSection),
      matching: find.byType(AspectRatio),
    );
    expect(cover, findsOneWidget);
    final rect = tester.getRect(cover);
    expect(rect.width, greaterThan(180), reason: '有刮削封面时也不能缩成小方块');
    expect(rect.height, greaterThan(240), reason: '封面应保持 3:4 竖版');
  });
}

// ------------------------------------------------------------------ 假音频平台

class _FakeJustAudioPlatform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async => _FakePlayerPlatform(request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async => DisposeAllPlayersResponse();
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
    _events.add(PlaybackEventMessage(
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
    ));
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();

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
  ) async => SetAutomaticallyWaitsToMinimizeStallingResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async => DisposeResponse();
}
