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

  static Future<void> play() async {
    try {
      await player.play();
    } catch (e) {
      LogUtils.loge('PLAYER', 'play failed: $e');
    }
  }

  static Future<void> pause() async {
    try {
      await player.pause();
    } catch (e) {
      LogUtils.loge('PLAYER', 'pause failed: $e');
    }
  }

  static Future<void> seek(Duration position, {int? index}) async {
    try {
      await player.seek(position, index: index);
    } catch (e) {
      LogUtils.loge('PLAYER', 'seek failed: $e');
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
