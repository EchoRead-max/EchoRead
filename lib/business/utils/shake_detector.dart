import 'dart:collection';

/// 摇一摇窗口检测器（纯 Dart、零第三方依赖；参数参考开源阅读 Voice 的
/// `ShakeWindow` / `ShakeDetectorImpl`）：
/// * 输入加速度单位为 m/s² 且含重力（Android 原生即此单位，iOS CoreMotion 的 g 由原生侧乘 9.80665 换算）。
/// * 单帧模平方 `x²+y²+z² > 12² = 144` 记为一次加速样本（静止重力约 9.8² = 96，不会误判）。
/// * 500ms 滑窗内：样本数 ≥ 4、首尾时间跨度 ≥ 250ms、加速样本占比 ≥ 0.6，才判定为一次有效摇晃。
///   单独猛晃一下（样本不够/跨度太短）或普通翻身（加速峰值占比低）都不会触发。
/// * 触发后清空窗口并进入冷却期（默认 1.2s），避免一次挥动连续触发十几次重置定时。
class ShakeDetector {
  ShakeDetector({
    this.maxWindowMs = 500,
    this.minWindowMs = 250,
    this.minSamples = 4,
    this.minAcceleratingShare = 0.6,
    this.minMagnitudeSquared = 144.0,
    this.cooldownMs = 1200,
  });

  final int maxWindowMs;
  final int minWindowMs;
  final int minSamples;
  final double minAcceleratingShare;
  final double minMagnitudeSquared;
  final int cooldownMs;

  final Queue<({int t, bool accelerating})> _samples = Queue<({int t, bool accelerating})>();
  int? _lastTriggeredAt;
  int? _lastTimestamp;

  void reset() {
    _samples.clear();
    _lastTriggeredAt = null;
    _lastTimestamp = null;
  }

  /// 喂入一帧加速度；返回 true 表示此刻构成一次有效摇晃。
  bool addSample(double x, double y, double z, int timestampMs) {
    final lastT = _lastTimestamp;
    if (lastT != null && timestampMs < lastT) {
      // 单调性破坏（系统对时/测试时钟回拨）：丢弃旧样本重来。
      _samples.clear();
      _lastTriggeredAt = null;
    }
    _lastTimestamp = timestampMs;

    final lastFire = _lastTriggeredAt;
    if (lastFire != null && timestampMs < lastFire + cooldownMs) {
      _samples.clear();
      return false;
    }

    _samples.addLast((
      t: timestampMs,
      accelerating: x * x + y * y + z * z > minMagnitudeSquared,
    ));
    while (_samples.isNotEmpty && timestampMs - _samples.first.t > maxWindowMs) {
      _samples.removeFirst();
    }
    if (_samples.length < minSamples) return false;
    final span = timestampMs - _samples.first.t;
    if (span < minWindowMs || span <= 0) return false;

    var acceleratingCount = 0;
    for (final s in _samples) {
      if (s.accelerating) acceleratingCount++;
    }
    if (acceleratingCount / _samples.length < minAcceleratingShare) return false;

    _lastTriggeredAt = timestampMs;
    _samples.clear();
    return true;
  }
}
