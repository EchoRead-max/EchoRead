import 'package:echoread/business/utils/shake_detector.dart';
import 'package:flutter_test/flutter_test.dart';

/// 摇一摇窗口判定算法（Voice ShakeWindow 参数）单元测试。
void main() {
  test('静止重力（0,0,9.8）连续输入多久都不会误判为摇晃', () {
    final det = ShakeDetector();
    var hit = false;
    for (var t = 0; t <= 5000; t += 20) {
      if (det.addSample(0, 0, 9.80665, t)) hit = true;
    }
    expect(hit, isFalse);
  });

  test('只有短促一冲（<250ms 跨度）不满足窗口时长，不触发', () {
    final det = ShakeDetector();
    var hit = false;
    // 6 帧强加速只分布在 100ms 内。
    for (var i = 0; i < 6; i++) {
      if (det.addSample(16, 12, 14, i * 20)) hit = true;
    }
    expect(hit, isFalse);
  });

  test('持续有效摇晃在窗口内触发一次，冷却期内不重复触发', () {
    final det = ShakeDetector();
    var hits = 0;
    // 每 20ms 一帧：3 帧高加速度 + 1 帧回落到重力附近 -> 加速占比 75% ≥ 60%。
    for (var i = 0; i < 40; i++) {
      final accel = i % 4 != 3;
      final x = accel ? 15.0 : 1.0;
      final y = accel ? 12.0 : 1.0;
      final z = accel ? 14.0 : 9.8;
      if (det.addSample(x, y, z, i * 20)) hits++;
    }
    expect(hits, 1, reason: '一次持续摇晃手势只算一次，冷却 1.2s 内不连发');
  });

  test('加速样本占比低于 60% 的普通晃动不触发', () {
    final det = ShakeDetector();
    var hit = false;
    for (var i = 0; i < 40; i++) {
      final accel = i % 10 == 0; // 仅 10% 高加速度样本
      final x = accel ? 18.0 : 2.0;
      if (det.addSample(x, 1, 9.8, i * 20)) hit = true;
    }
    expect(hit, isFalse);
  });

  test('时间戳倒退时清空旧窗口，不会因负跨度抛错', () {
    final det = ShakeDetector();
    for (var i = 0; i < 5; i++) {
      det.addSample(16, 12, 14, 1000 + i * 30);
    }
    expect(() => det.addSample(0, 0, 9.8, 200), returnsNormally);
  });
}
