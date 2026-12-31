import 'dart:async';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/main.dart' show player;
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// 「上一个源发出去的 stop 还没被平台确认」时抛的异常：
/// 这次队列写被拒绝了，调用方按失败处理（不能继续往原生层叠指令）。
class PlayerQueueBusyException implements Exception {
  const PlayerQueueBusyException([this.message = 'native stop still in flight']);

  final String message;

  @override
  String toString() => 'PlayerQueueBusyException: $message';
}

/// 全局播放队列协调器：所有音源（WebDAV / 百度网盘 / 将来的本地队列）对**同一个
/// 全局 [AudioPlayer]** 的「队列写操作」统一到一把全局锁 + 一份原生 stop 账本。
///
/// 2026-12-28 第二轮深度审计的两个 P0：
///
/// 1. **旧 stop 迟到会把新队列停掉**。`player.stop()` 的 Future 超时 ≠ 原生操作
///    已取消：原生层那条 stop 还在跑。旧代码超时后照样 `setAudioSources()`，
///    新队列装好之后那条 stop 才落地 → 新的一集显示在播、实际被停成 idle（无声）。
///    这里把每次发出去的 stop 记进账本，**没等到平台回话就不许装新队列**：
///    返回 false 让上层走失败恢复；旧 stop 迟到时没有任何新队列可以被它停。
/// 2. **两个音源各用各的锁**。WebDAV 的 `_exclusive` 与百度的 `runQueueWrite`
///    各锁各的，改的却是同一个播放器：一个源的装载/停止能把另一个源刚装好
///    的队列顶掉。现在两个源都走 [runWrite] 这一把全局锁：调用顺序即生效
///    顺序（FIFO），后叫号的请求最后执行，天然「最新意图生效」。
/// 3. 全局「队列请求序号」[epoch]：每次 [runWrite] 请求 +1。在锁内跑得久的旧
///    请求（比如 WebDAV 失败后自动缓存当前集再重试，最长 120 秒）每过一段就
///    看一眼序号：期间有别的书/别的音源排了新请求就别再装自己这份旧队列。
class PlayerQueueCoordinator {
  PlayerQueueCoordinator._();

  static const String _tag = 'PLAYER';

  // ------------------------------------------------------------ 全局队列写锁

  static Future<void> _tail = Future<void>.value();
  static int _pending = 0;

  /// 是否有队列写操作在排队/执行（诊断 / 测试用）。
  static bool get busy => _pending > 0;

  /// 是否有队列写（换书/重载）**正在执行**（不含已排队、不含控制命令）。
  ///
  /// 换队列前会先 `player.stop()` 把旧队列停干净：这个内部 stop 产生的
  /// idle 不是用户要停，锁屏/通知不能因此报 idle（audio_service 收到 idle
  /// 会拆掉通知与 MediaSession，Android 还会 stopSelf）。
  static bool get queueWriteInFlight => _writeInFlight > 0;
  static int _writeInFlight = 0;

  /// 队列写（无论成功失败）收尾时 +1：锁屏广播方据此重新同步一次状态。
  static final ValueNotifier<int> writeRevision = ValueNotifier<int>(0);

  /// 排一次「改播放器队列」的操作：全局 FIFO，前一个做完才轮到它。
  ///
  /// [body] 抛的异常照原样抛给调用方，锁不会因此堵死。
  /// ⚠️ `body` 内部不得再调用 [runWrite]（会自己等自己 → 死锁）。
  static Future<T> runWrite<T>(String label, Future<T> Function() body) =>
      _enqueue(label, body, queueWrite: true);

  /// 普通播放控制命令（pause/seek/play/next 等）也排进**同一条全局 FIFO**，
  /// 与队列重建互斥，不再出现「setAudioSources 正在跑、pause/seek 同时改原生
  /// 播放器」的双锁并发。
  ///
  /// 注意：这不是把整个 `player.play()` Future 锁到播完——只锁命令派发阶段。
  static Future<bool> runCommand(String label, Future<bool> Function() op) =>
      _enqueue(label, op, queueWrite: false);

  static Future<T> _enqueue<T>(
    String label,
    Future<T> Function() body, {
    required bool queueWrite,
  }) {
    if (queueWrite) {
      _epoch++;
      _writeInFlight++;
    }
    _pending++;
    final previous = _tail;
    final completer = Completer<T>();
    // previous 理论上永不失败（body 的异常都转给了 completer），但任何意外
    // （如 writeRevision 监听器抛异常）都不能让 _tail 变成 failed future，
    // 否则后续所有 then 都会跳过 body，全局播放 FIFO 永久卡死。
    _tail = previous.then<void>((_) {}, onError: (Object _, StackTrace _) {}).then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        _pending--;
        if (queueWrite) {
          _writeInFlight--;
          try {
            writeRevision.value++;
          } catch (e) {
            LogUtils.loge(_tag, '$label: writeRevision listener error: $e');
          }
        }
      }
    });
    return completer.future;
  }

  // ------------------------------------------------------------ 队列请求序号

  static int _epoch = 0;

  /// 最新队列请求序号：每排一次 [runWrite] 就 +1（后叫号 = 号更大 = 后执行）。
  static int get epoch => _epoch;

  // ------------------------------------------------------------ 原生 stop 账本

  /// 已经发给平台、还没收到回话的 stop（null = 没有挂起的 stop）。
  static Future<void>? _pendingStop;
  static DateTime? _pendingStopAt;
  static int _stopSeq = 0;

  /// 有没有「已发出但平台还没确认」的 stop。
  static bool get hasPendingNativeStop => _pendingStop != null;

  @visibleForTesting
  static DateTime? get pendingNativeStopAt => _pendingStopAt;

  /// 等平台回话的默认时限（测试可调小；正常 5 秒）。
  @visibleForTesting
  static Duration stopConfirmTimeout = const Duration(seconds: 5);

  /// 等上一轮没回话的 stop 收尾。true = 已确认（或本来就没有挂起的 stop）。
  ///
  /// 超时只代表「平台还没回话」：stop 仍然挂账（原生层还在跑那条指令）。
  static Future<bool> settlePendingStop({Duration? timeout}) async {
    final limit = timeout ?? stopConfirmTimeout;
    final pending = _pendingStop;
    if (pending == null) return true;
    try {
      await pending.timeout(limit);
      // 已确认收尾：同步销账（不等 whenComplete 的微任务，别让下一步误判）。
      if (identical(_pendingStop, pending)) {
        _pendingStop = null;
        _pendingStopAt = null;
      }
      return true;
    } on TimeoutException {
      return false;
    }
  }

  /// 别的音源（百度 / 本地队列）动队列之前也要过这道闸。
  static Future<bool> awaitNativeStopQuiet({Duration? timeout}) =>
      settlePendingStop(timeout: timeout);

  /// 发一条原生 stop 并等平台回话确认。
  ///
  /// 返回 false = 没确认（超时/报错）；**这条 stop 仍然挂账**，调用方绝不能
  /// 把它当成「已取消」继续往下装队列。
  static Future<bool> _sendStop(String label, {Duration? timeout}) async {
    final limit = timeout ?? stopConfirmTimeout;
    var failed = false;
    final seq = ++_stopSeq;
    final pending = player.stop().then<void>((_) {}, onError: (Object e) {
      failed = true;
      LogUtils.loge(_tag, '$label: native stop error: $e');
    });
    _pendingStop = pending;
    _pendingStopAt = DateTime.now();
    // 平台回话才销账（只允许最新的那一条清，旧条目的迟到回调不能误清新的）。
    unawaited(pending.whenComplete(() {
      if (seq == _stopSeq) {
        _pendingStop = null;
        _pendingStopAt = null;
      }
    }));
    try {
      await pending.timeout(limit);
    } on TimeoutException {
      LogUtils.logw(_tag, '$label: native stop not confirmed in ${limit.inMilliseconds}ms (kept pending)');
      return false;
    }
    return !failed;
  }

  /// 装新队列之前调用：把旧队列停干净，并**确认平台真的停住了**。
  ///
  /// 返回 false = 不能继续装新队列（上一条 stop 还没回话，或者这次 stop 没
  /// 等到确认）：调用方必须走失败恢复，绝不允许在旧 stop 还在途时叠
  /// `setAudioSources` ——那正是「新集显示在播、实际无声」的来源。
  static Future<bool> stopForNewQueue({Duration? timeout}) async {
    // 上一条还没回话的 stop 现在还在原生层跑：先等它收尾，等不到就先别动。
    if (!await settlePendingStop(timeout: timeout)) {
      LogUtils.loge(_tag, 'new queue refused: previous native stop still in flight');
      return false;
    }
    if (player.processingState == ProcessingState.idle &&
        player.sequenceState.sequence.isEmpty) {
      return true;
    }
    return _sendStop('stop old queue', timeout: timeout);
  }

  /// 打断在途装载（失败 / 被新请求顶掉时）：同样挂账，超时不当成「已取消」。
  static Future<bool> stopOnInterrupt({Duration? timeout}) => _sendStop('interrupt load', timeout: timeout);

  @visibleForTesting
  static void resetForTesting() {
    _pendingStop = null;
    _pendingStopAt = null;
    _stopSeq = 0;
    _pending = 0;
    _writeInFlight = 0;
    _tail = Future<void>.value();
    stopConfirmTimeout = const Duration(seconds: 5);
    // 注意：epoch 不清零——它要和 PlaybackController.intent 一样只增不减，
    // 否则在途流程会拿到「和旧值相等」的新序号而误判自己仍是最新。
  }
}