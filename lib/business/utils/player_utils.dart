import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;

import '../../main.dart';

class PlayerUtils {
  static MediaItem? getCurrentMediaItem() {
    final tag = player.sequenceState.currentSource?.tag;
    // 不是 WebDAV 的源可能没带 MediaItem tag：别让一个转型异常把进度节拍打断。
    return tag is MediaItem ? tag : null;
  }

  static Map<String, dynamic>? getCurrentExtraMap() {
    return getCurrentMediaItem()?.extras;
  }

  // 播放器调用兜底：真正的播放错误由 player.errorStream 统一恢复和提示，
  // 这里只防止 Future 抛错变成未处理异步异常（UI 层大量 fire-and-forget 调用）。

  /// 发起播放并立即返回。
  ///
  /// just_audio 的 `play()` Future 要到暂停/停止/播完才完成：`await` 它会把页面、
  /// 恢复链路、睡眠恢复全部挂在「播放中」，表现为点播放没反应、切书卡加载。
  /// 所有「发起播放」的入口都必须走这里；只有确实要等播放结束的场景才需要等待。
  static void startPlayback() {
    try {
      unawaited(player.play().catchError((Object e) {
        LogUtils.loge('PLAYER', 'play failed: $e');
      }));
    } catch (e) {
      LogUtils.loge('PLAYER', 'play failed: $e');
    }
  }

  /// 兼容旧调用：签名不变，但语义改为非阻塞启动（立即返回）。
  static Future<void> play() async {
    startPlayback();
  }

  /// 「播完/残留 true 之后让它出声」的专用入口：先 pause 再 play。
  ///
  /// just_audio 的 `play()` 开头就有 `if (playing) return`（0.10.6 源码 1084
  /// 行）：Dart 侧的 playing 标志在 completed 后是残留的 true，直接调 play()
  /// 会在本地短路、**根本不会发到平台**——「切到下一集/回卷了却没声」的真根因。
  /// 先 pause 把标志翻成 false（completed/paused 时平台 rate 本来就是 0，这一下
  /// 无害），再 startPlayback 才会真正发出平台 play 请求。载入路径早就用同一
  /// 招（completed 先 pause 再装队列），这里把它补到所有切集/重播路径上。
  static Future<void> ensureAudibleAfterSkip() async {
    try {
      await player.pause().timeout(const Duration(seconds: 2));
    } catch (e) {
      LogUtils.loge('PLAYER', 'pre-play pause failed: $e');
    }
    startPlayback();
  }

  /// 真正暂停并返回结果。睡眠定时 / 失败恢复需要知道「是否真的停住了」，
  /// 不能像旧版那样吞掉异常后当成暂停成功。
  static Future<bool> pauseWithResult() async {
    try {
      await player.pause();
      return !player.playing;
    } catch (e) {
      LogUtils.loge('PLAYER', 'pause failed: $e');
      return false;
    }
  }

  static Future<void> pause() async {
    await pauseWithResult();
  }

  static Future<void> seek(Duration position, {int? index}) async {
    await seekWithResult(position, index: index);
  }

  /// 真正 seek 并返回是否成功：睡眠恢复需要知道「有没有真的跳到记录的位置」，
  /// 失败时不能把停止记录清掉。
  static Future<bool> seekWithResult(Duration position, {int? index}) async {
    try {
      await player.seek(position, index: index);
      return true;
    } catch (e) {
      LogUtils.loge('PLAYER', 'seek failed: $e');
      return false;
    }
  }

  static Future<void> setSpeed(double speed) async {
    try {
      await player.setSpeed(speed);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setSpeed failed: $e');
    }
  }

  static Future<void> setLoopMode(LoopMode mode) async {
    try {
      await player.setLoopMode(mode);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setLoopMode failed: $e');
    }
  }

  static Future<void> next() async {
    try {
      await player.seekToNext();
    } catch (e) {
      LogUtils.loge('PLAYER', 'next failed: $e');
    }
  }

  static Future<void> previous() async {
    try {
      await player.seekToPrevious();
    } catch (e) {
      LogUtils.loge('PLAYER', 'previous failed: $e');
    }
  }

  static Future<void> setVolume(double volume) async {
    try {
      await player.setVolume(volume);
    } catch (e) {
      LogUtils.loge('PLAYER', 'setVolume failed: $e');
    }
  }
}
