import 'dart:async';
import 'dart:math';

import 'package:echoread/business/baidu/baidu_oauth.dart';

/// 百度网盘 API 限频（errno=31034 / HTTP 429）退避与半开熔断器。
///
/// 参考 OpenList `baidu_util.go`（PR #3255）的半开冷却策略：
/// * 首次遇到 31034 立即打开熔断（基准 1s，指数翻倍至封顶 30s，叠加 0~300ms 抖动），
///   避免多并发任务各自同时重试造成「重试风暴」再次触发风控；
/// * 冷却期间其它请求等待，不直接打网关；冷却到期只放行 **1 个探测请求**（probe），
///   其余并发请求继续等待；
/// * probe 拿到非 31034 响应（含服务端明确返回的 token 失效/业务错误）→ 关闭熔断，
///   放行所有等待者；probe 再遇 31034 → 升级冷却并重新进入下一轮单探测；
/// * probe 遇到超时/连接失败等「无结论」错误 → 让出探测名额给后续等待者，不误关熔断；
/// * 每个逻辑请求自身的限频重试有上限（默认 3 次），预算耗尽后把限频结果原样交还
///   调用方（31034 JSON 或 429 BaiduHttpError），绝不无限挂起。
///
/// 与 token 刷新重试（errno 110/111/-6）完全独立：刷新 token 不会解限频，
/// 限频重试也不会消耗 token 重试次数。
/// 时钟、休眠与随机数均可注入，单测无需真实等待。
class BaiduRateLimiter {
  BaiduRateLimiter({
    int Function()? monotonicMs,
    Future<void> Function(Duration)? sleep,
    double Function()? random,
    this.baseCooldown = const Duration(seconds: 1),
    this.maxCooldown = const Duration(seconds: 30),
    this.maxRetries = 3,
    this.admissionTimeout = const Duration(seconds: 45),
  })  : _monotonicMs = monotonicMs ?? (() => _defaultClock.elapsedMilliseconds),
        _sleep = sleep ?? Future<void>.delayed,
        _random = random ?? Random().nextDouble {
    _cooldown = baseCooldown;
  }

  static final Stopwatch _defaultClock = Stopwatch()..start();

  final int Function() _monotonicMs;
  final Future<void> Function(Duration) _sleep;
  final double Function() _random;

  final Duration baseCooldown;
  final Duration maxCooldown;

  /// 单次逻辑请求最多因限频额外重试的次数。
  final int maxRetries;

  /// 排队等熔断放行（冷却等待 + 等其它 probe 结论）的总时间上限：
  /// 防止探测反复超时/网络半断开时调用方在 [_acquirePermit] 里无限挂起。
  final Duration admissionTimeout;

  static const int rateLimitErrno = 31034;

  late Duration _cooldown;
  int? _openUntilMs;

  /// 半开探测是否正在进行。从置 true 到本次探测结束的整条路径上不会释放给
  /// 第二个请求，因此「只有一个 probe」不依赖锁（Dart 单线程同步段保证）。
  bool _probeInFlight = false;

  /// 熔断器代次：[reset] 时递增。reset 前发出的在途 probe 晚到返回时，
  /// 只能结束它自己的那次请求，不能再改新代次的熔断状态（否则旧 probe
  /// 成功后会把 reset 后刚打开的新熔断误关掉，或旧 probe 失败再误开一次）。
  int _generation = 0;

  bool get isCircuitOpen => _openUntilMs != null;
  bool get probeInFlight => _probeInFlight;
  Duration get cooldown => _cooldown;

  void reset() {
    _generation++;
    _cooldown = baseCooldown;
    _openUntilMs = null;
    _probeInFlight = false;
  }

  static bool isRateLimitBody(Map<String, dynamic> json) {
    final errno = json['errno'] ?? json['error_code'];
    return errno == rateLimitErrno || errno == '$rateLimitErrno';
  }

  static bool isRateLimitHttpError(BaiduHttpError error) {
    if (error.statusCode == 429) return true;
    final body = error.body;
    return body != null && isRateLimitBody(body);
  }

  /// 包裹一次 API GET：遇到 31034 / HTTP 429 时按熔断冷却退避并重试。
  /// 非限频响应原样返回（token 错误交给外层处理）；非限频异常原样抛出。
  Future<Map<String, dynamic>> guard(Future<Map<String, dynamic>> Function() request) async {
    var retriesLeft = maxRetries;
    while (true) {
      final permit = await _acquirePermit();
      Map<String, dynamic>? rateLimitedBody;
      BaiduHttpError? rateLimitedError;
      try {
        final json = await request();
        if (!isRateLimitBody(json)) {
          _onConcluded(permit);
          return json;
        }
        rateLimitedBody = json;
      } on BaiduHttpError catch (e) {
        if (!isRateLimitHttpError(e)) {
          // 非 429 的 HTTP 错误或超时/断网：对限频来说无结论，不能让探测误关熔断。
          _onInconclusiveError(permit);
          rethrow;
        }
        rateLimitedError = e;
      } catch (_) {
        // 非 BaiduHttpError 异常（如 BaiduTokenExpired，继承自 BaiduApiError）：
        // 必须走兜底分支释放 probe 名额，绝不能漏放导致熔断永久卡在半开。
        _onInconclusiveError(permit);
        rethrow;
      }

      final escalated = _onRateLimited(permit);
      if (retriesLeft <= 0) {
        if (rateLimitedBody != null) return rateLimitedBody;
        throw rateLimitedError!;
      }
      retriesLeft--;
      final baseWaitMs = escalated ? _cooldown.inMilliseconds : _remainingCooldownMs();
      final jitterMs = (_random() * 300).round();
      final waitMs = (baseWaitMs > 0 ? baseWaitMs : 50) + jitterMs;
      await _sleep(Duration(milliseconds: waitMs));
    }
  }

  Future<_Permit> _acquirePermit() async {
    final deadlineMs = _monotonicMs() + admissionTimeout.inMilliseconds;
    while (true) {
      final now = _monotonicMs();
      final openUntil = _openUntilMs;
      if (openUntil == null) {
        // 熔断未打开时无需排队，不受排队超时参数影响直接放行。
        return _Permit(probe: false, generation: _generation);
      }
      if (now >= deadlineMs) {
        throw TimeoutException('Baidu rate-limit admission timed out', admissionTimeout);
      }
      if (now >= openUntil) {
        if (!_probeInFlight) {
          _probeInFlight = true;
          return _Permit(probe: true, generation: _generation);
        }
        // 已有探测在飞：短暂等待其结论，醒来后重新检查熔断状态。
        await _sleep(const Duration(milliseconds: 100));
        continue;
      }
      // 冷却未到期：不在冷却中途放普通请求，统一等冷却结束后再竞争唯一 probe。
      final remainingMs = openUntil - now;
      final jitterMs = remainingMs >= 200 ? (_random() * 50).round() : 0;
      await _sleep(Duration(milliseconds: remainingMs + jitterMs));
    }
  }

  void _onConcluded(_Permit permit) {
    if (permit.generation != _generation) return;
    if (permit.probe) {
      // probe 拿到非 31034 响应：服务端已不再限频，关闭熔断并放行所有等待者。
      _probeInFlight = false;
      _openUntilMs = null;
      _cooldown = baseCooldown;
    } else if (_openUntilMs == null) {
      _cooldown = baseCooldown;
    }
  }

  void _onInconclusiveError(_Permit permit) {
    if (permit.generation != _generation || !permit.probe) return;
    _probeInFlight = false;
    final now = _monotonicMs();
    final openUntil = _openUntilMs;
    if (openUntil != null && now >= openUntil) {
      // 冷却刚好到期但探测无结论：稍候片刻让下一个等待者接任 probe，避免忙等。
      _openUntilMs = now + 200;
    }
  }

  /// 返回 true 表示本次触发了熔断（重开或升级冷却）；false 表示熔断已开着、
  /// 本次只是并发请求跟着撞上限频（不重复翻倍冷却，只按当前冷却等待）。
  bool _onRateLimited(_Permit permit) {
    if (permit.generation != _generation) return false;
    final now = _monotonicMs();
    if (permit.probe) {
      _probeInFlight = false;
      _cooldown = _nextCooldown(_cooldown);
      _openUntilMs = now + _cooldown.inMilliseconds;
      return true;
    }
    if (_openUntilMs == null) {
      // 闭合态首次限频：按基准冷却（默认 1s）打开熔断。
      _cooldown = baseCooldown;
      _openUntilMs = now + _cooldown.inMilliseconds;
      return true;
    }
    return false;
  }

  Duration _nextCooldown(Duration current) {
    final doubled = current.inMilliseconds * 2;
    final baseMs = baseCooldown.inMilliseconds;
    final scaled = doubled < baseMs ? baseMs : doubled;
    final capMs = maxCooldown.inMilliseconds;
    return Duration(milliseconds: scaled > capMs ? capMs : scaled);
  }

  int _remainingCooldownMs() {
    final openUntil = _openUntilMs;
    if (openUntil == null) return 0;
    final remaining = openUntil - _monotonicMs();
    return remaining > 0 ? remaining : 0;
  }
}

class _Permit {
  const _Permit({required this.probe, required this.generation});
  final bool probe;
  final int generation;
}
