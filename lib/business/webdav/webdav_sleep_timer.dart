import 'dart:async';

import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/shake_detector.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show EventChannel, HapticFeedback;
import 'package:just_audio/just_audio.dart';

enum _ShakeWatchMode { none, fade, wake }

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

  /// 生命周期监听只挂一次：init 可能被重复调用（热重启/测试），
  /// 重复 addListener 会让前后台切换跑两遍 ticker 逻辑。
  static bool _lifecycleBound = false;

  /// 无操作自动暂停：播放中长时间没有播放/暂停/拖动就停。
  static StreamSubscription<PlayerState>? _stateSub;
  static StreamSubscription<Duration>? _idleTickSub;
  static Timer? _idleTimer;
  static bool _wasPlaying = false;

  /// 无操作计时的代次：每次武装/取消都递增。到点暂停失败后重试前先比对代次，
  /// 用户已经在等待期间操作过（取消/重新计时）就不再补一次暂停。
  static int _idleGeneration = 0;

  /// 显式定时（倒计时 / 章节结束）的武装代次：cancel/start/armChapterEnd/extend
  /// 都会递增。等待原生暂停回话的窗口内定时若被取消/重设/延长，迟到的成功收尾
  /// 不能拿旧上下文去写停止记录或 cancel 掉新定时。
  static int _armGeneration = 0;

  @visibleForTesting
  static Duration? idleDurationForTesting;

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

  /// 读章节失败后的退避时间：失败不永久拉黑，30 秒后允许重试；
  /// 不清的话每个 1 秒节拍都会去打一次网络。
  static final Map<String, DateTime> _warmTriedAt = {};

  /// 渐弱窗口内为 true：响度均衡此时要让位，别把渐弱音量抢回原音量。
  static bool get isFading => _volumeBeforeFade != null;

  /// 渐弱前的原始音量（暂停/取消后恢复）。
  static double? _volumeBeforeFade;

  // ------------------------------------------------------------ 摇一摇延时/唤醒
  //
  // 防误触核心原则（参考 Voice SleepTimerImpl）：只在「最后 30s 渐弱窗口」和
  // 「定时停播后的 30s 恢复窗口」才订阅加速度计，其余时间传感器完全关闭，
  // 夜间翻身/挪动手机不会触发续播或延时。
  static const EventChannel _accelerometerChannel = EventChannel('echoread/accelerometer');
  static const Duration _shakeResumeWindow = Duration(seconds: 30);

  static StreamSubscription<List<double>>? _shakeSub;
  static ShakeDetector? _shakeDetector;
  static _ShakeWatchMode _shakeWatchMode = _ShakeWatchMode.none;
  static Timer? _shakeResumeTimer;

  /// 最近一次倒计时设定的时长（渐弱中摇晃或停播后摇晃时按它重启完整定时）。
  static Duration? _activeTimerDuration;

  /// 测试注入假加速度流与震动回调，无需平台传感器通道。
  @visibleForTesting
  static Stream<List<double>>? shakeStreamForTesting;

  @visibleForTesting
  static void Function()? shakeHapticForTesting;

  @visibleForTesting
  static bool get shakeFadeWatchActiveForTesting =>
      _shakeWatchMode == _ShakeWatchMode.fade && _shakeSub != null;

  @visibleForTesting
  static bool get shakeResumeWindowActiveForTesting =>
      _shakeWatchMode == _ShakeWatchMode.wake && (_shakeResumeTimer?.isActive ?? false);

  /// 定时开始时播到哪儿了（只记 WebDAV 的书）。停下时据此写 [WebDavSleepStop]。
  static WebDavPlayPoint? _startPoint;

  /// 到点触发（fire）了几次。单调递增，**cancel 不归零**：连播出声校验用
  /// `fires != firesAtStart` 判断「刚收过尾」，归零会让守卫失明（firesAtStart=0
  /// 时 fire 后又变回 0），刚睡着就被自动补播吵醒。
  static int fires = 0;

  /// 定时到点并成功暂停的时刻；播放器重新出声或用户重新发起播放时清空。
  /// 连播推进、回网续播等**自动**起播路径据此让位：定时刚把播放停下，即使
  /// 随后收到 completed / 网络恢复事件也不能自己再响（通宵播放回归）。
  static DateTime? _stoppedAt;

  /// 定时是否已经主动停下播放、且此后没有重新出声。
  static bool get stoppedByTimer => _stoppedAt != null;

  /// 用户明确发起播放/切集时调用：清除「定时停下」标记。
  static void clearStoppedByTimer() => _stoppedAt = null;

  /// 测试用：fires 单调递增，用例之间需要手动复位。
  @visibleForTesting
  static void resetFiresForTesting() {
    fires = 0;
    _stoppedAt = null;
    _stopShakeWatch();
    _activeTimerDuration = null;
    shakeStreamForTesting = null;
    shakeHapticForTesting = null;
    _persistWrites = Future<void>.value();
  }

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

  /// 倒计时到点的截止时刻持久化键：进程被系统回收/崩溃后重开，倒计时不能
  /// 凭空消失（否则用户以为设了定时，实际整夜播放）。
  static const String _endKey = 'webdav_sleep_timer_end_v1';

  /// main() 里调用一次：接全局 player，监听章节切换。
  static void init(AudioPlayer player) {
    _player = player;
    _wasPlaying = player.playing;
    // prefs 已就绪（main 在 prefs 初始化之后才调 init）：恢复被进程回收前
    // 还活着的倒计时；已经过期的清掉（进程已死，播放早已停，不补一次暂停）。
    _restorePersistedEnd();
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
    if (!_lifecycleBound) {
      _lifecycleBound = true;
      AppLifecycle.notifier.addListener(_onLifecycle);
    }

    // 无操作自动暂停：播放开始/恢复重新计时，暂停就取消；拖动（位置跳变）
    // 也算一次操作。用户显式设了睡眠定时时不参与，避免两套定时互相打架。
    _stateSub?.cancel();
    _stateSub = player.playerStateStream.listen((state) {
      final playing = state.playing && state.processingState != ProcessingState.completed;
      if (playing && !_wasPlaying) {
        noteInteraction();
        // 真的重新出声了（用户点播放/手动恢复）：解除「定时停下」标记，
        // 之后播完本集仍可正常自动连播。
        _stoppedAt = null;
        // 停播后的摇晃恢复窗口内用户手动恢复了播放：取消摇晃监听，
        // 否则用户拿着手机走动时会被误判成「摇晃延时」把定时又重置一遍。
        if (_shakeWatchMode == _ShakeWatchMode.wake) _stopShakeWatch();
      }
      if (!playing) _cancelIdle();
      _wasPlaying = playing;
    });
    _idleTickSub?.cancel();
    WebDavPositionTicker.ensure(player);
    _idleTickSub = WebDavPositionTicker.ticks.listen((_) {
      if (!WebDavPrefs.idleSleep) return;
      // 位置跳变不能当作用户操作：跳片头/片尾、睡眠按章停、出错恢复都会
      // 自动 seek。用户操作由播放/暂停/拖动进度条/切集这些入口显式重置。
      if (_idleTimer == null && !isActive) _armIdle();
    });
  }

  /// 无操作自动暂停：武装一个一次性定时器（不打轮询）。
  static void _armIdle() {
    if (!WebDavPrefs.idleSleep || isActive) return;
    final player = _player;
    if (player == null || !player.playing || _idleTimer != null) return;
    final minutes = WebDavPrefs.idleSleepMinutes;
    if (minutes <= 0) return;
    final duration = idleDurationForTesting ?? Duration(minutes: minutes);
    // 停止记录里的「定时开始的地方」= 这次无操作计时开始的地方（最后一次操作）。
    _startPoint = WebDavPlayback.currentPoint();
    final generation = ++_idleGeneration;
    _idleTimer = Timer(duration, () {
      _idleTimer = null;
      if (isActive || _player?.playing != true) return;
      unawaited(_firePause('idle', idleGeneration: generation));
    });
  }

  static void _cancelIdle() {
    _idleGeneration++;
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  /// 用户操作（播放/暂停/拖动/改设置）都算「有人在」：重新开始计时。
  static void noteInteraction() {
    _cancelIdle();
    if (isActive) return;
    _armIdle();
  }

  /// 设置页改了「无操作自动暂停」：立刻生效。
  static void refreshIdleTimer() => noteInteraction();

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
    // 重排前先清掉上一轮的一次性定时器：init 被重复调用（热重启/测试）或恢复
    // 持久化截止时间时，旧定时器还挂着会和新定时器一起触发，到点连暂停两次。
    _endTimer?.cancel();
    _endTimer = null;
    for (final timer in _fadeTimers) {
      timer.cancel();
    }
    _fadeTimers.clear();
    final left = end.difference(DateTime.now());
    final inShakeFadeWindow = left > Duration.zero &&
        left <= const Duration(seconds: _fadeSeconds) &&
        WebDavPrefs.shakeToExtendSleep;
    if (inShakeFadeWindow) {
      _startShakeWatch(_ShakeWatchMode.fade);
    } else if (_shakeWatchMode == _ShakeWatchMode.fade) {
      _stopShakeWatch();
    }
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

  /// 「章节结束」的位置节拍：订阅全局唯一节拍（main 已启动就用同一条；
  /// 测试里没有 main 时 ensure 兜底，不会出现第二条流）。
  static void _subscribePositionBeat() {
    final player = _player;
    if (player == null || _positionSub != null) return;
    WebDavPositionTicker.ensure(player);
    _positionSub = WebDavPositionTicker.ticks.listen((_) {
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
      if (left <= Duration.zero) {
        // 系统对时/NTP 把墙钟往前跳过了终点：真正的暂停由按调度时刻单调踩点的
        // Timer 负责。它还没响就冻结显示，别提前糊出 00:00 让用户以为已经停了。
        if (_endTimer?.isActive ?? false) return;
        remaining.value = Duration.zero;
        return;
      }
      remaining.value = left;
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
    _activeTimerDuration = duration;
    cancel();
    _endTime = DateTime.now().add(duration);
    _persistEnd();
    _startPoint = WebDavPlayback.currentPoint();
    _refreshSnapshot();
    _scheduleCountdown();
    remaining.value = duration;
    _startDisplayTicker();
  }

  /// 定时器状态的持久化也串行化：快速「开始→取消→延长」不能出现旧的截止时间
  /// 异步写入晚到，覆盖新的状态。
  static Future<void> _persistWrites = Future<void>.value();

  static void _enqueuePersist(Future<void> Function() op) {
    _persistWrites = _persistWrites.then((_) async {
      try {
        await op();
      } catch (e) {
        LogUtils.loge('WEBDAV', 'sleep timer persist failed: $e');
      }
    });
  }

  static void _persistEnd() {
    final end = _endTime;
    final prefs = SPUtils.prefs;
    if (end == null || prefs == null) return;
    final ms = end.millisecondsSinceEpoch;
    _enqueuePersist(() async {
      await prefs.setInt(_endKey, ms);
    });
  }

  static void _clearPersistedEnd() {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    _enqueuePersist(() async {
      await prefs.remove(_endKey);
    });
  }

  static void _restorePersistedEnd() {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final endMs = prefs.getInt(_endKey);
    if (endMs == null) return;
    final end = DateTime.fromMillisecondsSinceEpoch(endMs);
    final left = end.difference(DateTime.now());
    if (left <= Duration.zero) {
      _clearPersistedEnd();
      return;
    }
    // 进程被杀/崩溃后重开：倒计时还活着就按原截止时间接着走。
    _endTime = end;
    _scheduleCountdown();
    _startDisplayTicker();
    remaining.value = left;
    LogUtils.log('WEBDAV', 'sleep timer restored: ${left.inMinutes}min left');
  }

  /// 激活中的倒计时延长 [by]（+10 分钟）：推迟到点、恢复被渐弱
  /// 压低的音量、按新终点重排渐弱台阶。未激活/章节结束模式不适用。
  static void extend(Duration by) {
    if (_endTime == null) return;
    _armGeneration++;
    for (final timer in _fadeTimers) {
      timer.cancel();
    }
    _fadeTimers.clear();
    _endTimer?.cancel();
    _endTimer = null;
    _endTime = _endTime!.add(by);
    _persistEnd();
    _restoreVolume();
    _scheduleCountdown();
    // 立刻刷新剩余时间：后台（没有显示节拍）延长后回到前台前，通知栏/界面
    // 读到的 remaining 不能还是延长前的旧值。
    remaining.value = _endTime!.difference(DateTime.now());
    _startDisplayTicker();
  }

  /// 单集播完通知：普通队列（百度网盘等）没有内嵌章节/切集事件，一集播到
  /// completed 就是「这一集播完」。章节结束模式在这里收尾——暂停、记停止点、
  /// 解除武装，否则定时器会永远停在 armed 状态、之后整本书不再自动连播。
  static Future<void> notifyEpisodeCompleted() => _firePause('chapter_end');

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
    _armGeneration++;
    _stopShakeWatch();
    _endTimer?.cancel();
    _endTimer = null;
    _cancelIdle();
    for (final timer in _fadeTimers) {
      timer.cancel();
    }
    _fadeTimers.clear();
    _stopDisplayTicker();
    _positionSub?.cancel();
    _positionSub = null;
    _endTime = null;
    _clearPersistedEnd();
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
    _warmTriedAt.clear();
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

  static Stream<List<double>> get _shakeEvents {
    final custom = shakeStreamForTesting;
    if (custom != null) return custom;
    return _accelerometerChannel.receiveBroadcastStream().map<List<double>>((event) {
      if (event is! List || event.length < 3) return const <double>[];
      final x = event[0], y = event[1], z = event[2];
      if (x is! num || y is! num || z is! num) return const <double>[];
      return <double>[x.toDouble(), y.toDouble(), z.toDouble()];
    });
  }

  static Duration get _defaultRestartDuration {
    final cached = _activeTimerDuration;
    if (cached != null && cached > Duration.zero) return cached;
    final minutes = WebDavPrefs.lastSleepMinutes;
    return Duration(minutes: minutes > 0 ? minutes : 30);
  }

  static void _triggerShakeHaptic() {
    final custom = shakeHapticForTesting;
    if (custom != null) {
      custom();
    } else {
      // 震动反馈走 Flutter 内置 HapticFeedback，零新增 pub 依赖（pubspec.lock 无需变动）。
      unawaited(HapticFeedback.mediumImpact());
    }
  }

  static void _startShakeWatch(_ShakeWatchMode mode) {
    if (_shakeWatchMode == mode && _shakeSub != null) return;
    _stopShakeWatch();
    _shakeWatchMode = mode;
    _shakeDetector = ShakeDetector();
    try {
      _shakeSub = _shakeEvents.listen(
        (sample) {
          if (sample.length < 3) return;
          final det = _shakeDetector;
          if (det == null) return;
          final hit = det.addSample(
            sample[0],
            sample[1],
            sample[2],
            DateTime.now().millisecondsSinceEpoch,
          );
          if (!hit) return;
          final current = _shakeWatchMode;
          if (current == _ShakeWatchMode.fade) {
            _onFadeShake();
          } else if (current == _ShakeWatchMode.wake) {
            _onWakeShake();
          }
        },
        onError: (Object e) {
          // 设备无加速度计/测试环境无原生实现：静默关掉监听，不影响睡眠定时本身。
          LogUtils.logw('WEBDAV', 'shake sensor stream error: $e');
          _stopShakeWatch();
        },
        onDone: () {
          if (_shakeWatchMode != _ShakeWatchMode.none) _stopShakeWatch();
        },
      );
    } catch (e) {
      LogUtils.logw('WEBDAV', 'shake listen failed: $e');
      _stopShakeWatch();
    }
  }

  static void _stopShakeWatch() {
    _shakeWatchMode = _ShakeWatchMode.none;
    final sub = _shakeSub;
    _shakeSub = null;
    if (sub != null) unawaited(sub.cancel());
    _shakeDetector = null;
    _shakeResumeTimer?.cancel();
    _shakeResumeTimer = null;
  }

  /// 设置页改了摇一摇开关：立即停掉或按当前是否处于渐弱窗口补齐监听。
  static void refreshShakeSetting() {
    if (!WebDavPrefs.shakeToExtendSleep) {
      _stopShakeWatch();
      return;
    }
    final end = _endTime;
    if (end != null && isFading) {
      _startShakeWatch(_ShakeWatchMode.fade);
    }
  }

  /// 渐弱窗口内摇晃：恢复原设定时长与渐弱前音量（`start` 内部 `cancel` 恢复音量并重排定时）。
  static void _onFadeShake() {
    if (_endTime == null || !isFading) return;
    final duration = _defaultRestartDuration;
    LogUtils.log('WEBDAV', 'shake during fade: restore original duration ${duration.inMinutes}min and volume');
    _triggerShakeHaptic();
    _stopShakeWatch();
    start(duration);
    noteInteraction();
  }

  /// 定时停播后开启 30s 摇晃恢复窗口（「无操作暂停」不开，避免晨起翻身误续播）。
  static void _startShakeResumeWindow() {
    if (!WebDavPrefs.shakeToExtendSleep) return;
    _startShakeWatch(_ShakeWatchMode.wake);
    if (_shakeWatchMode != _ShakeWatchMode.wake) return;
    _shakeResumeTimer = Timer(_shakeResumeWindow, () {
      _shakeResumeTimer = null;
      _stopShakeWatch();
    });
  }

  /// 停播后 30s 内摇晃：解除「定时已停」标记、重启完整倒计时并恢复播放。
  static void _onWakeShake() {
    if (_shakeWatchMode != _ShakeWatchMode.wake) return;
    final duration = _defaultRestartDuration;
    LogUtils.log('WEBDAV', 'shake after sleep stop: resume playback and restart timer');
    // 先停唤醒监听再发起播放，避免 _stateSub 把它当成「用户手动恢复」重复清理。
    _stopShakeWatch();
    clearStoppedByTimer();
    WebDavPlayback.noteUserPlay();
    _restoreVolume();
    _triggerShakeHaptic();
    start(duration);
    unawaited(PlayerUtils.playWithVerify());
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
      // 键带 scope：两台服务器同路径同文件不能互相挡住；失败 30 秒后允许重试，
      // 不能因为一次网络抖动整段会话都读不到章节。
      final warmKey = '${point.scopeKey}|$book/${point.filePath}';
      final triedAt = _warmTriedAt[warmKey];
      final cooling = triedAt != null && DateTime.now().difference(triedAt) < const Duration(seconds: 30);
      if (!cooling && _warming.add(warmKey)) {
        _warmTriedAt[warmKey] = DateTime.now();
        if (_warmTriedAt.length > 64) _warmTriedAt.remove(_warmTriedAt.keys.first);
        unawaited(_warmChapters(point).whenComplete(() => _warming.remove(warmKey)));
      }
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
    if (_chapterEnd <= 0) {
      // 一集一个文件、没有内嵌章节时，章末靠 completed 事件收尾；但「单集循环」
      // 不会触发 completed，会一直绕着同一集播到天亮。位置接近文件末尾时收尾。
      if (_player?.loopMode == LoopMode.one) {
        final d = _player?.duration;
        if (d != null && d > Duration.zero && point.position >= d.inMilliseconds / 1000.0 - 1.0) {
          unawaited(_firePause('chapter_end'));
        }
      }
      return;
    }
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
    // 正在播的书可能属于上一台服务器（切了服务器还在放）：拿当前配置去读是向新
    // 服务器发请求，两台同路径时读到的是另一份文件的章节，「本章终点」会武装到
    // 错的边界上。书库对不上就不读，按整集结束算。
    if (WebDavApi(config).scopeKey != point.scopeKey) return;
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
  static Future<void> _firePause(String reason, {int? idleGeneration}) async {
    if (_firing) return;
    _firing = true;
    fires++;
    // 记下触发时的截止时刻与武装代次：等暂停结果的几百毫秒（最长 3s）里用户
    // 可能取消（_endTime 变 null）、延长（_endTime 推迟）或重设（代次变化）。
    // 无论暂停成功还是失败，收尾都必须只对「还是同一个定时」生效。
    final endAtFire = _endTime;
    final armAtFire = _armGeneration;
    try {
      LogUtils.log('WEBDAV', 'sleep timer fired ($reason)');
      var paused = false;
      try {
        paused = await PlayerUtils.pauseWithResult();
      } catch (e) {
        LogUtils.log('WEBDAV', 'sleep pause failed: $e');
      }
      // 触发时属于哪套状态机在 await 后就核对哪套：timer 核对截止时间 + 代次，
      // chapter_end 核对章末武装与代次，idle 核对无操作代次（noteInteraction/
      // start/cancel/armChapterEnd 都会递增它）。
      final bool stillSameTimer;
      switch (reason) {
        case 'timer':
          stillSameTimer = _endTime != null && _endTime == endAtFire && armAtFire == _armGeneration;
        case 'chapter_end':
          stillSameTimer = _stopAtChapterEnd && armAtFire == _armGeneration;
        case 'idle':
          stillSameTimer = idleGeneration != null && idleGeneration == _idleGeneration;
        default:
          stillSameTimer = false;
      }
      if (paused) {
        if (!stillSameTimer) {
          LogUtils.log('WEBDAV', 'sleep pause confirmed after timer changed ($reason): skip stale finish');
          return;
        }
        // 标记「定时已把播放停下」：自动连播/回网续播/补集升级看到这个标记
        // 必须让位，不能把刚睡着的用户又吵醒。
        _stoppedAt = DateTime.now();
        _recordStop(reason);
        cancel();
        // 倒计时到点停播后保留 30s 摇晃恢复窗口（无操作暂停不开，防晨起翻身误播）。
        if (reason == 'timer') _startShakeResumeWindow();
      } else {
        LogUtils.log('WEBDAV', 'sleep pause not confirmed: keep armed, no stop record');
        // 倒计时模式 1 秒后重试；「章节结束」模式播放还在走，下一个位置节拍
        // 自己会再来（位置已越过终点，条件仍然成立），不会一次失败就永不停止。
        // 无操作暂停的重试挂在 _idleTimer 上：用户一操作（noteInteraction →
        // _cancelIdle）就取消，不能拿 _endTimer 在用户刚恢复播放 1 秒后又把
        // 它按停。
        if (reason == 'timer') {
          if (stillSameTimer) {
            _endTimer?.cancel();
            _endTimer = Timer(const Duration(seconds: 1), () => _firePause(reason));
          }
        } else if (reason == 'idle') {
          // 等待期间用户操作过（代次变了）或关了无操作暂停：不再补暂停。
          if (idleGeneration != null && idleGeneration == _idleGeneration && WebDavPrefs.idleSleep) {
            _idleTimer?.cancel();
            _idleTimer = Timer(
              const Duration(seconds: 1),
              () => _firePause('idle', idleGeneration: idleGeneration),
            );
          }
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
    // 只有「章节结束」模式是在切集/到章末的瞬间触发、实时点已经不是停止位置，才用
    // 快照。倒计时/无操作到点时播放器已经停在原地，必须用实时点：倒计时模式下
    // 快照停在定时开始的那一刻（可能是几个小时前、甚至另一本书），拿它记会让
    // 「定时停下」落到错的书、错的位置——第二天拦不住自动续播，续听条也对不上。
    final stop = reason == 'chapter_end'
        ? (_snapshot ?? WebDavPlayback.currentPoint())
        : WebDavPlayback.currentPoint();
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
