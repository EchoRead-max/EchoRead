import 'dart:async';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_dlink_cache.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BaiduDlinkCache 过期预判与单飞', () {
    test('新鲜缓存命中只解析一次；临期（剩余 < 2 分钟安全余量）自动重解析', () async {
      var now = 1000000;
      final cache = BaiduDlinkCache(clockMs: () => now);
      var calls = 0;
      final expiresSec = (now + const Duration(minutes: 10).inMilliseconds) ~/ 1000;
      Future<String> loader(int id) async {
        calls++;
        return 'https://d.example.com/f$id?expires=$expiresSec&n=$calls';
      }

      final first = await cache.resolve(1, loader);
      expect(calls, 1);
      // 还剩 7 分钟：在安全余量之上，直接命中缓存。
      now += const Duration(minutes: 3).inMilliseconds;
      final second = await cache.resolve(1, loader);
      expect(second, first);
      expect(calls, 1);

      // 前进到距过期只剩 90 秒（< 2 分钟安全余量）：必须提前刷新。
      now = expiresSec * 1000 - const Duration(seconds: 90).inMilliseconds;
      final third = await cache.resolve(1, loader);
      expect(calls, 2);
      expect(third, isNot(first));
      expect(cache.peekFresh(1), third);
    });

    test('刚刷新的直链真实剩余寿命短于冷却窗：冷却窗内一旦真过期也不得继续返回', () async {
      var now = 1000000; // 1000s 整，秒级 expires 换算无取整误差
      final cache = BaiduDlinkCache(clockMs: () => now);
      var calls = 0;
      Future<String> loader(int id) async {
        calls++;
        final expiresSec = (now ~/ 1000) + 30; // CDN 只给了 30 秒有效期
        return 'https://d.example.com/f$id?expires=$expiresSec&n=$calls';
      }

      final first = await cache.resolve(1, loader);
      expect(calls, 1);

      // 20s 后：还在 60s 重解析冷却窗内、且真实有效期未到（剩 10s）→ 冷却窗容忍不重打 API。
      now += const Duration(seconds: 20).inMilliseconds;
      expect(cache.peekFresh(1), first);

      // 再过 20s（累计 40s）：冷却窗（60s）未结束，但直链真实有效期（30s）已过！
      // 缓存里绝不能因为人为抬高 expiresAtMs 而把已过期的 URL 当新鲜直链交出去。
      now += const Duration(seconds: 20).inMilliseconds;
      expect(cache.peekFresh(1), isNull, reason: '真实有效期已过的直链不得因冷却窗或假过期时间继续返回');
      final refreshed = await cache.resolve(1, loader);
      expect(calls, 2, reason: '真过期后 resolve 必须重新解析直链');
      expect(refreshed, isNot(first));
    });

    test('computeExpiryMs：支持秒/毫秒时间戳与 expire 别名，非法或已过期退回默认 TTL', () {
      const now = 1700000000000;
      const ttlMs = 1800000; // 30 分钟
      final secExpiry = now ~/ 1000 + 3600;
      expect(BaiduDlinkCache.computeExpiryMs('https://a.example.com/x?expires=$secExpiry', now, defaultTtlMs: ttlMs),
          secExpiry * 1000);
      expect(BaiduDlinkCache.computeExpiryMs('https://a.example.com/x?expire=${now + 600000}', now, defaultTtlMs: ttlMs),
          now + 600000);
      expect(BaiduDlinkCache.computeExpiryMs('https://a.example.com/x?expires=abc', now, defaultTtlMs: ttlMs),
          now + ttlMs);
      expect(BaiduDlinkCache.computeExpiryMs('https://a.example.com/x?expires=1000', now, defaultTtlMs: ttlMs),
          now + ttlMs);
      expect(BaiduDlinkCache.computeExpiryMs('not a uri', now, defaultTtlMs: ttlMs), now + ttlMs);
    });

    test('clear() 切号后不合并旧代次在途解析：新账号拿到自己的 dlink，旧结果不回填也不误删新在途', () async {
      final cache = BaiduDlinkCache();
      final oldGate = Completer<void>();
      var newLoaderCalls = 0;

      // 旧账号请求已发出、还在等 filemetas 网络回包。
      final oldFuture = cache.resolve(1, (id) async {
        await oldGate.future;
        return 'https://d.example.com/old?token=OLD_ACCOUNT';
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // 退出登录 / 切号：clear() 清空旧缓存并递增代次。
      cache.clear();

      // 新账号立即点播同一个 fsId：绝不能直接合并旧账号的在途请求而拿到旧 token 的直链。
      final newFuture = cache.resolve(1, (id) async {
        newLoaderCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return 'https://d.example.com/new?token=NEW_ACCOUNT';
      });
      // 旧账号请求在新请求还在途中时才晚到完成：不得删掉新请求的在途名额、也不得回填缓存。
      await Future<void>.delayed(const Duration(milliseconds: 5));
      oldGate.complete();
      final oldResult = await oldFuture;
      expect(oldResult, contains('OLD_ACCOUNT'), reason: '发起旧请求的自己仍能拿到它那次结果');

      final newResult = await newFuture;
      expect(newLoaderCalls, 1, reason: 'clear() 后新代次的 resolve 必须发起新账号自己的解析，而非合并旧在途');
      expect(newResult, 'https://d.example.com/new?token=NEW_ACCOUNT');
      expect(cache.peekFresh(1), newResult, reason: '最终缓存里只能留着当前代次解析出的新直链');
    });

    test('默认单调时钟 + URL 墙钟 expires：按墙钟换算剩余寿命存到单调轴，安全余量到期照常提前刷新', () async {
      // 默认单调时钟（进程启动后 50s，数值很小）与 dlink URL 里的 Unix 墙钟 expires 不在同一时间轴：
      // 若直接把 epochMs（~1.798e12）与单调 now（~5e4）比较，安全余量与过期判断会永远失效。
      var mono = 50000;
      const wallNowMs = 1798000000000; // 可被 1000 整除，避开秒级取整误差
      final cache = BaiduDlinkCache(
        clockMs: () => mono,
        wallClockMs: () => wallNowMs,
      );
      var calls = 0;
      final expiresSec = wallNowMs ~/ 1000 + 600; // 墙钟 10 分钟后过期
      Future<String> loader(int id) async {
        calls++;
        return 'https://d.example.com/f$id?expires=$expiresSec&n=$calls';
      }

      final first = await cache.resolve(1, loader);
      expect(calls, 1);

      // 单调时钟走过 5 分钟（>60s 重解析冷却窗）：还剩 5 分钟寿命（>2 分钟安全余量），命中缓存。
      mono += const Duration(minutes: 5).inMilliseconds;
      expect(cache.peekFresh(1), first);
      expect(calls, 1, reason: '仍在安全余量之上且已过冷却窗时应正常命中，不空打 filemetas');

      // 单调时钟再走 3 分 10 秒（累计 8 分 10 秒）：只剩 1 分 50 秒 < 2 分钟安全余量，必须提前重解析。
      mono += const Duration(minutes: 3, seconds: 10).inMilliseconds;
      expect(cache.peekFresh(1), isNull, reason: '剩余寿命不足安全余量时必须判为临期，不能被墙钟 epoch 撑成永不过期');
      final second = await cache.resolve(1, loader);
      expect(calls, 2, reason: '临期 resolve 必须触发重新解析');
      expect(second, isNot(first));
      expect(cache.peekFresh(1), second);
    });

    test('并发 10 个 resolve 合并为一次网络解析（在途单飞），且全部拿到同一结果', () async {
      final cache = BaiduDlinkCache();
      final gate = Completer<void>();
      var calls = 0;
      final futures = List.generate(10, (_) {
        return cache.resolve(7, (id) async {
          calls++;
          await gate.future;
          return 'https://d.example.com/$id';
        });
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(calls, 1, reason: '在途请求未完成前不能重复打 filemetas');
      gate.complete();
      final results = await Future.wait(futures);
      expect(results.every((e) => e == 'https://d.example.com/7'), isTrue);
      expect(cache.length, 1);
    });

    test('prefetch 预热后 resolve 直接命中缓存；prefetch 失败静默不抛且可再次解析', () async {
      final cache = BaiduDlinkCache();
      var calls = 0;
      await cache.prefetch(3, (id) async {
        calls++;
        return 'https://d.example.com/$id-prefetched';
      });
      expect(calls, 1);
      final got = await cache.resolve(3, (id) async {
        calls++;
        return 'https://d.example.com/unused';
      });
      expect(got, 'https://d.example.com/3-prefetched');
      expect(calls, 1);

      // 失败的预解析不污染缓存、不泄漏到 zone 成为未捕获异步异常，也不卡死在途表。
      await cache.prefetch(4, (id) async => throw StateError('net down'));
      expect(cache.peekFresh(4), isNull);
      final recovered = await cache.resolve(4, (id) async => 'https://d.example.com/4-ok');
      expect(recovered, 'https://d.example.com/4-ok');
    });

    test('resolve 失败后释放单飞名额，后续重试能成功', () async {
      final cache = BaiduDlinkCache();
      var calls = 0;
      Future<String> loader(int id) async {
        calls++;
        if (calls == 1) throw StateError('timeout');
        return 'https://d.example.com/retry-ok';
      }
      await expectLater(cache.resolve(5, loader), throwsA(isA<StateError>()));
      final got = await cache.resolve(5, loader);
      expect(got, 'https://d.example.com/retry-ok');
      expect(calls, 2);
    });

    test('invalidate 的 expectedUrl 保护：旧直链晚到的 403 不会误删刚解析的新直链', () async {
      final cache = BaiduDlinkCache();
      final oldUrl = await cache.resolve(8, (_) async => 'https://d.example.com/old');
      final newUrl = await cache.resolve(8, (_) async => 'https://d.example.com/new', forceRefresh: true);
      expect(newUrl, isNot(oldUrl));
      // 另一个并发请求拿着 oldUrl 才收到 403：不应删掉已更新的 newUrl。
      cache.invalidate(8, expectedUrl: oldUrl);
      expect(cache.peekFresh(8), newUrl);
      // 真正拿着当前缓存 URL 的 403 才清掉。
      cache.invalidate(8, expectedUrl: newUrl);
      expect(cache.peekFresh(8), isNull);
    });

    test('容量上限与 clear：不无限膨胀', () async {
      final cache = BaiduDlinkCache(maxEntries: 4);
      for (var i = 1; i <= 10; i++) {
        await cache.resolve(i, (id) async => 'https://d.example.com/$id');
      }
      expect(cache.length, 4);
      expect(cache.peekFresh(10), isNotNull);
      cache.clear();
      expect(cache.length, 0);
      expect(cache.peekFresh(10), isNull);
    });

    test('clear() 期间仍在途的旧请求完成后不回填缓存（防切号旧 token 复活）', () async {
      final cache = BaiduDlinkCache();
      final gate = Completer<void>();
      final inflight = cache.resolve(77, (id) async {
        await gate.future;
        return 'https://d.example.com/77?access_token=old_account';
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
      cache.clear();
      gate.complete();
      final result = await inflight;
      expect(result, contains('old_account'), reason: '已发起的调用仍能拿到本次请求结果');
      expect(cache.length, 0, reason: '但旧代次结果不得重新写回缓存');
      expect(cache.peekFresh(77), isNull);
    });
  });

  group('BaiduStreamAudioSource 共享 dlink 缓存集成', () {
    final storage = <String, String>{};
    const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

    Future<Object?> secureHandler(MethodCall call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'read':
          return storage[args['key'] as String?];
        case 'write':
          storage[args['key'] as String? ?? ''] = args['value'] as String? ?? '';
          return null;
        case 'delete':
          storage.remove(args['key'] as String?);
          return null;
        case 'readAll':
          return storage;
        case 'deleteAll':
          storage.clear();
          return null;
        case 'containsKey':
          return storage.containsKey(args['key'] as String?);
      }
      return null;
    }

    Future<void> seedToken() => BaiduStore.saveTokens(
          const BaiduTokens(
            accessToken: 'at.dlink',
            refreshToken: 'rt.dlink',
            expiresInSeconds: 30 * 24 * 3600,
            scope: 'basic,netdisk',
          ),
          issuedAt: DateTime.now(),
        );

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      SPUtils.prefs = await SharedPreferences.getInstance();
      storage.clear();
      SecureStore.resetCacheForTesting();
      BaiduStore.resetForTesting();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureChannel, secureHandler);
    });

    tearDown(() {
      BaiduStreamAudioSource.clientFactory = http.Client.new;
      BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
      BaiduPanApi.onTokenExpired = null;
      BaiduStore.resetForTesting();
      SecureStore.resetCacheForTesting();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureChannel, null);
    });

    test('两个 AudioSource 实例共用缓存只打一次 filemetas；403 时按 expectedUrl 失效并重解析新直链', () async {
      await seedToken();
      var apiCalls = 0;
      BaiduPanApi.httpGetJson = (url) async {
        apiCalls++;
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 1, 'dlink': 'https://d.pcs.baidu.com/file/a?sig=$apiCalls'},
          ],
        };
      };
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        final sig = request.url.queryParameters['sig'];
        if (sig == '1') {
          return http.StreamedResponse(const Stream<List<int>>.empty(), 403, contentLength: 0);
        }
        final bytes = List<int>.generate(100, (i) => i);
        return http.StreamedResponse(
          http.ByteStream.fromBytes(bytes),
          206,
          headers: {'content-range': 'bytes 0-99/1000'},
          contentLength: 100,
        );
      });

      final sharedCache = BaiduDlinkCache();
      // 第一个实例先拿到 sig=1 并触发 403：应自动失效重解析到 sig=2。
      final s1 = BaiduStreamAudioSource(
        fsId: 1,
        path: '/b/01.mp3',
        name: '01.mp3',
        size: 1000,
        dlinkCache: sharedCache,
      );
      final r1 = await s1.request(0, 100);
      final got1 = <int>[];
      await for (final chunk in r1.stream) {
        got1.addAll(chunk);
      }
      expect(got1.length, 100);
      expect(apiCalls, 2, reason: '首次解析 + 403 后重解析各一次');
      expect(sharedCache.peekFresh(1), isNotNull);
      expect(sharedCache.peekFresh(1), contains('sig=2'));

      // 第二个实例（模拟切集/队列重建）复用同一缓存：不再打 filemetas。
      final s2 = BaiduStreamAudioSource(
        fsId: 1,
        path: '/b/01.mp3',
        name: '01.mp3',
        size: 1000,
        dlinkCache: sharedCache,
      );
      final r2 = await s2.request(0, 100);
      await for (final _ in r2.stream) {}
      expect(apiCalls, 2, reason: '预解析/共享缓存命中后第二个实例零额外 filemetas 调用');
    });
  });
}
