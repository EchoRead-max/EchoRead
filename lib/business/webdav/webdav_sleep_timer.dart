import 'dart:async';

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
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
///
/// 整本书是一个 M4B / MP3、章节写在文件里的时候，「本章」是文件里的一章：跨章
/// 不会切集，靠播放位置节拍（1 秒一个、只在播放时来）看位置，播到武装时那一章
/// 的终点就停。手动跳到别的一章，就以跳过去的那一章为准。
///
/// 节能：这里没有任何常驻的秒级定时器。锁屏听书时音频把进程保活，Dart 的
/// Timer.periodic 每秒都会唤醒一次 CPU，一晚上上万次空转；所以倒计时用一次性
/// 定时器踩点（到点 + 渐弱台阶）、「按章停」挂播放时才有的位置节拍、剩余时间
/// 的每秒刷新只在有界面看（前台）的时候跑。
class WebDavSleepTimer {
  WebDavSleepTimer._();

  static const int _fadeSeconds = 30;

  /// 倒计时到点的一次性定时器（暂停失败后的重试也用它）。
  static Timer? _endTimer;

  /// 渐弱台阶的一次性定时器（最后 30 秒每 6 秒一档）。
  static final List<Timer> _fadeTimers = <Timer>[];

  /// 剩余时间的显示节拍：只在前台跑（后台没人看；到点/渐弱都有一次性定时器）。
  static Timer? _displayTicker;

  /// 「章节结束」模式的位置节拍（1 秒一个、播放时才有；暂停/解除即停）。
  static StreamSubscription<Duration>? _positionSub;

  static DateTime? _endTime;
  static bool _stopAtChapterEnd = false;
  static StreamSubscription<int?>? _indexSub;
  static int _armedStartIndex = -1;
  static AudioPlayer? _player;

  /// 武装时所在的那一章在文件里的终点（秒）；0 = 当前文件没有内嵌章节，
  /// 或者章节目录还没读到，按整集结束算。
  static double _chapterEnd = 0;
  static String _chapterScope = '';
  static String _chapterFile = '';

  /// 上一秒的位置：两次之间跳了很远说明用户手动拖了进度，不算「播到章末」。
  static double? _lastPosition;

  /// 停止点已经定在章节边界上了：暂停的过程中播放器还会发一串事件，
  /// 这时不许再用实时位置冲掉快照（实时位置比边界晚零点几秒）。
  static bool _snapshotPinned = false;

  /// 「章节结束」模式下正在后台读章节目录的文件（只读一次）。
  static final Set<String> _warming = {};

  /// 渐弱前的原始音量（暂停/取消后恢复）。
  static double? _volumeBeforeFade;

  /// 定时开始时播到哪儿了（只记 WebDAV 的书）。停下时据此写 [WebDavSleepStop]。
  static WebDavPlayPoint? _startPoint;

  /// 到点触发（fire）了几次。测试用：区分「还没到点」和「到点但暂停失败」。
  @visibleForTesting
  static int fires = 0;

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
      _lastPosition = null;
      unawaited(_firePause('chapter_end'));
    });
    // 回前台/进后台：剩余时间的显示节拍只在有界面看（前台）的时候跑。
    AppLifecycle.notifier.addListener(_onLifecycle);
  }

  static void _onLifecycle() {
    if (AppLifecycle.backgrounded) {
      _stopDisplayTicker();
    } else {
      _startDisplayTicker();
    }
  }

  // ------------------------------------------------------------ 节能调度

  /// 一次性定时器踩点：到点暂停、渐弱台阶。不设秒级轮询。
  static void _scheduleCountdown() {
    final end = _endTime;
    if (end == null) return;
    final left = end.difference(DateTime.now());
    if (left <= Duration.zero) {
      _endTimer = Timer(Duration.zero, () => _firePause('timer'));
      return;
    }
    // 渐弱台阶：最后 30 秒每 6 秒一档，从当前音量线性降到 0。
    for (final s in const [30, 24, 18, 12, 6]) {
      final d = left - Duration(seconds: s);
      if (d > Duration.zero) _fadeTimers.add(Timer(d, () => _applyFade(s)));
    }
    if (left <= const Duration(seconds: 30)) _applyFade(left.inSeconds);
    _endTimer = Timer(left, () => _firePause('timer'));
  }

  static void _applyFade(int secondsLeft) {
    final player = _player;
    if (player == null || _endTime == null) return;
    _volumeBeforeFade ??= player.volume;
    final base = _volumeBeforeFade ?? 1.0;
    unawaited(PlayerUtils.setVolume((base * secondsLeft / _fadeSeconds).clamp(0.0, 1.0)));
  }

  /// 「章节结束」的位置节拍：和进度落盘共用同一种 1 秒节拍源；播放时才有，
  /// 暂停时 just_audio 的位置定时器本来就停，解除定时后这里也退订。
  static void _subscribePositionBeat() {
    final player = _player;
    if (player == null || _positionSub != null) return;
    _positionSub = player
        .createPositionStream(
          steps: 1,
          minPeriod: const Duration(seconds: 1),
          maxPeriod: const Duration(seconds: 1),
        )
        .listen((_) {
      if (!_stopAtChapterEnd) return;
      _refreshSnapshot();
      _watchChapterEnd();
    });
  }

  static void _startDisplayTicker() {
    if (_displayTicker != null || AppLifecycle.backgrounded) return;
    if (_endTime == null) return;
    _displayTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      final end = _endTime;
      if (end == null) return _stopDisplayTicker();
      final left = end.difference(DateTime.now());
      remaining.value = left <= Duration.zero ? Duration.zero : left;
    });
  }

  static void _stopDisplayTicker() {
    _displayTicker?.cancel();
    _displayTicker = null;
  }

  /// 刷新播放点快照。已经切集后不再覆盖（保留上一集的最后位置给停止记录）。
  static void _refreshSnapshot() {
    if (_snapshotPinned) return;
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
    _scheduleCountdown();
    _startDisplayTicker();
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
    _armEmbeddedChapter(WebDavPlayback.currentPoint());
    chapterEndArmed.value = true;
    // 文件里带内嵌章节的，跨章不切集：播放时每个位置节拍（1 秒一个）看一眼
    // 位置。先立即对一次表——暂停状态武装也能把章节读出来、把终点对准。
    _watchChapterEnd();
    _subscribePositionBeat();
  }

  static void cancel() {
    fires = 0;
    _endTimer?.cancel();
    _endTimer = null;
    for (final timer in _fadeTimers) {
      timer.cancel();
    }
    _fadeTimers.clear();
    _stopDisplayTicker();
    _positionSub?.cancel();
    _positionSub = null;
    _endTime = null;
    _stopAtChapterEnd = false;
    _armedStartIndex = -1;
    remaining.value = null;
    chapterEndArmed.value = false;
    _startPoint = null;
    _snapshot = null;
    _snapshotIndex = -1;
    _chapterEnd = 0;
    _chapterScope = '';
    _chapterFile = '';
    _lastPosition = null;
    _snapshotPinned = false;
    _warming.clear();
    _restoreVolume();
  }

  /// 定时开着、但开始时还没有书在播（先定定时、后按播放）：等真正播上了再记起点。
  static bool get needsStartPoint => isActive && _startPoint == null;

  static void noteStart(WebDavPlayPoint point) {
    if (isActive) _startPoint = point;
    _refreshSnapshot();
  }

  static void _restoreVolume() {
    final v = _volumeBeforeFade;
    _volumeBeforeFade = null;
    if (v != null) {
      unawaited(PlayerUtils.setVolume(v));
    }
  }

  /// 按当前播放点定「本章」的终点。文件没有内嵌章节（或者还没读到）就是 0。
  static void _armEmbeddedChapter(WebDavPlayPoint? point, [List<WebDavChapter>? chapters]) {
    if (point == null || point.filePath.isEmpty) {
      _chapterEnd = 0;
      return;
    }
    chapters ??= _chaptersOf(point);
    _chapterScope = point.scopeKey;
    _chapterFile = point.filePath;
    final index = chapters == null || chapters.isEmpty ? -1 : chapterIndexAt(chapters, point.position);
    // 终点不明的（最后一章没写）：按整集结束算，等切集事件。
    _chapterEnd = index < 0 ? 0 : chapters![index].endMs / 1000;
    _lastPosition = point.position;
    _snapshotPinned = false;
  }

  static List<WebDavChapter>? _chaptersOf(WebDavPlayPoint point) {
    final book = point.bookPath == '/' ? '' : point.bookPath;
    return WebDavChapters.cached(scopeKey: point.scopeKey, hrefPath: '$book/${point.filePath}');
  }

  /// 「章节结束」模式每秒一瞥：播到武装时那一章的终点就停。章节目录还没读到的
  /// （启动后直接续播、没进过详情页）顺手在后台读，读到了下一秒就能用上。
  static void _watchChapterEnd() {
    final point = WebDavPlayback.currentPoint();
    if (point == null || point.filePath.isEmpty) return;
    final chapters = _chaptersOf(point);
    if (chapters == null) {
      final book = point.bookPath == '/' ? '' : point.bookPath;
      if (_warming.add('$book/${point.filePath}')) unawaited(_warmChapters(point));
      return;
    }
    // 换了文件（目录读出来之前切过集）、或者读出来了还没定过终点：按现在的位置定。
    final sameFile = _chapterFile == point.filePath && _chapterScope == point.scopeKey;
    if (!sameFile || _chapterEnd <= 0 && chapters.isNotEmpty) {
      _armEmbeddedChapter(point, chapters);
      return;
    }
    final last = _lastPosition;
    _lastPosition = point.position;
    if (_chapterEnd <= 0) return;
    // 两次之间跳了好几秒：用户手动拖了进度（比如在详情页点了另一章），不算播到章末，
    // 以拖过去之后所在的那一章为准。
    if (last != null && (point.position - last).abs() > 3) {
      _armEmbeddedChapter(point, chapters);
      return;
    }
    if (point.position >= _chapterEnd - 0.05) {
      // 停止点记在章节边界上：第二天从下一章的开头接着听。
      _snapshotPinned = true;
      _snapshot = (
        scopeKey: point.scopeKey,
        bookPath: point.bookPath,
        bookName: point.bookName,
        filePath: point.filePath,
        index: point.index,
        position: _chapterEnd,
      );
      // 快照钉在章节边界上：暂停要花几百毫秒，这期间的位置节拍不能把快照刷成
      // 实时位置，否则停止记录会落在章末之后（第二天接不上下一章）。
      // （重复触发由 _firePause 的 _firing 挡住，暂停成功后 cancel() 退订节拍。）
      unawaited(_firePause('chapter_end'));
    }
  }

  static Future<void> _warmChapters(WebDavPlayPoint point) async {
    final config = WebDavStore.loadConfig();
    if (config == null) return;
    try {
      await WebDavChapters.loadFile(
        config: config,
        bookPath: point.bookPath,
        entry: WebDavChapters.entryOf(config, point.bookPath, point.filePath),
      );
    } catch (_) {
      // 读不到就按整集结束算，不影响睡眠定时本身。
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
    fires++;
    try {
      LogUtils.log('WEBDAV', 'sleep timer fired ($reason)');
      var paused = false;
      try {
        paused = await PlayerUtils.pauseWithResult();
      } catch (e) {
        LogUtils.log('WEBDAV', 'sleep pause failed: $e');
      }
      if (paused) {
        // 等暂停的这几百毫秒里用户可能已经取消/换了定时：不能再写一条停止记录。
        if (!isActive) return;
        _recordStop(reason);
        cancel();
      } else {
        LogUtils.log('WEBDAV', 'sleep pause not confirmed: keep armed, no stop record');
        // 倒计时模式 1 秒后重试；「章节结束」模式播放还在走，下一个位置节拍
        // 自己会再来（位置已越过终点，条件仍然成立），不会一次失败就永不停止。
        if (reason == 'timer') {
          _endTimer?.cancel();
          _endTimer = Timer(const Duration(seconds: 1), () => _firePause('timer'));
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
