import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const settings = WebDavSkipSettings(outroEnabled: true, outroSeconds: 30);
  const duration = Duration(minutes: 20);

  bool canTrigger({
    required Duration position,
    required bool hasNext,
    bool armed = true,
    required String key,
    required OutroSkipGate gate,
    required int nowMs,
  }) {
    if (!shouldSkipOutro(
      settings: settings,
      position: position,
      duration: duration,
      hasNext: hasNext,
      armed: armed,
    )) {
      return false;
    }
    return gate.tryStart(key, nowMs: nowMs);
  }

  group('OutroSkipGate 片尾跳转单次锁与边界', () {
    test('连续 position tick：同一集只切一次，complete 后剩余 tick 仍不切', () {
      final gate = OutroSkipGate();
      var switches = 0;
      for (var sec = 0; sec < 15; sec++) {
        // 距结尾 29s → 15s 连续 15 个 1s 位置 tick。
        final pos = duration - Duration(seconds: 29 - sec);
        if (canTrigger(position: pos, hasNext: true, key: 'ep1', gate: gate, nowMs: 10000 + sec * 1000)) {
          gate.complete('ep1');
          switches++;
        }
      }
      expect(switches, 1, reason: '连续位置事件只能切一次下一集');
    });

    test('在途期间（切集未完成）全局单飞：旧集迟到 tick 与同帧连发都被挡住', () {
      final gate = OutroSkipGate();
      expect(gate.tryStart('ep1', nowMs: 1000), isTrue);
      expect(gate.isInFlight('ep1'), isTrue);
      // 切集网络/seek 还没回来时连续 tick：
      expect(gate.tryStart('ep1', nowMs: 1100), isFalse);
      expect(gate.tryStart('ep1', nowMs: 1200), isFalse);
      // 其他集的迟到/并发触发也不能并发切：
      expect(gate.tryStart('ep2', nowMs: 1200), isFalse);
      gate.complete('ep1');
      expect(gate.isInFlight('ep1'), isFalse);
      // 已切到下一集 ep2：ep2 播到片尾仍可正常再跳，不被 ep1 的完成标记误锁。
      expect(gate.tryStart('ep2', nowMs: 50000), isTrue);
    });

    test('completed 边界、最后一集、片尾前 300ms 保护窗：均不触发也不占锁', () {
      final gate = OutroSkipGate();
      expect(canTrigger(position: duration, hasNext: true, key: 'ep1', gate: gate, nowMs: 0), isFalse,
          reason: 'position == duration（completed 边界）不跳');
      expect(canTrigger(position: duration - const Duration(seconds: 10), hasNext: false, key: 'ep1', gate: gate, nowMs: 0),
          isFalse, reason: '最后一集没有下一集，留给自然播完记听完');
      expect(canTrigger(position: duration - const Duration(milliseconds: 200), hasNext: true, key: 'ep1', gate: gate, nowMs: 0),
          isFalse, reason: '剩 200ms 交给自然切集，不抢');
      expect(gate.tryStart('anything', nowMs: 1), isTrue, reason: '上述判断都未消耗 gate 名额');
    });

    test('起播已在片尾窗口内（outroArmed=false）：不立刻把用户踢去下一集', () {
      final gate = OutroSkipGate();
      expect(
        canTrigger(
          position: duration - const Duration(seconds: 10),
          hasNext: true,
          armed: false,
          key: 'ep1',
          gate: gate,
          nowMs: 0,
        ),
        isFalse,
      );
    });

    test('切集失败：冷却窗口内不热重试，冷却后允许重试且成功后锁定', () {
      final gate = OutroSkipGate();
      expect(gate.tryStart('ep1', nowMs: 10000), isTrue);
      gate.fail('ep1', nowMs: 10050);
      expect(gate.isInFlight('ep1'), isFalse);
      // 失败 1s 后（默认 3s 冷却内）：拒绝，防止每秒 tick 硬跳。
      expect(gate.tryStart('ep1', nowMs: 11050), isFalse);
      expect(gate.tryStart('ep1', nowMs: 12900), isFalse);
      // 超过 3s 冷却：允许重试；成功 complete 后本集不再跳。
      expect(gate.tryStart('ep1', nowMs: 13100), isTrue);
      gate.complete('ep1');
      expect(gate.tryStart('ep1', nowMs: 60000), isFalse);
    });

    test('失败冷却遇系统墙钟回拨（nowMs < failedAtMs）：不按负差值误判仍在冷却，允许重新占用', () {
      final gate = OutroSkipGate();
      expect(gate.tryStart('ep1', nowMs: 10000), isTrue);
      gate.fail('ep1', nowMs: 10050);
      expect(gate.tryStart('ep1', nowMs: 10500), isFalse, reason: '前置：正常冷却窗口内确实拦截');

      // 用户改系统时间 / 时区外对时导致墙钟回拨了 10 秒（调用方传的是 DateTime.now() 墙钟毫秒）：
      // nowMs - failedAtMs 变成负数，若只写 `< failureCooldownMs` 会一直判为冷却中而锁死跳过。
      expect(gate.tryStart('ep1', nowMs: 50), isTrue, reason: '时钟回拨与在途超时同口径：负差值视为冷却不再有效，放行接管');
      expect(gate.isInFlight('ep1'), isTrue);
    });

    test('reset 后清空完成与冷却记录（重新载入队列/测试清理用）', () {
      final gate = OutroSkipGate();
      expect(gate.tryStart('ep1', nowMs: 1000), isTrue);
      gate.complete('ep1');
      gate.reset();
      expect(gate.isDone('ep1'), isFalse);
      expect(gate.tryStart('ep1', nowMs: 1001), isTrue);
    });

    test('在途 future 永久挂起时超过 inFlightTimeoutMs 自愈接管，不永久锁死', () {
      final gate = OutroSkipGate();
      expect(gate.tryStart('ep1', nowMs: 1000), isTrue);
      // 默认 30s 超时内：同集和其它集都继续让位。
      expect(gate.tryStart('ep1', nowMs: 1000 + 29999), isFalse);
      expect(gate.tryStart('ep2', nowMs: 1000 + 29999), isFalse);
      // 到达 30s 边界：视为卡死名额，允许新一次切集接管并重新计时。
      expect(gate.tryStart('ep1', nowMs: 31000), isTrue);
      expect(gate.isInFlight('ep1'), isTrue);
      expect(gate.tryStart('ep2', nowMs: 31000 + 1000), isFalse, reason: '接管后新在途重新计满超时才让位');
      gate.complete('ep1');
      expect(gate.isInFlight('ep1'), isFalse);
    });

    test('自定义 inFlightTimeoutMs 生效且 reset 同步清在途计时', () {
      final gate = OutroSkipGate(inFlightTimeoutMs: 5000);
      expect(gate.tryStart('ep1', nowMs: 0), isTrue);
      expect(gate.tryStart('ep2', nowMs: 4999), isFalse);
      expect(gate.tryStart('ep2', nowMs: 5000), isTrue);
      expect(gate.isInFlight('ep2'), isTrue);
      gate.reset();
      expect(gate.isInFlight('ep2'), isFalse);
      expect(gate.tryStart('ep1', nowMs: 5001), isTrue);
    });
  });
}
