import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

/// 睡眠定时器：倒计时或"当前章节结束"后自动暂停播放。
/// 全局作用于 [AudioPlayer]。
///
/// 倒计时模式最后 [_fadeSeconds] 秒音量线性渐弱到 0 再暂停（听书 APP 行业标配，
/// 避免睡着后被硬暂停惊醒）；暂停/取消后音量恢复原值。"章节结束"模式不渐弱
/// （章节边界本身就是自然缓冲）。
///
/// 定时停下时记一笔现场（[WebDavSleepStop]）：定时是从哪一集的什么位置开始的、
/// 停在了哪里。很多人开着定时就睡着了，第二天除了接着上次的位置听，还可以选择
/// 回到「定时开始的地方」重听。
class WebDavSleepTimer {
  WebDavSleepTimer._();

  static const int _fadeSeconds = 30;

  static Timer? _ticker;
  static DateTime? _endTime;
  static bool _stopAtChapterEnd = false;
  static StreamSubscription<int?>? _indexSub;
  static int _armedStartIndex = -1;
  static AudioPlayer? _player;

  /// 渐弱前的原始音量（暂停/取消后恢复）。
  static double? _volumeBeforeFade;

  /// 定时开始时播到哪儿了（只记 WebDAV 的书）。停下时据此写 [WebDavSleepStop]。
  static WebDavPlayPoint? _startPoint;

  /// 剩余时间（倒计时模式）；null 表示未激活或"章节结束"模式。
  static final ValueNotifier<Duration?> remaining = ValueNotifier<Duration?>(null);

  /// "章节结束"模式是否激活。
  static final ValueNotifier<bool> chapterEndArmed = ValueNotifier<bool>(false);

  /// 是否激活（任一模式）。
  static bool get isActive => _endTime != null || _stopAtChapterEnd;

  /// main() 里调用一次：接全局 player，监听章节切换。
  static void init(AudioPlayer player) {
    _player = player;
    _indexSub?.cancel();
    _indexSub = player.currentIndexStream.listen((index) {
      if (!_stopAtChapterEnd) return;
      if (index == null) return;
      // -2 = 激活时还没有章节在播：首次拿到 index 只做武装，不触发
      if (_armedStartIndex == -2) {
        _armedStartIndex = index;
        return;
      }
      // 章节切换（含手动切下一章）→ 暂停并解除
      if (_armedStartIndex >= 0 && index != _armedStartIndex) {
        unawaited(_firePause('chapter_end'));
      }
    });
  }

  /// 倒计时模式。
  static void start(Duration duration) {
    cancel();
    _endTime = DateTime.now().add(duration);
    _startPoint = WebDavPlayback.currentPoint();
    _tick();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  /// "当前章节播完暂停"模式。
  static void armChapterEnd() {
    cancel();
    _stopAtChapterEnd = true;
    _startPoint = WebDavPlayback.currentPoint();
    final idx = _player?.currentIndex;
    // -2 表示尚未武装（激活时队列无当前位置，等首个 index 到来再定基准）
    _armedStartIndex = idx ?? -2;
    chapterEndArmed.value = true;
  }

  static void cancel() {
    _ticker?.cancel();
    _ticker = null;
    _endTime = null;
    _stopAtChapterEnd = false;
    _armedStartIndex = -1;
    remaining.value = null;
    chapterEndArmed.value = false;
    _startPoint = null;
    _restoreVolume();
  }

  /// 定时开着、但开始时还没有书在播（先定定时、后按播放）：等真正播上了再记起点。
  static bool get needsStartPoint => isActive && _startPoint == null;

  static void noteStart(WebDavPlayPoint point) {
    if (isActive) _startPoint = point;
  }

  static void _tick() {
    final end = _endTime;
    if (end == null) return;
    final left = end.difference(DateTime.now());
    if (left <= Duration.zero) {
      // 先停表再触发，避免等待暂停完成期间下一跳又进来重复触发。
      _ticker?.cancel();
      unawaited(_firePause('timer'));
      return;
    }
    remaining.value = left;

    // 最后 30 秒线性渐弱（从当前音量降到 0）
    final player = _player;
    if (player != null && left.inSeconds <= _fadeSeconds) {
      _volumeBeforeFade ??= player.volume;
      final base = _volumeBeforeFade ?? 1.0;
      final factor = left.inSeconds / _fadeSeconds;
      player.setVolume((base * factor).clamp(0.0, 1.0));
    }
  }

  static void _restoreVolume() {
    final v = _volumeBeforeFade;
    _volumeBeforeFade = null;
    if (v != null) {
      try {
        _player?.setVolume(v);
      } catch (e) {
        LogUtils.log('WEBDAV', 'restore volume failed: $e');
      }
    }
  }

  static bool _firing = false;

  /// 定时到了：等真正暂停住、记准停止位置，再恢复音量收尾。
  /// 顺序必须「先暂停（静音态）、后恢复音量」，反了会在原音量上出一声。
  static Future<void> _firePause(String reason) async {
    if (_firing) return;
    _firing = true;
    try {
      LogUtils.log('WEBDAV', 'sleep timer fired ($reason)');
      try {
        await _player?.pause();
      } catch (e) {
        LogUtils.log('WEBDAV', 'sleep pause failed: $e');
      }
      _recordStop(reason);
      cancel();
    } finally {
      _firing = false;
    }
  }

  /// 记下停在哪儿、从哪儿开始的。只有定时期间确实在听 WebDAV 的书才记。
  static void _recordStop(String reason) {
    final stop = WebDavPlayback.currentPoint();
    if (stop == null || stop.filePath.isEmpty) return;
    var start = _startPoint;
    // 开始时没在播这本书（比如中途换了书）：那「定时开始的地方」就以这本书里
    // 能找到的最早位置为准，记成和停止点一样。
    if (start == null || start.bookPath != stop.bookPath) start = stop;
    WebDavStore.saveSleepStop(WebDavSleepStop(
      bookPath: stop.bookPath,
      bookName: stop.bookName,
      startFilePath: start.filePath,
      startPosition: start.position,
      stopFilePath: stop.filePath,
      stopPosition: stop.position,
      mode: reason == 'chapter_end' ? 'chapter' : 'timer',
      stoppedAt: DateTime.now().toIso8601String(),
    ));
  }

  // _armedStartIndex 语义：>=0 已武装基准章节；-1 未激活；-2 已激活待武装（等首个 index）
}
