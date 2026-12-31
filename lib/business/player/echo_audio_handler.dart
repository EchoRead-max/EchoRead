import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import 'package:echoread/business/player/audio_source_provider.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/utils/log_utils.dart';

/// 自研锁屏/控制中心 AudioHandler（替代原后台播放插件）。
///
/// 为什么自研：原插件在 completed 态只 seek 到第 0 集，之后 `if (!_playing)`
/// 才发 play——completed 后 _playing 是残留 true，seek 之后再无 play 请求
/// → 锁屏按「播放」不出声（插件层无法修）。
/// 这里把控制命令全部转交 [onCommand]（main 的 handleAppIntent），复用
/// 「completed 回卷重播 / pause 幂等 / skipEpisode 序列下标兜底」整套已验证
/// 路径；媒体信息与播放状态从 [player] 流广播。
///
/// 与原插件的差异：tag 不再强制 MediaItem（非 MediaItem 的源以占位条目显示，
/// 不参与队列导航）。
class EchoAudioHandler extends BaseAudioHandler with SeekHandler {
  EchoAudioHandler({required this.player, required this.onCommand}) {
    _eventSub = player.playbackEventStream.listen((PlaybackEvent _) => _broadcast(), onError: (Object e, StackTrace st) {
      LogUtils.loge('PLAYER', 'playbackEvent error: $e');
    });
    _sequenceSub = player.sequenceStateStream.listen((_) => _broadcastQueueAndItem());
    // 队列写（换书/重载）收尾时补一次广播：写锁期间把内部 idle 报成 loading，
    // 若装载最终失败停在 idle，得在这里把它报回 idle，否则锁屏会一直转圈。
    PlayerQueueCoordinator.writeRevision.addListener(_onQueueWriteDone);
    _broadcastQueueAndItem();
    _broadcast();
  }

  final AudioPlayer player;

  /// 控制命令路由（main 的 handleAppIntent）：
  /// 'play' / 'pause' / 'next' / 'prev'。
  final Future<void> Function(String method) onCommand;

  StreamSubscription<PlaybackEvent>? _eventSub;
  StreamSubscription<SequenceState>? _sequenceSub;
  bool _disposed = false;

  void _onQueueWriteDone() {
    if (_disposed) return;
    _broadcast();
  }

  static AudioServiceConfig config() => AudioServiceConfig(
    androidNotificationChannelId: 'com.echoread.listener',
    androidNotificationChannelName: 'Audio playback',
    androidNotificationOngoing: true,
    androidStopForegroundOnPause: false,
  );

  MediaItem? get _currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is MediaItem) return _withDuration(tag);
    // 非 MediaItem 源：给锁屏一个占位条目，避免通知栏空白/报错。
    return _withDuration(const MediaItem(id: 'echoread-current', title: 'EchoRead'));
  }

  /// 锁屏/通知的媒体条目必须带时长：iOS 的 MPMediaItemPropertyPlaybackDuration
  /// 和 Android 的 MediaMetadata 时长都取自这里，缺了它锁屏进度条没有总时长、
  /// 拖不动（显示 0:00）。时长要等装载后才知道，所以广播时补齐。
  MediaItem _withDuration(MediaItem item) {
    final d = player.duration;
    if (d == null || d <= Duration.zero) return item;
    if (item.duration == d) return item;
    return item.copyWith(duration: d);
  }

  /// 当前条目已知时长后补发一次 mediaItem（id 不变，只补 duration）。
  void _syncItemDuration() {
    final current = mediaItem.value;
    if (current == null) return;
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.id != current.id) return;
    final d = player.duration;
    if (d == null || d <= Duration.zero || current.duration == d) return;
    mediaItem.add(current.copyWith(duration: d));
  }

  List<MediaItem> get _queueItems {
    final seq = player.sequenceState.sequence;
    final items = <MediaItem>[];
    for (var i = 0; i < seq.length; i++) {
      final tag = seq[i].tag;
      items.add(tag is MediaItem ? tag : MediaItem(id: 'echoread-item-$i', title: 'EchoRead'));
    }
    return items;
  }

  AudioProcessingState get _procState {
    switch (player.processingState) {
      case ProcessingState.idle:
        // 换书/重载途中的内部 stop 不是用户要停：报 idle 会让 audio_service
        // 拆掉通知与 MediaSession（Android 还会 stopSelf），后台切集时锁屏
        // 卡片整个消失再重建（Android 12+ 后台重拉前台服务还会被系统拦）。
        // 队列写锁还在跑就按 loading 报，写锁收尾由 writeRevision 再报一次。
        return PlayerQueueCoordinator.queueWriteInFlight
            ? AudioProcessingState.loading
            : AudioProcessingState.idle;
      case ProcessingState.loading:
        return AudioProcessingState.loading;
      case ProcessingState.buffering:
        return AudioProcessingState.buffering;
      case ProcessingState.ready:
        return AudioProcessingState.ready;
      case ProcessingState.completed:
        return AudioProcessingState.completed;
    }
  }

  void _broadcast() {
    final proc = _procState;
    // completed 后 just_audio 的 playing 仍是残留 true：照实广播会让锁屏/
    // 通知栏显示「暂停」按钮，系统媒体键（BaseAudioHandler.click）也会
    // 误走 pause 分支——播完后按播放反而先暂停。completed 一律按未播放报。
    final isPlaying = player.playing && proc != AudioProcessingState.completed;
    playbackState.add(PlaybackState(
      processingState: proc,
      playing: isPlaying,
      // 原生端拿 updatePosition + updateTime 自己插值，秒级够用。
      updatePosition: player.position,
      bufferedPosition: player.bufferedPosition,
      speed: player.speed,
      queueIndex: player.currentIndex,
      // ❗必须显式传 controls：audio_service 原生端只按 controls 里的 action
      // 位启用远程指令（iOS MPRemoteCommandCenter 的 enabled + addTarget、
      // Android 通知栏 Action 列表与 MediaSession SKIP_TO_PREV/NEXT 位）。
      // 空 controls 会导致：Android 通知栏一个按钮都没有、MediaSession 不
      // 声明切集能力（车载/蓝牙 AVRCP 切不了集）；iOS 锁屏/控制中心
      // 播放、暂停、上一集、下一集全部 disabled 且摘掉 target（点了没反应）。
      controls: [
        MediaControl.skipToPrevious,
        isPlaying ? MediaControl.pause : MediaControl.play,
        MediaControl.skipToNext,
      ],
      androidCompactActionIndices: const [0, 1, 2],
      systemActions: const {
        MediaAction.seek,
        MediaAction.play,
        MediaAction.pause,
        MediaAction.playPause,
        MediaAction.skipToPrevious,
        MediaAction.skipToNext,
      },
    ));
    _syncItemDuration();
  }

  void _broadcastQueueAndItem() {
    final items = _queueItems;
    queue.add(items);
    mediaItem.add(_currentItem);
  }

  /// 把控制命令交给统一入口；命令里的异常不能变成未捕获异步异常。
  Future<void> _dispatch(String method) async {
    try {
      await onCommand(method);
    } catch (e) {
      LogUtils.loge('PLAYER', 'audio handler command $method failed: $e');
    }
  }

  // ------------------------------------------------------------ 遥控命令

  @override
  Future<void> play() async {
    // completed 残留 playing=true 的短路问题在这里被根治：
    // handleAppIntent('play') 的 completed 分支会回卷重播并 pause+play。
    await _dispatch('play');
  }

  @override
  Future<void> pause() async {
    await _dispatch('pause');
  }

  @override
  Future<void> skipToNext() async {
    await _dispatch('next');
  }

  @override
  Future<void> skipToPrevious() async {
    await _dispatch('prev');
  }

  /// 通知栏/锁屏点选队列条目：BaseAudioHandler 默认是空实现（点了没反应）。
  @override
  Future<void> skipToQueueItem(int index) async {
    final len = player.sequenceState.sequence.length;
    if (index < 0 || index >= len) return;
    await seek(Duration.zero, index: index);
  }

  /// 锁屏进度条拖动 / 点选队列条目。
  @override
  Future<void> seek(Duration position, {int? index}) async {
    try {
      final currentIndex = player.sequenceState.currentIndex ?? player.currentIndex;
      final source = AudioSourceProviders.forTag(player.sequenceState.currentSource?.tag);
      if (index != null && index != currentIndex) {
        final len = player.sequenceState.sequence.length;
        if (index < 0 || index >= len) return;
        final seconds = position.inMilliseconds / 1000.0;
        if (source != null) {
          // 三模式统一路由：锁屏/控制中心点选条目与前台切集同口径，验证目标集真正出声。
          final switched = await PlaybackRouter.switchToIndex(index, position: seconds);
          if (!switched) LogUtils.loge('PLAYER', 'audio handler switch not audible at $index');
        } else {
          // 非 WebDAV/百度源（含测试注入的独立 AudioPlayer）：直接操作本 handler 的
          // 播放器实例并等 loading 结束，不走全局 player 的 PlayerUtils。
          final ok = await _seekOwnPlayer(position, index: index);
          if (!ok) LogUtils.loge('PLAYER', 'audio handler seek failed at $index');
        }
        _broadcast();
        return;
      }
      // 锁屏进度条拖动：loading 态下 just_audio 的 seek 会静默空操作，
      // 等 loading 结束再下发，拖了才有反应。
      final ok = await _seekOwnPlayer(position);
      // 拖进度是用户明确的操作：重置无操作睡眠定时、清掉暂停回退基线并
      // 立刻落盘（同播放页进度条口径）。
      if (ok) PlaybackRouter.noteUserSeek(position);
      _broadcast();
    } catch (e) {
      // 锁屏/耳机遥控的 seek 出错不能成为未捕获异步异常。
      LogUtils.loge('PLAYER', 'audio handler seek failed: $e');
    }
  }

  /// 操作本 handler 自己的 [player]（production 就是全局 player；测试里是注入实例）。
  /// loading 态下 just_audio 的 seek 会静默空操作，先等 loading 结束；带 index 时
  /// 再确认 currentIndex 真落到目标，超时返回 false。
  Future<bool> _seekOwnPlayer(Duration position, {int? index}) async {
    try {
      if (player.processingState == ProcessingState.loading) {
        final deadline = DateTime.now().add(const Duration(seconds: 8));
        while (player.processingState == ProcessingState.loading) {
          if (DateTime.now().isAfter(deadline)) {
            LogUtils.logw('PLAYER', 'audio handler seek dropped: still loading (index=$index)');
            return false;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (player.processingState == ProcessingState.idle) return false;
      }
      // 和切集/暂停/静音跳转共用统一串行队列：锁屏拖动进度不能在原生层
      // 插到 pause / 换队列之间（否则拖动会被旧操作覆盖或反过来覆盖用户新意图）。
      final seeked = await PlaybackController.serialized('handler-seek', () async {
        if (player.processingState == ProcessingState.idle ||
            player.processingState == ProcessingState.loading) {
          return false;
        }
        await player.seek(position, index: index).timeout(const Duration(seconds: 5));
        return true;
      });
      if (!seeked) return false;
      if (index == null) return true;
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        final current = player.sequenceState.currentIndex ?? player.currentIndex;
        if (current == index) return true;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      LogUtils.logw('PLAYER', 'audio handler seek index not applied: want=$index current=${player.currentIndex}');
      return false;
    } catch (e) {
      LogUtils.loge('PLAYER', 'audio handler seek failed: $e');
      return false;
    }
  }

  @override
  Future<void> stop() async {
    // 走统一暂停意图：记录「用户主动暂停」，自动续播/等网恢复才会让位。
    await _dispatch('pause');
    // stopped 态收掉通知与控制中心；进程保持存活以维持后台暂停显示。
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
  }

  /// 释放流订阅（热重启/测试里重建 handler 时用）。
  Future<void> dispose() async {
    _disposed = true;
    PlayerQueueCoordinator.writeRevision.removeListener(_onQueueWriteDone);
    await _eventSub?.cancel();
    await _sequenceSub?.cancel();
    _eventSub = null;
    _sequenceSub = null;
  }
}
