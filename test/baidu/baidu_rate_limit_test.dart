import 'dart:async';

import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_rate_limit.dart';
import 'package:flutter_test/flutter_test.dart';

/// 百度网盘限频（errno=31034 / HTTP 429）指数退避 + 抖动 + 半开单探测回归。
void main() {
  late int nowMs;
  late List<Duration> sleeps;

  BaiduRateLimiter buildLimiter({
    int maxRetries = 3,
    Duration admissionTimeout = const Duration(minutes: 10),
  }) {
    return BaiduRateLimiter(
      monotonicMs: () => nowMs,
      sleep: (d) async {
        sleeps.add(d);
        nowMs += d.inMilliseconds;
      },
      random: () => 0.0,
      maxRetries: maxRetries,
      admissionTimeout: admissionTimeout,
    );
  }

  setUp(() {
    nowMs = 0;
    sleeps = <Duration>[];
  });

  tearDown(() {
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
    BaiduPanApi.rateLimiter = BaiduRateLimiter();
    BaiduPanApi.resetRateLimiterForTesting();
  });

  test('首次 31034 按基准 1s 冷却退避，恢复后关闭熔断', () async {
    final limiter = buildLimiter();
    var calls = 0;
    final result = await limiter.guard(() async {
      calls++;
      return calls == 1
          ? <String, dynamic>{'errno': 31034}
          : <String, dynamic>{'errno': 0, 'list': <dynamic>[]};
    });
    expect(result['errno'], 0);
    expect(calls, 2);
    expect(sleeps, contains(const Duration(seconds: 1)));
    expect(limiter.isCircuitOpen, isFalse, reason: '非限频响应回来必须关闭熔断');

    sleeps.clear();
    await limiter.guard(() async => <String, dynamic>{'errno': 0});
    expect(sleeps, isEmpty);
  });

  test('probe 再遇 31034 冷却翻倍（1s → 2s → 4s），恢复后冷却复位基准', () async {
    final limiter = buildLimiter(maxRetries: 6);
    final script = <int>[31034, 31034, 31034, 0];
    var index = 0;
    final out = await limiter.guard(() async {
      final code = script[index++];
      return <String, dynamic>{'errno': code};
    });
    expect(out['errno'], 0);
    expect(sleeps.where((d) => d.inSeconds == 1), hasLength(1));
    expect(sleeps.where((d) => d.inSeconds == 2), hasLength(1));
    expect(sleeps.where((d) => d.inSeconds == 4), hasLength(1));
    expect(limiter.cooldown, const Duration(seconds: 1), reason: '关闭熔断后冷却复位到基准值');
  });

  test('HTTP 429 BaiduHttpError 识别为限频；HTTP 500 等非限频错误不重试', () async {
    final limiter = buildLimiter();
    expect(BaiduRateLimiter.isRateLimitHttpError(BaiduHttpError('x', statusCode: 429)), isTrue);
    expect(
      BaiduRateLimiter.isRateLimitHttpError(
        BaiduHttpError('x', statusCode: 200, body: <String, dynamic>{'errno': 31034}),
      ),
      isTrue,
    );
    expect(BaiduRateLimiter.isRateLimitHttpError(BaiduHttpError('x', statusCode: 500)), isFalse);

    var calls = 0;
    final ok = await limiter.guard(() async {
      calls++;
      if (calls == 1) throw BaiduHttpError('HTTP 429', statusCode: 429);
      return <String, dynamic>{'errno': 0};
    });
    expect(ok['errno'], 0);
    expect(calls, 2);

    sleeps.clear();
    var failCalls = 0;
    await expectLater(
      limiter.guard(() async {
        failCalls++;
        throw BaiduHttpError('HTTP 500', statusCode: 500);
      }),
      throwsA(isA<BaiduHttpError>()),
    );
    expect(failCalls, 1, reason: '非 429 非 31034 不得触发限频重试');
    expect(sleeps, isEmpty);
    expect(limiter.isCircuitOpen, isFalse);
  });

  test('限频重试预算耗尽后把 31034 结果交还调用方，不无限挂起', () async {
    final limiter = buildLimiter(maxRetries: 2);
    var calls = 0;
    final result = await limiter.guard(() async {
      calls++;
      return <String, dynamic>{'errno': 31034};
    });
    expect(result['errno'], 31034);
    expect(calls, 3, reason: '1 次首发 + 2 次重试 = 3 次请求后停止');
    expect(sleeps, hasLength(2));
  });

  test('冷却期内并发请求只放行 1 个 probe：probe 未返回前其它请求绝不发网络', () async {
    final limiter = BaiduRateLimiter(
      monotonicMs: () => nowMs,
      sleep: (d) async {
        // 并发测试用真实事件循环调度，避免纯微任务队列自旋。
        await Future<void>.delayed(Duration.zero);
        nowMs += d.inMilliseconds;
      },
      random: () => 0.0,
      maxRetries: 0,
      // 假时钟在真实 80ms 窗口内会累加大量 100ms 步长，显式放宽准入超时避免误触超时。
      admissionTimeout: const Duration(minutes: 10),
    );
    final first = await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    expect(first['errno'], 31034);
    expect(limiter.isCircuitOpen, isTrue);

    // 推进假时钟越过冷却终点：所有等待者醒来后只能竞争唯一 probe。
    nowMs += 5000;
    final probeEntered = Completer<void>();
    final releaseProbe = Completer<void>();
    var callsStarted = 0;

    final futures = List<Future<Map<String, dynamic>>>.generate(6, (_) {
      return limiter.guard(() async {
        callsStarted++;
        final isFirst = callsStarted == 1;
        if (isFirst) {
          probeEntered.complete();
          await releaseProbe.future;
        }
        return <String, dynamic>{'errno': 0};
      });
    });

    await probeEntered.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(callsStarted, 1, reason: 'probe 在飞期间其余 5 个并发请求都不能发网络');
    expect(limiter.probeInFlight, isTrue);

    releaseProbe.complete();
    final results = await Future.wait(futures);
    expect(results.every((r) => r['errno'] == 0), isTrue);
    expect(callsStarted, 6, reason: '熔断关闭后 5 个等待请求各放行一次（1 probe + 5 = 6）');
    expect(limiter.isCircuitOpen, isFalse);
    expect(limiter.probeInFlight, isFalse);
  });

  test('probe 遇无结论网络错误让出探测名额而不误关熔断', () async {
    final limiter = buildLimiter(maxRetries: 1);
    // 先用一次 31034 打开熔断。
    final open = await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    expect(open['errno'], 31034);
    expect(limiter.isCircuitOpen, isTrue);

    // 推进假时钟让冷却到期；下一次作为 probe 发请求时抛超时（无 statusCode / body）。
    nowMs += 2000;
    var probes = 0;
    await expectLater(
      limiter.guard(() async {
        probes++;
        throw BaiduHttpError('GET pan.baidu.com failed'); // 网络超时，statusCode 为 null
      }),
      throwsA(isA<BaiduHttpError>()),
    );
    expect(probes, 1);
    expect(limiter.isCircuitOpen, isTrue, reason: '网络超时对限频无结论，不能关闭熔断');
    expect(limiter.probeInFlight, isFalse, reason: '探测名额必须释放给后续等待者');

    // 下一个等待者接管 probe 成功 -> 熔断关闭。
    final ok = await limiter.guard(() async => <String, dynamic>{'errno': 0});
    expect(ok['errno'], 0);
    expect(limiter.isCircuitOpen, isFalse);
  });

  test('接入 BaiduPanApi：31034 退避不消耗 token 重试预算，token 错误码集合不被污染', () async {
    final limiter = BaiduRateLimiter(
      monotonicMs: () => nowMs,
      sleep: (d) async {
        nowMs += d.inMilliseconds;
      },
      random: () => 0.0,
      admissionTimeout: const Duration(minutes: 10),
    );
    BaiduPanApi.rateLimiter = limiter;
    var tokenForgotten = 0;
    BaiduPanApi.onTokenExpired = ([String? _]) async {
      tokenForgotten++;
    };
    var httpCalls = 0;
    // 顺序：1 次 31034 → 退避成功拿 token → errno=111 → 刷新 token 再试 → 再 111 → BaiduAuthRequired。
    // 若 31034 消耗了 token 预算，第一次 111 就会提前抛 BaiduAuthRequired（少一次 token 尝试）。
    final script = <Map<String, dynamic>>[
      <String, dynamic>{'errno': 31034},
      <String, dynamic>{'errno': 111},
      <String, dynamic>{'errno': 111},
    ];
    BaiduPanApi.httpGetJson = (url) async {
      final item = script[httpCalls];
      httpCalls++;
      return item;
    };
    final api = BaiduPanApi(tokenProvider: () async => 'tok.$tokenForgotten');

    await expectLater(api.list('/'), throwsA(isA<BaiduAuthRequired>()));
    expect(httpCalls, 3, reason: '1 次限频重试 + 2 次独立 token 尝试');
    expect(tokenForgotten, 1, reason: '111 两次只回调一次刷新，第二次直接判授权失效');

    // 20016 是 NAS API 权限码而非 token 码：不得进入 token 刷新分支。
    httpCalls = 0;
    tokenForgotten = 0;
    BaiduPanApi.httpGetJson = (url) async {
      httpCalls++;
      return <String, dynamic>{'errno': 20016};
    };
    await expectLater(api.list('/pan'), throwsA(isA<BaiduApiError>()));
    expect(httpCalls, 1, reason: 'errno=20016 不走 31034 限频重试');
    expect(tokenForgotten, 0, reason: '20016 绝不能触发 token 刷新');
  });

  test('排队等 probe 结论超过 admissionTimeout 抛 TimeoutException；熔断闭合后不受准入超时限制', () async {
    final limiter = buildLimiter(
      maxRetries: 0,
      admissionTimeout: const Duration(seconds: 5),
    );
    // 1s 冷却打开熔断。
    await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    expect(limiter.isCircuitOpen, isTrue);
    nowMs += 2000;

    final probeEntered = Completer<void>();
    final probeRelease = Completer<void>();
    final probeFuture = limiter.guard(() async {
      probeEntered.complete();
      await probeRelease.future;
      return <String, dynamic>{'errno': 0};
    });
    await probeEntered.future;
    expect(limiter.probeInFlight, isTrue);

    // 另一个请求排队等 probe：每次 100ms 假时钟步进，5s 预算耗尽后必须抛超时，不能无限挂起。
    var queuedNetworkCalls = 0;
    await expectLater(
      limiter.guard(() async {
        queuedNetworkCalls++;
        return <String, dynamic>{'errno': 0};
      }),
      throwsA(isA<TimeoutException>()),
    );
    expect(queuedNetworkCalls, 0, reason: '排队超时的请求绝不能发出网络请求');

    // 原 probe 正常完成 → 熔断关闭。
    probeRelease.complete();
    final probeResult = await probeFuture;
    expect(probeResult['errno'], 0);
    expect(limiter.isCircuitOpen, isFalse);

    // 熔断闭合后即使 admissionTimeout 设为 0 也直接放行（不受排队超时参数限制）。
    final closedLimiter = BaiduRateLimiter(admissionTimeout: Duration.zero);
    final ok = await closedLimiter.guard(() async => <String, dynamic>{'errno': 0});
    expect(ok['errno'], 0);
  });

  test('reset() 后旧代次 probe 晚到成功不会误关新代次刚打开的熔断', () async {
    final limiter = buildLimiter(maxRetries: 0);
    await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    nowMs += 2000;

    final probeEntered = Completer<void>();
    final oldProbeRelease = Completer<void>();
    final oldProbeFuture = limiter.guard(() async {
      probeEntered.complete();
      await oldProbeRelease.future;
      return <String, dynamic>{'errno': 0};
    });
    await probeEntered.future;

    // reset 后新代次立刻又遇到限频，重新打开熔断（冷却回到基准 1s）。
    limiter.reset();
    expect(limiter.probeInFlight, isFalse);
    await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    expect(limiter.isCircuitOpen, isTrue);

    oldProbeRelease.complete();
    final oldResult = await oldProbeFuture;
    expect(oldResult['errno'], 0, reason: '旧请求自身的返回值不受 reset 影响');
    expect(limiter.isCircuitOpen, isTrue, reason: '旧代次 probe 成功不能关掉 reset 后新打开的熔断');
    expect(limiter.cooldown, const Duration(seconds: 1));
  });

  test('reset() 后旧代次 probe 晚到再遇 31034 不会重复翻倍新代次冷却或重排熔断窗口', () async {
    final limiter = buildLimiter(maxRetries: 0);
    await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    nowMs += 2000;

    final probeEntered = Completer<void>();
    final oldProbeRelease = Completer<void>();
    final oldProbeFuture = limiter.guard(() async {
      probeEntered.complete();
      await oldProbeRelease.future;
      return <String, dynamic>{'errno': 31034};
    });
    await probeEntered.future;

    limiter.reset();
    // 推进到 10s 时让新代次撞限频：新窗口 openUntil 应为 10s + 1s = 11s。
    nowMs = 10000;
    await limiter.guard(() async => <String, dynamic>{'errno': 31034});
    expect(limiter.cooldown, const Duration(seconds: 1));
    sleeps.clear();

    oldProbeRelease.complete();
    await oldProbeFuture;
    expect(limiter.isCircuitOpen, isTrue);
    expect(limiter.cooldown, const Duration(seconds: 1), reason: '旧 probe 限频结果不能翻倍新代次冷却');
    expect(sleeps, isEmpty, reason: '旧 probe（maxRetries=0）不得把新代次熔断窗口往后推导致额外等待');
  });
}
