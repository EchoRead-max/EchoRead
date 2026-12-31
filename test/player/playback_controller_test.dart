import 'dart:async';

import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/main.dart' show player;
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// 测试要造一个假的音频平台，接口类型来自 just_audio 的传递依赖；不为一个测试改锁文件。
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// 2026-12-28 深度审计的两个 P0 缺陷回归：
///
/// * 原生暂停没回话（just_audio 在发平台请求之前就把 Dart 侧 playing 置 false），
///   不能把 `!player.playing` 当成暂停完成，更不能在原生 pause 还在途时发 play；
/// * 出声验收不能只看 `playing && index == 目标 && position > 0`：上一集残留的
///   非零位置能骗过它；必须看到本集进度「连续推进」并确认有音频输出路由。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _ControlTestPlatform();
  JustAudioPlatform.instance = fake;

  setUp(() {
    fake.reset();
    PlaybackController.resetForTesting();
  });

  tearDown(() {
    fake.releasePauseGate();
    PlaybackController.resetForTesting();
  });

  /// 让全局 player 处于「正在播」状态（假平台不会自己推进进度，除非处于正常模式）。
  Future<void> primePlaying() async {
    // 上一个用例可能把播放器留在播放态：先停掉，保证接下来的 play()
    // 真的会发到假平台（playing=true 时 just_audio 的 play() 会本地短路）。
    if (player.playing) {
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await player.setAudioSources([
      AudioSource.uri(Uri.parse('https://example.com/book/01.mp3')),
      AudioSource.uri(Uri.parse('https://example.com/book/02.mp3')),
    ], initialIndex: 0);
    unawaited(player.play());
    // 等 play() 的异步段（音频会话激活 → 平台 play）跑完。
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(player.playing, isTrue, reason: '前置：假平台起播后应处于 playing');
    expect(fake.playCalls, greaterThan(0), reason: '前置：play 必须真的发到假平台');
  }

  group('原生暂停确认（Bug 1）', () {
    test('暂停超时只是「没回话」，不是取消：仍然挂账，期间不发 play', () async {
      await primePlaying();
      fake.pauseGate = Completer<void>();

      final paused = await PlaybackController.pause(timeout: const Duration(milliseconds: 200));
      expect(paused, isFalse, reason: '平台没回话就不能当暂停确认');
      expect(PlaybackController.hasPendingNativePause, isTrue, reason: '超时后 pause 仍然挂在账上');

      final playsBefore = fake.playCalls;
      PlaybackController.startPlayback();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.playCalls, playsBefore, reason: '原生 pause 还在途时绝不能叠发 play');

      // 平台迟到回话：销账之后才放行。
      fake.pauseGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(PlaybackController.hasPendingNativePause, isFalse, reason: '平台回话后应销账');

      PlaybackController.startPlayback();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.playCalls, greaterThan(playsBefore), reason: '确认暂停后 play 应正常下发');
    });

    test('暂停超时后用户再按播放：等那条 pause 收尾自动补发，不用再按一次', () async {
      await primePlaying();
      fake.pauseGate = Completer<void>();
      final paused = await PlaybackController.pause(timeout: const Duration(milliseconds: 100));
      expect(paused, isFalse);
      expect(PlaybackController.hasPendingNativePause, isTrue);

      final playsBefore = fake.playCalls;
      PlaybackController.startPlayback();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.playCalls, playsBefore, reason: '原生 pause 还在途时不能叠发 play');

      // 平台迟到回话：销账后自动补发用户刚才那次「播放」，不用再按一次。
      fake.pauseGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(fake.playCalls, greaterThan(playsBefore), reason: 'pause 收尾后应自动补发 play');
      expect(player.playing, isTrue);
    });

    test('暂停超时后按播放、但 pause 收尾前用户又暂停了：不再补发 play', () async {
      await primePlaying();
      fake.pauseGate = Completer<void>();
      final paused = await PlaybackController.pause(timeout: const Duration(milliseconds: 100));
      expect(paused, isFalse);

      PlaybackController.startPlayback();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // 用户在 pause 还没回话时又明确按了暂停（新意图）
      PlaybackController.beginIntent();
      final playsBefore = fake.playCalls;
      fake.pauseGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(fake.playCalls, playsBefore, reason: '意图已变：那条补发的 play 不得把用户刚按停的又拉起来');
    });

    test('ensureAudibleAfterSkip：原生暂停确认不了就直接失败（不盲目 play，交恢复链）', () async {
      await primePlaying();
      fake.pauseGate = Completer<void>();
      final pending = await PlaybackController.pause(timeout: const Duration(milliseconds: 100));
      expect(pending, isFalse);
      expect(PlaybackController.hasPendingNativePause, isTrue);

      final playsBefore = fake.playCalls;
      final ok = await PlayerUtils.ensureAudibleAfterSkip(
        verify: true,
        timeout: const Duration(milliseconds: 300),
        maxRetries: 0,
      );
      expect(ok, isFalse, reason: '暂停未确认时不能报「已经出声」');
      expect(fake.playCalls, playsBefore, reason: '确认不了暂停就不能发 play');
    });

    test('startPlayback 绑定意图序号：排队期间来了新意图 → 旧 play 不下发', () async {
      await primePlaying();
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.playing, isFalse);
      final playsBefore = fake.playCalls;
      final token = PlaybackController.intent;
      PlaybackController.startPlayback(intentToken: token);
      // play 还在队尾没轮到执行，用户已经切集/暂停（新意图）
      PlaybackController.beginIntent();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.playCalls, playsBefore, reason: '旧意图的迟到 play 不得再把播放拉起来');

      // 对照：意图没变时同一个入口能正常起播。
      PlaybackController.startPlayback(intentToken: PlaybackController.intent);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fake.playCalls, greaterThan(playsBefore), reason: '当前意图的 play 应正常下发');
    });
  });

  group('出声验收（Bug 2）', () {
    test('进度连续推进才算出声：正常起播通过验收', () async {
      await primePlaying();
      final ok = await PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: 0,
        verify: true,
        timeout: const Duration(seconds: 3),
        maxRetries: 0,
      );
      expect(ok, isTrue);
    });

    test('残留的非零位置 + 进度不推进：不能判成功', () async {
      // 上一集播到 300 秒，切集后 playing=true、index 已对齐，可进度根本没动。
      fake.stalled = true;
      fake.stallPosition = const Duration(seconds: 300);
      await primePlaying();
      expect(player.position, greaterThan(const Duration(seconds: 299)),
          reason: '前置：位置停在残留的 300 秒');

      final ok = await PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: 0,
        verify: true,
        timeout: const Duration(milliseconds: 900),
        maxRetries: 0,
      );
      expect(ok, isFalse, reason: 'playing=true + position>0 但进度没推进，不算真的出声');
    });

    test('进度在推进但没有输出路由（没有可输出设备）：不算出声', () async {
      PlaybackController.audioOutputReadyHook = () async => false;
      await primePlaying();
      final ok = await PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: 0,
        verify: true,
        timeout: const Duration(seconds: 3),
        maxRetries: 0,
      );
      expect(ok, isFalse, reason: '播放器时钟在走 ≠ 扬声器有声音');
    });

    test('验收期间出现新的播放意图：旧验收立即停手', () async {
      await primePlaying();
      final before = PlaybackController.intent;
      final future = PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: 0,
        verify: true,
        timeout: const Duration(seconds: 3),
        maxRetries: 0,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      PlaybackController.beginIntent();
      expect(await future, isFalse, reason: '新意图到来后旧验收不得再往前推');
      expect(PlaybackController.intent, before + 1);
    });
  });

  group('用户手点播放的出声验收（playWithVerify）', () {
    Future<void> pauseThenSettle() async {
      await player.pause();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.playing, isFalse, reason: '前置: 已暂停');
    }

    test('正常起播通过验收：返回 true，playing=true', () async {
      await primePlaying();
      await pauseThenSettle();
      final ok = await PlayerUtils.playWithVerify(timeout: const Duration(seconds: 3));
      expect(ok, isTrue);
      expect(player.playing, isTrue);
    });

    test('起播后进度不推进（音频会话激活失败的假死）：重激活会话并补一次 pause+play', () async {
      await primePlaying();
      await pauseThenSettle();
      fake.stalled = true;
      fake.stallPosition = const Duration(seconds: 30);
      final playsBefore = fake.playCalls;
      final pausesBefore = fake.pauseCalls;

      final ok = await PlayerUtils.playWithVerify(
        timeout: const Duration(milliseconds: 500),
        maxRetries: 1,
      );
      expect(ok, isFalse, reason: '进度不推进不能算播放成功');
      expect(fake.playCalls, greaterThanOrEqualTo(playsBefore + 2),
          reason: '验收不过要重新激活会话再补一次 play（旧版只发一次就再也不管）');
      expect(fake.pauseCalls, greaterThan(pausesBefore),
          reason: '重试前先把可能残留的 playing=true 规范成 pause，否则 play 会被本地短路');
    });

    test('正在播时 playWithVerify 幂等：不 pause 也不重发 play', () async {
      await primePlaying();
      final playsBefore = fake.playCalls;
      final pausesBefore = fake.pauseCalls;
      final ok = await PlayerUtils.playWithVerify(timeout: const Duration(milliseconds: 300));
      expect(ok, isTrue);
      expect(fake.playCalls, playsBefore, reason: '幂等「播放」不能重新下发 play');
      expect(fake.pauseCalls, pausesBefore, reason: '正在播时收到「播放」绝不能变成暂停');
    });

    test('验收期间用户又按了暂停（新意图）：立即停手，不再补发 play', () async {
      await primePlaying();
      await pauseThenSettle();
      fake.stalled = true;
      fake.stallPosition = const Duration(seconds: 30);
      final playsBefore = fake.playCalls;
      final future = PlayerUtils.playWithVerify(
        timeout: const Duration(milliseconds: 600),
        maxRetries: 1,
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      PlaybackController.beginIntent(); // 用户暂停/切集 → noteUserPause 会 beginIntent
      expect(await future, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(fake.playCalls, playsBefore + 1, reason: '意图变了就不能再补第二次 play');
    });
  });

  group('PlaybackProgressProbe', () {
    test('同一集连续推进 ≥ 阈值才算推进', () {
      final probe = PlaybackProgressProbe();
      expect(probe.sample(Duration.zero), isFalse);
      expect(probe.sample(const Duration(milliseconds: 400)), isFalse);
      expect(probe.sample(const Duration(milliseconds: 900)), isTrue);
    });

    test('残留的非零位置不动：不算推进', () {
      final probe = PlaybackProgressProbe();
      probe.sample(const Duration(seconds: 300));
      probe.sample(const Duration(seconds: 300));
      expect(probe.advanced, isFalse);
    });

    test('位置回跳（换集/回卷）重新起算基线', () {
      final probe = PlaybackProgressProbe();
      probe.sample(const Duration(seconds: 300));
      probe.sample(const Duration(milliseconds: 100));
      expect(probe.sample(const Duration(milliseconds: 500)), isFalse);
      expect(probe.sample(const Duration(milliseconds: 950)), isTrue);
    });

    test('reset 之后从新位置重新计', () {
      final probe = PlaybackProgressProbe();
      probe.sample(const Duration(seconds: 10));
      probe.sample(const Duration(seconds: 11));
      probe.reset();
      expect(probe.sample(const Duration(seconds: 11)), isFalse, reason: '重设后第一次只是建基线');
      expect(probe.sample(const Duration(seconds: 12)), isTrue);
    });
  });
}

class _ControlTestPlatform extends JustAudioPlatform {
  int playCalls = 0;
  int pauseCalls = 0;
  Completer<void>? pauseGate;

  /// true = 播放器假死：进度被钉在 [stallPosition]，不往前走。
  bool stalled = false;
  Duration stallPosition = Duration.zero;
  _ControlTestPlayer? current;

  void reset() {
    playCalls = 0;
    pauseCalls = 0;
    releasePauseGate();
    stalled = false;
    stallPosition = Duration.zero;
    current?.stopStall();
  }

  void releasePauseGate() {
    final gate = pauseGate;
    pauseGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final p = _ControlTestPlayer(this, request.id);
    current = p;
    return p;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(DisposePlayerRequest request) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(DisposeAllPlayersRequest request) async =>
      DisposeAllPlayersResponse();
}

class _ControlTestPlayer extends AudioPlayerPlatform {
  _ControlTestPlayer(this.platform, super.id);

  static const Duration _duration = Duration(minutes: 20);

  final _ControlTestPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Timer? _stallTimer;
  int _index = 0;
  bool _playing = false;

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

  void stopStall() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  void _syncStall() {
    stopStall();
    if (!platform.stalled || !_playing) return;
    // 卡住的播放器：每 200ms 把位置重新钉回 stallPosition，采样到的进度不增长。
    _stallTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      _emit(ProcessingStateMessage.ready, platform.stallPosition, index: _index);
    });
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _index = request.initialIndex ?? 0;
    _emit(ProcessingStateMessage.ready, Duration.zero, index: _index);
    return LoadResponse(duration: _duration);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    _playing = true;
    _emit(
      ProcessingStateMessage.ready,
      platform.stalled ? platform.stallPosition : const Duration(milliseconds: 500),
      index: _index,
    );
    _syncStall();
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.pauseCalls++;
    _playing = false;
    stopStall();
    final gate = platform.pauseGate;
    if (gate != null) await gate.future;
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _index = request.index ?? _index;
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
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    stopStall();
    return DisposeResponse();
  }
}