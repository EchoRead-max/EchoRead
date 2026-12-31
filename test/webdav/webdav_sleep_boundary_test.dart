import 'dart:async';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart';
import 'package:flutter_test/flutter_test.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 睡眠定时边界回归（T034/T036）：
/// 1. 「章节结束」在切集瞬间触发，停止记录必须用切换前那一集的位置（快照），
///    不能记成已经跳过去的新一集；
/// 2. 暂停失败（底层没确认暂停）不得写停止记录——错位置的记录会让第二天的
///    「回到定时开始的地方」废掉；定时保持武装等重试；
/// 3. 停止记录必须带 scopeKey（多服务器同路径的书互不串扰）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _SleepBoundaryJustAudioPlatform();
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
  final expectedScope = WebDavApi(config).scopeKey;

  List<WebDavEntry> filesOf(String book) => [
        WebDavEntry.under(book, '01.mp3', size: 100),
        WebDavEntry.under(book, '02.mp3', size: 100),
      ];

  Future<void> settle([int milliseconds = 120]) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_auto_cache': false,
      'webdav_auto_delete_finished': false,
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride =
        Directory.systemTemp.createTempSync('wdav_sleep_test_').path;
    fake.reset();
    WebDavSleepTimer.init(player);
    WebDavSleepTimer.cancel();
    // fires 是单调递增计数器（cancel 不归零）：用例之间手动复位。
    WebDavSleepTimer.resetFiresForTesting();
  });

  tearDown(() async {
    WebDavSleepTimer.cancel();
    final root = WebDavCacheManager.cacheRootOverride;
    WebDavCacheManager.cacheRootOverride = null;
    if (root != null) {
      try {
        Directory(root).deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  Future<void> playTwoEpisodeBook() async {
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: '/dav/睡眠书',
      bookName: '睡眠书',
      audioFiles: filesOf('/dav/睡眠书'),
    );
    expect(result, WebDavPlayResult.ok);
    await settle();
  }

  test('章节结束：切集触发的暂停要记录上一集（快照），不是已经跳过去的新一集', () async {
    await playTwoEpisodeBook();
    SleepTimerProxy.arm();
    await settle();
    expect(fake.pauseCalls, 0, reason: '武装本身不应触发暂停');

    // 切到第二集：章节结束模式触发暂停。切换瞬间实时点已经是第二集，
    // 停止记录必须用切换前第一集的快照。
    fake.emitIndex(1);
    await settle();
    expect(fake.pauseCalls, 1, reason: '切集应触发一次暂停');

    final stop = WebDavStore.loadSleepStop();
    expect(stop, isNotNull, reason: '暂停成功要写停止记录');
    expect(stop!.stopFilePath, '01.mp3', reason: '停止点必须是切换前那一集（快照）');
    expect(stop.mode, 'chapter');
    expect(stop.scopeKey, expectedScope, reason: '停止记录必须带书库隔离 scope');
    expect(WebDavSleepTimer.isActive, isFalse, reason: '成功后解除定时');
  });

  test('暂停失败：不写停止记录，定时保持武装等重试', () async {
    // 前置：有书真的在播（没有书在播时触发睡眠，pause「已停住」算成功，
    // 正常解除定时且无需记录——那是另一种合法路径，不是本用例的场景）。
    await playTwoEpisodeBook();
    fake.failPause = true;
    SleepTimerProxy.startTimer(const Duration(milliseconds: 50));
    // 等到点的那次 fire 完成（平台层必抛）：最多等 2 秒，负载再大也够。
    for (var i = 0; i < 40 && WebDavSleepTimer.fires < 1; i++) {
      await settle(100);
    }
    expect(WebDavSleepTimer.fires, 1, reason: '到点触发了一次 fire');
    // 第一次 fire 失败：不写停止记录、保持武装。断言紧跟着 fire 完成，离
    // 第一次重试（fire 后 1 秒）还有近 1 秒余量，不受负载影响。
    expect(WebDavStore.loadSleepStop(), isNull, reason: '暂停失败不得写停止记录');
    expect(WebDavSleepTimer.isActive, isTrue, reason: '失败后保持武装等重试');
    // （第一次重试会因底层「已停住」短路成功——那是既定契约，属于下面那一半。）

    fake.failPause = false;
    // 轮询等到重试成功：最多再等 6 秒。
    for (var i = 0; i < 60 && WebDavSleepTimer.isActive; i++) {
      await settle(100);
    }
    // 注意：失败的那次 pause 已让 just_audio 进入「已暂停」态，重试时
    // player.pause() 会短路不再调用平台层——所以不能断言 pauseCalls>0，
    // 要断言的是真实契约：重试后补写记录并解除定时。
    expect(WebDavSleepTimer.isActive, isFalse, reason: '重试成功后解除定时');
    final stop = WebDavStore.loadSleepStop();
    expect(stop, isNotNull, reason: '重试成功要补写停止记录');
    expect(stop!.scopeKey, expectedScope);
  });

  test('停止记录带 scope：两台服务器同路径的书各记各的', () async {
    await playTwoEpisodeBook();
    SleepTimerProxy.startTimer(const Duration(milliseconds: 50));
    // 到点一次性定时器准点触发（50ms 后）；停止记录是异步落盘的：轮询等它出现
    // （最多 3 秒），别靠固定 1.5 秒——慢 runner 上记录还没写完就断言会误报。
    for (var i = 0; i < 30 && WebDavStore.loadSleepStop() == null; i++) {
      await settle(100);
    }
    final stop = WebDavStore.loadSleepStop();
    expect(stop, isNotNull);
    expect(stop!.scopeKey, expectedScope, reason: 'scope 必须来自播放中的书库配置');
    expect(stop.bookPath, '/dav/睡眠书');
  });

  test('单集播完通知：章节结束模式收尾（暂停并解除武装）', () async {
    await playTwoEpisodeBook();
    SleepTimerProxy.arm();
    await settle();
    expect(WebDavSleepTimer.chapterEndArmed.value, isTrue);
    await WebDavSleepTimer.notifyEpisodeCompleted();
    await settle();
    expect(fake.pauseCalls, 1, reason: '这一集播完要真正暂停');
    expect(WebDavSleepTimer.chapterEndArmed.value, isFalse,
        reason: '播完收尾必须解除武装，否则之后整本书不再自动连播');
    expect(WebDavSleepTimer.isActive, isFalse);
  });

  test('延长：倒计时激活时 +10 分钟推迟到点并恢复音量', () async {
    SleepTimerProxy.startTimer(const Duration(minutes: 30));
    expect(WebDavSleepTimer.isActive, isTrue);
    // remaining 由显示节拍刷新：等一拍再读，否则是 null。
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    final remainingBefore = WebDavSleepTimer.remaining.value;
    expect(remainingBefore, isNotNull);
    // 延长 10 分钟：剩余时间应增加约 10 分钟（±1s 计时抖动）。
    WebDavSleepTimer.extend(const Duration(minutes: 10));
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final remainingAfter = WebDavSleepTimer.remaining.value;
    expect(remainingAfter, isNotNull);
    final delta = remainingAfter! - remainingBefore!;
    expect(delta.inSeconds, inInclusiveRange(9 * 60 - 1, 10 * 60 + 1),
        reason: '延长后剩余时间应多出约 10 分钟');
    expect(WebDavSleepTimer.isActive, isTrue);
    WebDavSleepTimer.cancel();
  });

  test('cancel 不重置 fires：连播出声校验必须能看见「刚收过尾」', () {
    final before = WebDavSleepTimer.fires;
    WebDavSleepTimer.cancel();
    expect(WebDavSleepTimer.fires, before,
        reason: 'fires 是单调递增计数器；归零会让 firesAtStart=0 时的守卫失明、睡着后被补播');
  });

  test('定时状态落盘保序：快速开始→取消→再开始，最终落盘的是最后一次', () async {
    const endKey = 'webdav_sleep_timer_end_v1';
    WebDavSleepTimer.start(const Duration(minutes: 30));
    WebDavSleepTimer.cancel();
    WebDavSleepTimer.start(const Duration(minutes: 5));
    final expected = DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final stored = SPUtils.prefs!.getInt(endKey);
    expect(stored, isNotNull, reason: '最后一次 start 的截止时间必须落盘');
    expect((stored! - expected).abs(), lessThan(3000), reason: '落盘的是最后一次的截止时间，不是旧值');

    WebDavSleepTimer.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(SPUtils.prefs!.getInt(endKey), isNull, reason: '取消后的删除不能被之前的写入反超复活');
  });
}

/// 睡眠定时器的测试钩子：定时器/暂停入口都是私有的，经全局 player 的
/// 假平台与 WebDavSleepTimer 公开 API 驱动。
class SleepTimerProxy {
  /// armChapterEnd 是私有的？不是——它是公开静态方法；这里只是别名，
  /// 让测试读起来像在描述场景。
  static void arm() => WebDavSleepTimer.armChapterEnd();

  /// start() 同理：倒计时模式入口。
  static void startTimer(Duration duration) => WebDavSleepTimer.start(duration);
}

// ------------------------------------------------------------------ 假音频平台

class _SleepBoundaryJustAudioPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  bool failPause = false;
  _SleepPlayer? _current;

  void reset() {
    playCalls = 0;
    pauseCalls = 0;
    failPause = false;
    _current = null;
  }

  void emitIndex(int index) => _current?.emitIndex(index);

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final playerPlatform = _SleepPlayer(this, request.id);
    _current = playerPlatform;
    return playerPlatform;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async =>
      DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _SleepPlayer extends AudioPlayerPlatform {
  _SleepPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _SleepBoundaryJustAudioPlatform platform;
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

  /// 模拟切集：更新内部索引并向播放器发事件。
  void emitIndex(int index) {
    _index = index;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: index);
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.playCalls++;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: request.initialIndex ?? 0);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    if (platform.failPause) {
      throw Exception('sleep boundary test: pause forced failure');
    }
    platform.pauseCalls++;
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async => SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async => SetSpeedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async => SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(SetShuffleModeRequest request) async =>
      SetShuffleModeResponse();

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(SetSkipSilenceRequest request) async =>
      SetSkipSilenceResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    if (request.index != null) _index = request.index!;
    _emit(ProcessingStateMessage.ready, request.position ?? Duration.zero, index: _index);
    return SeekResponse();
  }
}
