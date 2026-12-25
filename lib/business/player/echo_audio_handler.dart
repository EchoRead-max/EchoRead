import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';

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
    _broadcastQueueAndItem();
    _broadcast();
  }

  final AudioPlayer player;

  /// 控制命令路由（main 的 handleAppIntent）：
  /// 'play' / 'pause' / 'next' / 'prev'。
  final Future<void> Function(String method) onCommand;

  StreamSubscription<PlaybackEvent>? _eventSub;
  StreamSubscription<SequenceState>? _sequenceSub;

  static AudioServiceConfig config() => AudioServiceConfig(
    androidNotificationChannelId: 'com.echoread.listener',
    androidNotificationChannelName: 'Audio playback',
    androidNotificationOngoing: true,
    androidStopForegroundOnPause: false,
  );

  MediaItem? get _currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is MediaItem) return tag;
    // 非 MediaItem 源：给锁屏一个占位条目，避免通知栏空白/报错。
    return const MediaItem(id: 'echoread-current', title: 'EchoRead');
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
        return AudioProcessingState.idle;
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
      if (index != null && index != player.currentIndex) {
        final len = player.sequenceState.sequence.length;
        if (index < 0 || index >= len) return;
        await player.seek(position, index: index);
        if (player.playing) {
          // completed 残留标志在切集 seek 后依然可能卡住出声：统一 pause+play。
          await PlayerUtils.ensureAudibleAfterSkip();
        }
        _broadcast();
        return;
      }
      await player.seek(position);
      _broadcast();
    } catch (e) {
      // 锁屏/耳机遥控的 seek 出错不能成为未捕获异步异常。
      LogUtils.loge('PLAYER', 'audio handler seek failed: $e');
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
    await _eventSub?.cancel();
    await _sequenceSub?.cancel();
    _eventSub = null;
    _sequenceSub = null;
  }
}
