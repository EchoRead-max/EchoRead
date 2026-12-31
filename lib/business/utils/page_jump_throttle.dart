/// 页面跳转节流器（参考聆云的 600ms 跳转节流）：
///
/// 同一个节流键在 [defaultWindow] 窗口内只放行一次，拦截连点卡片/迷你播放条
/// 连续 push 多个相同页面（叠好几个播放页要连按好几次返回）。
/// 不同键互不影响，可放心按「页面类型 + 业务 id」做键（不同子目录照常连续进入）。
class PageJumpThrottle {
  PageJumpThrottle({
    this.defaultWindow = const Duration(milliseconds: 600),
    int Function()? clockMs,
  }) : _clockMs = clockMs ?? _defaultClock;

  static final Stopwatch _stopwatch = Stopwatch()..start();
  static int _defaultClock() => _stopwatch.elapsedMilliseconds;

  /// 全局共享实例（用单调时钟，防系统时间回拨导致节流永久失效）。
  static final PageJumpThrottle shared = PageJumpThrottle();

  final Duration defaultWindow;
  final int Function() _clockMs;
  final Map<String, int> _lastAllowedMs = <String, int>{};

  /// 距上次放行已超过窗口（或从未放行过）返回 true 并记录本次时刻；否则返回 false。
  bool allow(String key, {Duration? window}) {
    final w = window ?? defaultWindow;
    final now = _clockMs();
    final last = _lastAllowedMs[key];
    if (last != null && now - last < w.inMilliseconds) return false;
    _lastAllowedMs[key] = now;
    return true;
  }

  /// 重置节流状态（传 null 清全部，测试与页面销毁时用）。
  void reset([String? key]) {
    if (key == null) {
      _lastAllowedMs.clear();
    } else {
      _lastAllowedMs.remove(key);
    }
  }
}
