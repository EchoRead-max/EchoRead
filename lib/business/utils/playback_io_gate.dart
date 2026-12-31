/// 播放优先闸门：播放器正在载入/缓冲时，后台缓存/预取先让路。
///
/// 起播（尤其是弱网或 NAS 带宽有限时）和后台缓存抢同一条链路，会让首帧
/// 声音迟迟出不来。这里用一个全局标记把「播放器在等数据」告诉缓存侧，
/// 缓存任务在每个文件前等它结束；[timeout] 保证播放器卡死时缓存不会被
/// 永久堵住。
class PlaybackIoGate {
  PlaybackIoGate._();

  /// 单次等待上限：播放器如果真的卡在缓冲里，缓存最多等这么久就继续。
  static const Duration defaultTimeout = Duration(seconds: 15);

  static const Duration _pollInterval = Duration(milliseconds: 100);

  static bool _awaitingPlayback = false;

  /// 播放器现在是不是在载入/缓冲（需要优先拿带宽）。
  static bool get awaitingPlayback => _awaitingPlayback;

  /// 播放器状态变化时更新；幂等。
  static void setAwaitingPlayback(bool value) {
    if (_awaitingPlayback == value) return;
    _awaitingPlayback = value;
  }

  /// 等到播放器不再缓冲。返回时无论闸门是否真的打开（超时/取消）调用方
  /// 都应继续，但应重新检查任务是否仍然可运行。
  static Future<void> waitUntilIdle({
    Duration timeout = defaultTimeout,
    bool Function()? shouldAbort,
  }) async {
    if (!_awaitingPlayback) return;
    final deadline = DateTime.now().add(timeout);
    while (_awaitingPlayback) {
      if (shouldAbort?.call() ?? false) return;
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return;
      final step = remaining < _pollInterval ? remaining : _pollInterval;
      await Future<void>.delayed(step);
    }
  }

  /// 测试用：重置全局状态，避免用例之间互相影响。
  static void resetForTesting() {
    _awaitingPlayback = false;
  }
}
