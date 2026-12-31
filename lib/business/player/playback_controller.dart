import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/main.dart' show player;
import 'package:flutter/foundation.dart' show visibleForTesting;

/// 音频输出路由诊断结果：区分「没有设备」「平台不支持查询」「查询失败」，
/// 不能把未知状态直接等同于通过。
enum AudioOutputRouteState { ready, unavailable, unsupported, failed }

/// 播放器的统一控制中心：原生操作串行化、原生暂停确认、播放意图序号、播放验收。
///
/// 2026-12-28 深度审计结论——「切到下一集却没声」的根因不在队列/重试层，
/// 而在 Dart 与 iOS 原生播放器之间的异步一致性：
///
/// 1. just_audio 的 `pause()` 在把请求发给平台**之前**就同步把 Dart 侧
///    `playing` 置成 false。所以 `!player.playing` 只能证明「Dart 层记着停止」，
///    证明不了「原生层已经停住」。拿它当暂停完成的凭据，就会在原生 pause
///    还在途时发出 play，两条原生指令交错 → 无声。
/// 2. `play()` 在 `playing == true` 时直接 return；音频会话 `setActive(true)`
///    返回 false 时它会把 playing 翻回 false 且根本不发平台请求（静默失败）。
/// 3. 验收只看 `playing && index == 目标 && position > 0`：上一集残留的非零
///    位置、平台还没同步的进度事件都能让「其实没出声」通过验收。
///
/// 这里把三件事集中起来：
/// * **串行**：所有会改动原生播放状态的操作（pause / seek 等）排在同一条队上；
/// * **暂停确认**：每次发出去的 pause 都留一条记录，直到平台回话才销账。
///   超时只代表「还没回话」，不是「已取消」——仍然挂账，下一步必须等它；
/// * **意图序号**：用户/系统每发起一次新的播放意图（切集、换书、暂停、播放）
///   都会 +1，旧流程做得再久也不能拿旧目标覆盖新意图。
class PlaybackController {
  PlaybackController._();

  static const String _tag = 'PLAYER';

  // ---------------------------------------------------------------- 意图序号

  static int _intent = 0;

  /// 最新播放意图序号。
  static int get intent => _intent;

  /// 标记一个新的播放意图（用户切集 / 暂停 / 换书 / 锁屏指令……），返回新序号。
  static int beginIntent() => ++_intent;

  /// 某个流程开始时记下的序号是否仍然是最新意图。
  static bool isCurrentIntent(int token) => token == _intent;

  // ---------------------------------------------------------------- 串行队列

  static int _pendingOps = 0;

  /// 是否有原生操作在排队或执行（诊断 / 测试用）。
  static bool get busy => _pendingOps > 0;

  /// 把一次会改动原生播放状态的操作排到队尾：前一个做完才轮到它。
  ///
  /// 返回操作结果；`op` 抛的异常会被吞掉并记日志（返回 false）——一个失败的
  /// 调用绝不能把整条队列堵死。
  /// ⚠️ `op` 内部不得再调用 [serialized]（会自己等自己 → 死锁）。
  static Future<bool> serialized(String label, Future<bool> Function() op) {
    _pendingOps++;
    // 与队列写操作共用 PlayerQueueCoordinator 的同一条全局 FIFO：
    // stop/setAudioSources 与 pause/seek/play/next/静音跳转彻底串行化。
    return PlayerQueueCoordinator.runCommand(label, () async {
      try {
        return await op();
      } catch (e) {
        LogUtils.loge(_tag, '$label failed: $e');
        return false;
      } finally {
        _pendingOps--;
      }
    });
  }

  // -------------------------------------------------------------- 原生暂停确认

  /// 已经发给平台、还没收到回话的 pause（null = 没有挂起的暂停）。
  static Future<void>? _pendingPause;
  static DateTime? _pendingPauseAt;
  static int _pauseSeq = 0;

  /// 有没有「已发出但原生还没确认」的暂停。
  static bool get hasPendingNativePause => _pendingPause != null;

  @visibleForTesting
  static DateTime? get pendingNativePauseAt => _pendingPauseAt;

  /// 等上一轮没回话的 pause 收尾。true = 已确认（或本来就没有挂起的暂停）。
  static Future<bool> settlePendingPause({Duration timeout = const Duration(seconds: 2)}) async {
    final pending = _pendingPause;
    if (pending == null) return true;
    try {
      await pending.timeout(timeout);
      // 已确认收尾：同步销账（不等 whenComplete 的微任务，别让下一步误判）。
      if (identical(_pendingPause, pending)) {
        _pendingPause = null;
        _pendingPauseAt = null;
      }
      return true;
    } on TimeoutException {
      return false;
    }
  }

  /// 受控暂停：发平台请求并等它回话确认。
  ///
  /// [timeout] 为 null 表示一直等到平台回话（睡眠定时这类「必须确认停住」的场景）。
  /// 超时只代表「还没回话」：pause 仍然挂账（原生层还在跑着那条指令），
  /// 绝不当成取消——后续操作必须先 [settlePendingPause] 或者走重建队列。
  static Future<bool> pause({Duration? timeout}) =>
      serialized('pause', () => pauseWithinQueueLock(timeout: timeout));

  /// 已经在全局队列写锁任务体内时直接执行 pause：不能再排一次 FIFO（会自己
  /// 等自己死锁）。只给持有队列写锁的内部路径使用。
  static Future<bool> pauseWithinQueueLock({Duration? timeout}) async {
    // 上一条 pause 还挂着：不能叠第二条（原生层会自己打架），先等它收尾。
    if (_pendingPause != null) {
      final settled = await settlePendingPause(
        timeout: timeout ?? const Duration(seconds: 5),
      );
      if (!settled) {
        LogUtils.logw(_tag, 'pause: previous native pause still pending');
        return false;
      }
    }
    if (!player.playing) return true;

    var failed = false;
    final seq = ++_pauseSeq;
    // ❗这里只登记「平台回话」才算完成：just_audio 的 pause() 在发平台请求
    // 之前就把 playing 置 false，future 完成才是原生层真的停住了。
    final pending = player.pause().then<void>((_) {}, onError: (Object e) {
      failed = true;
      LogUtils.loge(_tag, 'native pause error: $e');
    });
    _pendingPause = pending;
    _pendingPauseAt = DateTime.now();
    // 平台回话才销账（只允许最新的那一条清，旧条目的迟到回调不能误清新的）。
    unawaited(pending.whenComplete(() {
      if (seq == _pauseSeq) {
        _pendingPause = null;
        _pendingPauseAt = null;
      }
    }));
    try {
      if (timeout == null) {
        await pending;
      } else {
        await pending.timeout(timeout);
      }
    } on TimeoutException {
      LogUtils.logw(_tag, 'native pause not confirmed in ${timeout!.inMilliseconds}ms (kept pending)');
      return false;
    }
    return !failed;
  }

  /// 起播前的停顿确认。
  ///
  /// 1. 上一轮发出去的 pause 还没被平台确认 → 等它收尾；等不到就返回 false，
  ///    调用方应转去重载/恢复，绝不在这时叠发 play。
  /// 2. 还在 playing → 走受控 [pause]（串行 + 等回包）。
  static Future<bool> pauseBeforePlay({Duration timeout = const Duration(seconds: 2)}) async {
    if (!await settlePendingPause(timeout: timeout)) {
      LogUtils.logw(_tag, 'pre-play pause still pending (native busy)');
      return false;
    }
    if (!player.playing) return true;
    return pause(timeout: timeout);
  }

  /// 发起播放（不等待播放结束）。
  ///
  /// play 请求排到串行队列尾：前面若还有没做完的 pause / seek，等它们收尾再发，
  /// 顺序不会颠倒（快速「暂停→播放」不会变成「播放→暂停」）。
  ///
  /// 原生暂停还挂着的时候绝不发 play：Dart 侧 playing=false 只是 just_audio
  /// 的意图，平台层那条 pause 尚未回话，此时发 play 会让两条原生指令交错。
  static void startPlayback({int? intentToken}) {
    // 绑定发起时的意图序号：排队期间用户若已暂停/切集/换书（beginIntent），
    // 这条迟到的 play 不得再把旧意图拉起来。
    final token = intentToken ?? _intent;
    unawaited(serialized('play', () async {
      if (!isCurrentIntent(token)) {
        LogUtils.logw(_tag, 'play skipped: intent superseded');
        return false;
      }
      final pending = _pendingPause;
      if (pending != null) {
        // 上一条原生 pause 还没回话：现在不能发 play（两条原生指令会交错），
        // 但也不能把用户这次「播放」直接丢掉——锁屏按了播放却没反应、还得
        // 再按一次。等那条 pause 收尾后自动补发一次（意图变了就不补）。
        LogUtils.logw(_tag, 'play deferred: native pause still in flight');
        unawaited(pending.whenComplete(() {
          if (!isCurrentIntent(token)) return;
          // 又有新的 pause 挂着（还没销账）：不在这里递归重排，交给下一次意图。
          if (_pendingPause != null) return;
          startPlayback(intentToken: token);
        }));
        return false;
      }
      try {
        unawaited(player.play().catchError((Object e) {
          LogUtils.loge(_tag, 'play failed: $e');
        }));
        return true;
      } catch (e) {
        LogUtils.loge(_tag, 'play failed: $e');
        return false;
      }
    }));
  }

  // ------------------------------------------------------------ 音频会话 / 路由

  /// 测试注入：替换「有没有可输出设备」的判定（null = 走真实音频会话）。
  @visibleForTesting
  static Future<bool?> Function()? audioOutputReadyHook;

  @visibleForTesting
  static void resetForTesting() {
    _intent = 0;
    _pendingPause = null;
    _pendingPauseAt = null;
    _pauseSeq = 0;
    _pendingOps = 0;
    audioOutputReadyHook = null;
  }

  /// 音频会话 / 输出路由检查。
  ///
  /// 返回 true = 有可输出设备；false = 明确没有输出设备（进度在走也没声音）；
  /// null = 兼容接口保留（见 [audioOutputState] 的细分三态）。
  static Future<bool?> audioOutputReady() async {
    final state = await audioOutputState();
    switch (state) {
      case AudioOutputRouteState.ready:
        return true;
      case AudioOutputRouteState.unavailable:
      case AudioOutputRouteState.failed:
        return false;
      case AudioOutputRouteState.unsupported:
        return null;
    }
  }

  /// 输出路由四态：ready / unavailable（查询成功但无输出设备）/
  /// unsupported（平台/插件不支持查询）/ failed（查询调用失败）。
  /// 只有 unsupported 允许兼容放行，failed 不能当成通过。
  static Future<AudioOutputRouteState> audioOutputState() async {
    final hook = audioOutputReadyHook;
    if (hook != null) {
      final v = await hook();
      return v == true
          ? AudioOutputRouteState.ready
          : (v == false ? AudioOutputRouteState.unavailable : AudioOutputRouteState.unsupported);
    }
    // audio_session 只在 Android / iOS 上能拿到真实的路由设备（其它平台 /
    // 桌面单测宿主里 getDevices 恒返回空集合）。空集合不能当成「没有输出设备」，
    // 否则桌面/单测宿主上的验收永远失败。
    if (!Platform.isAndroid && !Platform.isIOS) {
      return AudioOutputRouteState.unsupported;
    }
    final AudioSession session;
    try {
      session = await AudioSession.instance.timeout(const Duration(seconds: 1));
    } on MissingPluginException {
      return AudioOutputRouteState.unsupported;
    } catch (e) {
      LogUtils.logw(_tag, 'audio output check: session unavailable: $e');
      return AudioOutputRouteState.failed;
    }
    try {
      final devices = await session
          .getDevices(includeInputs: false, includeOutputs: true)
          .timeout(const Duration(seconds: 1));
      final hasOutput = devices.any((d) => d.isOutput);
      return hasOutput ? AudioOutputRouteState.ready : AudioOutputRouteState.unavailable;
    } on MissingPluginException {
      return AudioOutputRouteState.unsupported;
    } catch (e) {
      LogUtils.logw(_tag, 'audio output check failed: $e');
      return AudioOutputRouteState.failed;
    }
  }

  /// 音频会话激活失败后的恢复。
  ///
  /// just_audio 的 play() 在 `audioSession.setActive(true)` 返回 false 时会把
  /// playing 翻回 false 且根本不下发平台 play（静默无声，fire-and-forget 的
  /// 调用方根本捕不到）。验收重试前显式再激活一次会话。
  static Future<void> reactivateAudioSession() async {
    try {
      final session = await AudioSession.instance.timeout(const Duration(seconds: 1));
      await session.setActive(true);
    } catch (e) {
      LogUtils.logw(_tag, 'audio session activation retry failed: $e');
    }
  }
}

/// 「真的在出声」的进度探针：要求同一集的位置采样**连续推进**到阈值。
///
/// 只看 `position > Duration.zero` 不够：切集瞬间上一集残留的非零位置、平台
/// 还没同步的进度事件，都能让「其实没出声」通过验收（假成功）。这里记下基线，
/// 看到位置回跳（换集 / 循环回卷 / seek 落位）就重新起算，防止靠回跳凑出推进。
class PlaybackProgressProbe {
  PlaybackProgressProbe({this.minAdvance = defaultMinAdvance});

  static const Duration defaultMinAdvance = Duration(milliseconds: 800);

  final Duration minAdvance;

  Duration? _last;
  Duration _baseline = Duration.zero;
  bool _hasBaseline = false;
  int _samples = 0;

  /// 建过基线之后一共采了多少次样（判「还在起播」宽限用）。
  int get samples => _samples;

  /// 是否已经确认过推进。
  bool advanced = false;

  /// 采样一次位置。true = 相对基线已连续推进 ≥ [minAdvance]。
  bool sample(Duration position) {
    _samples++;
    if (!_hasBaseline) {
      _hasBaseline = true;
      _baseline = position;
      _last = position;
      return false;
    }
    if (position < _last!) {
      // 回跳：换集 / 回卷 / seek 落位 → 以新位置重新起算。
      _baseline = position;
      _last = position;
      return false;
    }
    _last = position;
    if (position - _baseline >= minAdvance) {
      advanced = true;
      return true;
    }
    return false;
  }

  /// 没在播（暂停 / 未 ready）：清掉基线，下次从新位置重新计。
  void reset() {
    _hasBaseline = false;
    _samples = 0;
  }
}