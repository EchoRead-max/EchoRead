import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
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

  /// 最近一次确认的播放点快照（1 秒节拍刷新）。章节切换时它还停在上一集——
  /// 切集触发的暂停要用它记录「上一集停在哪」，不能用已经跳到新一集的实时点。
  static WebDavPlayPoint? _snapshot;
  static int _snapshotIndex = -1;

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
      if (index == _armedStartIndex) {
        // 还在同一集：刷新快照（章节结束暂停要用「上一集」的最后位置）。
        _refreshSnapshot();
        return;
      }
      // 章节切换（含手动切下一章）→ 暂停并解除。停止点用切换前的快照。
      unawaited(_firePause('chapter_end'));
    });
  }

  /// 刷新播放点快照。已经切集后不再覆盖（保留上一集的最后位置给停止记录）。
  static void _refreshSnapshot() {
    final idx = _player?.currentIndex;
    if (idx != null && _snapshotIndex >= 0 && idx != _snapshotIndex) return;
    final p = WebDavPlayback.currentPoint();
    if (p == null || p.filePath.isEmpty) return;
    _snapshot = p;
    if (idx != null) _snapshotIndex = idx;
  }

  /// 倒计时模式。
  static void start(Duration duration) {
    cancel();
    _endTime = DateTime.now().add(duration);
    _startPoint = WebDavPlayback.currentPoint();
    _refreshSnapshot();
    _tick();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  /// "当前章节播完暂停"模式。
  static void armChapterEnd() {
    cancel();
    _stopAtChapterEnd = true;
    _startPoint = WebDavPlayback.currentPoint();
    _refreshSnapshot();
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
    _snapshot = null;
    _snapshotIndex = -1;
    _restoreVolume();
  }

  /// 定时开着、但开始时还没有书在播（先定定时、后按播放）：等真正播上了再记起点。
  static bool get needsStartPoint => isActive && _startPoint == null;

  static void noteStart(WebDavPlayPoint point) {
    if (isActive) _startPoint = point;
    _refreshSnapshot();
  }

  static void _tick() {
    final end = _endTime;
    if (end == null) return;
    _refreshSnapshot();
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
      unawaited(PlayerUtils.setVolume((base * factor).clamp(0.0, 1.0)));
    }
  }

  static void _restoreVolume() {
    final v = _volumeBeforeFade;
    _volumeBeforeFade = null;
    if (v != null) {
      unawaited(PlayerUtils.setVolume(v));
    }
  }

  static bool _firing = false;

  /// 定时到了：等真正暂停住、记准停止位置，再恢复音量收尾。
  /// 顺序必须「先暂停（静音态）、后恢复音量」，反了会在原音量上出一声。
  /// 暂停结果用 [PlayerUtils.pauseWithResult] 确认：**成功才写停止记录**——
  /// 暂停失败时写入的位置是不对的，会让第二天的「回到定时开始的地方」废掉。
  /// 失败时保持定时武装（timer 模式下一秒重试；章节结束模式等下次切集），
  /// 用户手动取消时音量照常恢复。
  static Future<void> _firePause(String reason) async {
    if (_firing) return;
    _firing = true;
    try {
      LogUtils.log('WEBDAV', 'sleep timer fired ($reason)');
      var paused = false;
      try {
        paused = await PlayerUtils.pauseWithResult();
      } catch (e) {
        LogUtils.log('WEBDAV', 'sleep pause failed: $e');
      }
      if (paused) {
        _recordStop(reason);
        cancel();
      } else {
        LogUtils.log('WEBDAV', 'sleep pause not confirmed: keep armed, no stop record');
        if (reason == 'timer') {
          _ticker?.cancel();
          _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
        }
      }
    } finally {
      _firing = false;
    }
  }

  /// 记下停在哪儿、从哪儿开始的。只有定时期间确实在听 WebDAV 的书才记。
  /// 停止点优先用快照：章节结束模式在切集瞬间触发，实时点已经是新一集的
  /// 位置，必须用切换前那一集的最后位置（快照）才算「停在哪」。
  static void _recordStop(String reason) {
    final stop = _snapshot ?? WebDavPlayback.currentPoint();
    if (stop == null || stop.filePath.isEmpty) return;
    final start = _startPoint;
    // 开始时没在播这本书（比如中途换了书/换了服务器）：那「定时开始的地方」
    // 就以这本书里能找到的最早位置为准，记成和停止点一样。
    final startIdentity = start == null
        ? null
        : BookIdentity(scopeKey: start.scopeKey, bookPath: start.bookPath);
    final stopIdentity = BookIdentity(scopeKey: stop.scopeKey, bookPath: stop.bookPath);
    final effectiveStart = (startIdentity == null ||
            !stopIdentity.matches(startIdentity, currentScopeKey: stop.scopeKey))
        ? stop
        : start!;
    WebDavStore.saveSleepStop(WebDavSleepStop(
      bookPath: stop.bookPath,
      bookName: stop.bookName,
      scopeKey: stop.scopeKey,
      startFilePath: effectiveStart.filePath,
      startPosition: effectiveStart.position,
      stopFilePath: stop.filePath,
      stopPosition: stop.position,
      mode: reason == 'chapter_end' ? 'chapter' : 'timer',
      stoppedAt: DateTime.now().toIso8601String(),
    ));
  }

  // _armedStartIndex 语义：>=0 已武装基准章节；-1 未激活；-2 已激活待武装（等首个 index）
}
