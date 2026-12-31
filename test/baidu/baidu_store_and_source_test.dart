import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:echoread/business/baidu/baidu_audio_source.dart';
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

/// 百度音频源与令牌存储的回归：
/// * tag 必须是 MediaItem（锁屏/控制中心按 tag 识别，String tag 一播就炸）
/// * request() 的 Range/200/206 语义（offset 必须与数据起点一致）
/// * 重启后令牌要能从安全存储预载回来（预载列表缺 key = 每次重启强制重新授权）
/// * refresh 单飞 / 吊销清账 / 网络错误不被误报成「需要重新授权」
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  Future<void> seedFreshToken() async {
    await BaiduStore.saveTokens(
      const BaiduTokens(accessToken: 'at.live', refreshToken: 'rt.live', expiresInSeconds: 30 * 24 * 3600, scope: 'basic,netdisk'),
      issuedAt: DateTime.now(),
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    storage.clear();
    SecureStore.resetCacheForTesting();
    BaiduStore.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, secureHandler);
    BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 1, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1'},
          ],
        };
  });

  tearDown(() async {
    BaiduStreamAudioSource.clientFactory = http.Client.new;
    BaiduStreamAudioSource.idleTimeoutForTesting = const Duration(seconds: 45);
    BaiduOAuth.injectHttpForTesting(null);
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
    BaiduStore.resetForTesting();
    SecureStore.resetCacheForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
  });

  group('BaiduStreamAudioSource', () {
    test('tag 必须是 MediaItem：标题去扩展名、专辑标百度网盘（extras 留空保解耦）', () async {
      await seedFreshToken();
      final source = BaiduStreamAudioSource(fsId: 42, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final tag = source.tag;
      expect(tag, isA<MediaItem>());
      final item = tag as MediaItem;
      expect(item.id, 'baidu_42');
      expect(item.title, '01');
      expect(item.album, '百度网盘');
      expect(item.extras, isNull, reason: 'extras 空 → isCurrentSource 恒 false，与书架/进度体系解耦');
    });

    test('200 全量响应(from=0)：offset=0，字节原样交付', () async {
      await seedFreshToken();
      final body = List<int>.generate(1000, (i) => i & 0xFF);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        expect(request.headers['User-Agent'], 'pan.baidu.com');
        expect(request.headers.containsKey('Range'), isFalse);
        return http.StreamedResponse(
          http.ByteStream.fromBytes(body),
          200,
          contentLength: body.length,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(0, null);
      expect(res.offset, 0);
      expect(res.contentLength, 1000);
      expect(res.sourceLength, 1000);
      final got = <int>[];
      await for (final c in res.stream) {
        got.addAll(c);
      }
      expect(got, body);
    });

    test('206 带标准 Content-Range：offset/contentLength 与区间一致', () async {
      await seedFreshToken();
      final body = List<int>.generate(900, (i) => (i + 100) & 0xFF);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        expect(request.headers['Range'], 'bytes=100-');
        return http.StreamedResponse(
          http.ByteStream.fromBytes(body),
          206,
          headers: {'content-range': 'bytes 100-999/1000'},
          contentLength: 900,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(100, null);
      expect(res.offset, 100);
      expect(res.contentLength, 900);
      expect(res.sourceLength, 1000);
    });

    test('206 缺 Content-Range：拒绝拼接（宁失败不瞎拼）', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(http.ByteStream.fromBytes(List.filled(10, 0)), 206, contentLength: 10);
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      expect(() => source.request(100, null), throwsA(isA<BaiduApiError>()));
    });

    test('200 忽略 Range(from=100)：先跳过 100 字节再交付，offset=100', () async {
      await seedFreshToken();
      final full = List<int>.generate(1000, (i) => i & 0xFF);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        expect(request.headers['Range'], 'bytes=100-');
        return http.StreamedResponse(
          http.ByteStream.fromBytes(full),
          200,
          contentLength: full.length,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(100, null);
      expect(res.offset, 100);
      expect(res.contentLength, 900);
      final got = <int>[];
      await for (final c in res.stream) {
        got.addAll(c);
      }
      expect(got, full.sublist(100), reason: '交付的必须是第 100 字节起的数据，不能错位');
    });

    test('200 忽略 Range 且跳过头会拖整文件(>8MB)：明确失败', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(http.ByteStream.fromBytes(const []), 200, contentLength: 10 * 1024 * 1024);
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10 * 1024 * 1024);
      expect(() => source.request(9 * 1024 * 1024, null), throwsA(isA<BaiduApiError>()));
    });

    test('200 长度与目录登记不符：拒绝（防串版本）', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(http.ByteStream.fromBytes(List.filled(500, 0)), 200, contentLength: 500);
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      expect(() => source.request(0, null), throwsA(isA<BaiduApiError>()));
    });

    test('403 直链失效：丢弃缓存重解析一次后成功', () async {
      await seedFreshToken();
      var resolveCalls = 0;
      BaiduPanApi.httpGetJson = (url) async {
        resolveCalls++;
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 1, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1'},
          ],
        };
      };
      var hits = 0;
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        hits++;
        if (hits == 1) {
          return http.StreamedResponse(http.ByteStream.fromBytes(const []), 403);
        }
        return http.StreamedResponse(
          http.ByteStream.fromBytes(List<int>.generate(900, (i) => i)),
          206,
          headers: {'content-range': 'bytes 100-999/1000'},
          contentLength: 900,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(100, null);
      expect(res.offset, 100);
      expect(hits, 2);
      expect(resolveCalls, 2, reason: '403 后要重新解析 dlink');
    });

    test('AVPlayer 探测 Range bytes=0-1(end=2)：透传 Range/Accept-Encoding，且 200 兜底只返回 2 字节', () async {
      await seedFreshToken();
      final body = List<int>.generate(1000, (i) => i & 0xFF);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        expect(request.headers['User-Agent'], 'pan.baidu.com');
        expect(request.headers['Accept-Encoding'], 'identity');
        expect(request.headers['Range'], 'bytes=0-1');
        expect(request.url.queryParameters['access_token'], 'at.live');
        // 模拟服务器忽略 Range 回了 200 全量。
        return http.StreamedResponse(
          http.ByteStream.fromBytes(body),
          200,
          contentLength: body.length,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(0, 2);
      expect(res.offset, 0);
      expect(res.contentLength, 2);
      expect(res.sourceLength, 1000);
      final got = <int>[];
      await for (final c in res.stream) {
        got.addAll(c);
      }
      expect(got, [0, 1]);
    });

    test('流中途出错时 controller 会正常关闭（避免 just_audio 代理永久挂起）', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        final sc = StreamController<List<int>>();
        scheduleMicrotask(() {
          sc.add([1, 2, 3]);
          sc.addError(StateError('boom'));
        });
        return http.StreamedResponse(http.ByteStream(sc.stream), 200, contentLength: 10);
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10);
      final res = await source.request(0, null);
      final seenErrors = <Object>[];
      final done = Completer<void>();
      res.stream.listen(
        (_) {},
        onError: seenErrors.add,
        onDone: done.complete,
      );
      await done.future.timeout(const Duration(seconds: 2));
      expect(seenErrors, hasLength(1));
    });

    test('真实 HTTP 302 跳转：保持 User-Agent 与 Range 头', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        HttpOverrides.global = prevOverrides;
        await server.close(force: true);
      });
      String? cdnUa;
      String? cdnRange;
      final body = List<int>.generate(100, (i) => i);
      server.listen((req) async {
        if (req.uri.path == '/dlink') {
          expect(req.uri.queryParameters['access_token'], 'at.live');
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set('location', 'http://127.0.0.1:${server.port}/cdn/audio.mp3');
          await req.response.close();
          return;
        }
        cdnUa = req.headers.value('user-agent');
        cdnRange = req.headers.value('range');
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes 0-1/100');
        req.response.contentLength = 2;
        req.response.add(body.sublist(0, 2));
        await req.response.close();
      });

      await seedFreshToken();
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
            'errno': 0,
            'list': [
              {'fs_id': 1, 'dlink': 'http://127.0.0.1:${server.port}/dlink?sig=1'},
            ],
          };
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 100);
      final res = await source.request(0, 2);
      final got = <int>[];
      await for (final c in res.stream) {
        got.addAll(c);
      }
      expect(got, [0, 1]);
      expect(cdnUa, 'pan.baidu.com');
      expect(cdnRange, 'bytes=0-1');
    });

    test('206 服务器窗口大于请求区间：只交付请求字节，声明长度按请求算', () async {
      await seedFreshToken();
      final body = List<int>.generate(4096, (i) => i & 0xFF);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        expect(request.headers['Range'], 'bytes=0-1023');
        return http.StreamedResponse(
          http.ByteStream.fromBytes(body),
          206,
          headers: {'content-range': 'bytes 0-4095/10000'},
          contentLength: 4096,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 10000);
      final res = await source.request(0, 1024);
      expect(res.offset, 0);
      expect(res.contentLength, 1024, reason: '播放器只请求了 1024 字节，不能按服务器窗口声明');
      expect(res.sourceLength, 10000);
      final got = <int>[];
      await for (final c in res.stream) {
        got.addAll(c);
      }
      expect(got, body.sublist(0, 1024), reason: '多给的窗口不能越界交付');
    });

    test('206 Content-Length 与 Content-Range 不一致：拒绝（防代理截断/压缩）', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          http.ByteStream.fromBytes(List<int>.generate(900, (i) => i)),
          206,
          headers: {'content-range': 'bytes 100-999/1000'},
          contentLength: 600,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      expect(() => source.request(100, null), throwsA(isA<BaiduApiError>()));
    });

    test('206 终点越界（Content-Range 超过文件总长）：拒绝', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          http.ByteStream.fromBytes(List<int>.generate(100, (i) => i)),
          206,
          headers: {'content-range': 'bytes 900-1099/1000'},
          contentLength: 200,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      expect(() => source.request(900, null), throwsA(isA<BaiduApiError>()));
    });

    test('206 短读（声明 900 只给 300）：流以 error 结束，不当正常 EOF', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          http.ByteStream.fromBytes(List<int>.generate(300, (i) => i)),
          206,
          headers: {'content-range': 'bytes 100-999/1000'},
          contentLength: 900,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(100, null);
      final errors = <Object>[];
      final done = Completer<void>();
      res.stream.listen((_) {}, onError: errors.add, onDone: done.complete);
      await done.future.timeout(const Duration(seconds: 2));
      expect(errors, hasLength(1));
      expect(errors.single, isA<BaiduApiError>());
      expect('${errors.single}', contains('短读'));
    });

    test('200 短读（声明 1000 只给 10）：流以 error 结束', () async {
      await seedFreshToken();
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        return http.StreamedResponse(
          http.ByteStream.fromBytes(List<int>.generate(10, (i) => i)),
          200,
          contentLength: 1000,
        );
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(0, null);
      final errors = <Object>[];
      final done = Completer<void>();
      res.stream.listen((_) {}, onError: errors.add, onDone: done.complete);
      await done.future.timeout(const Duration(seconds: 2));
      expect(errors.whereType<BaiduApiError>(), isNotEmpty);
    });

    test('响应体空闲超时：半断开连接报错并关闭（不是永久缓冲）', () async {
      await seedFreshToken();
      final prev = BaiduStreamAudioSource.idleTimeoutForTesting;
      BaiduStreamAudioSource.idleTimeoutForTesting = const Duration(milliseconds: 150);
      addTearDown(() => BaiduStreamAudioSource.idleTimeoutForTesting = prev);
      BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
        final sc = StreamController<List<int>>();
        scheduleMicrotask(() => sc.add([1, 2, 3]));
        // 之后再无数据、也不关闭：模拟网络半断开。
        return http.StreamedResponse(http.ByteStream(sc.stream), 200, contentLength: 1000);
      });
      final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 1000);
      final res = await source.request(0, null);
      final errors = <Object>[];
      final done = Completer<void>();
      res.stream.listen((_) {}, onError: errors.add, onDone: done.complete);
      await done.future.timeout(const Duration(seconds: 3));
      expect(errors.whereType<BaiduApiError>(), isNotEmpty);
      expect('${errors.first}', contains('空闲超时'));
    });
  });

  group('BaiduStore 持久化与会话', () {
    test('卸载重装：本地偏好为空但 Keychain 仍留令牌 → 首启清掉（不再自动登录）', () async {
      // iOS 删 App 不会清 Keychain：模拟「重装后偏好全空、钥匙串还在」。
      await SecureStore.write(SecureStore.baiduRefreshToken, 'rt.old');
      await SecureStore.write(SecureStore.baiduAccessToken, 'at.old');
      BaiduStore.resetForTesting();
      expect(SPUtils.prefs!.getKeys(), isEmpty, reason: '全新安装的本地偏好必须是空的');
      await BaiduStore.clearStaleTokensOnFreshInstall();
      expect(SecureStore.read(SecureStore.baiduRefreshToken), isNull);
      expect(SecureStore.read(SecureStore.baiduAccessToken), isNull);
      expect(BaiduStore.isAuthorized, isFalse);
    });

    test('升级安装：本地偏好非空 → 不清令牌（老用户保持登录）', () async {
      await SecureStore.write(SecureStore.baiduRefreshToken, 'rt.keep');
      await SecureStore.write(SecureStore.baiduAccessToken, 'at.keep');
      await SPUtils.prefs!.setString('webdav_config', '{}');
      BaiduStore.resetForTesting();
      await BaiduStore.clearStaleTokensOnFreshInstall();
      expect(SecureStore.read(SecureStore.baiduRefreshToken), 'rt.keep');
      expect(BaiduStore.isAuthorized, isTrue);
    });
    test('重启后令牌能预载回来：预载列表缺 key = 每次重启强制重授权（P0 回归）', () async {
      await seedFreshToken();
      expect(BaiduStore.isAuthorized, isTrue);
      // 模拟进程重启：内存缓存清空、静态会话复位，安全存储持久层仍在。
      SecureStore.resetCacheForTesting();
      BaiduStore.resetForTesting();
      await SecureStore.init();
      expect(BaiduStore.isAuthorized, isTrue, reason: 'init 预载必须覆盖百度令牌 key');
      final token = await BaiduStore.validAccessToken();
      expect(token, 'at.live');
    });

    test('并发续期单飞：过期瞬间两个调用者只发一次 refresh', () async {
      await BaiduStore.saveTokens(
        const BaiduTokens(accessToken: 'at.old', refreshToken: 'rt.old', expiresInSeconds: 3600, scope: 'basic,netdisk'),
        issuedAt: DateTime.now().subtract(const Duration(days: 2)),
      );
      var refreshCalls = 0;
      BaiduOAuth.injectHttpForTesting((url) async {
        refreshCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        return <String, dynamic>{'access_token': 'at.new', 'expires_in': 30 * 24 * 3600};
      });
      final results = await Future.wait([BaiduStore.validAccessToken(), BaiduStore.validAccessToken()]);
      expect(refreshCalls, 1, reason: '单飞：共享同一次 refresh');
      expect(results, ['at.new', 'at.new']);
    });

    test('refresh_token 被吊销(invalid_grant)：清账返回 null（走重新授权）', () async {
      await BaiduStore.saveTokens(
        const BaiduTokens(accessToken: 'at.old', refreshToken: 'rt.old', expiresInSeconds: 3600, scope: 'basic,netdisk'),
        issuedAt: DateTime.now().subtract(const Duration(days: 2)),
      );
      BaiduOAuth.injectHttpForTesting((url) async {
        throw BaiduHttpError('HTTP 400 openapi.baidu.com/oauth/2.0/token',
            body: <String, dynamic>{'error': 'invalid_grant'});
      });
      expect(await BaiduStore.validAccessToken(), isNull);
      expect(SecureStore.read(SecureStore.baiduRefreshToken), isNull, reason: '吊销后凭据要清干净');
      expect(BaiduStore.isAuthorized, isFalse);
    });

    test('续期遇到网络错误：向上抛，不误报成需要重新授权', () async {
      await BaiduStore.saveTokens(
        const BaiduTokens(accessToken: 'at.old', refreshToken: 'rt.old', expiresInSeconds: 3600, scope: 'basic,netdisk'),
        issuedAt: DateTime.now().subtract(const Duration(days: 2)),
      );
      BaiduOAuth.injectHttpForTesting((url) async {
        throw BaiduHttpError('GET openapi.baidu.com/oauth/2.0/token failed');
      });
      await expectLater(BaiduStore.validAccessToken(), throwsA(isA<BaiduHttpError>()));
      expect(SecureStore.read(SecureStore.baiduRefreshToken), 'rt.old', reason: '网络抖动不清凭据');
    });

    test('saveTokens 返回 refresh_token 是否真正写进安全存储（写失败不谎报成功）', () async {
      expect(
        await BaiduStore.saveTokens(
          const BaiduTokens(accessToken: 'at.ok', refreshToken: 'rt.ok', expiresInSeconds: 3600, scope: 'basic,netdisk'),
          issuedAt: DateTime.now(),
        ),
        isTrue,
      );
      // 模拟钥匙串写入失败：只让 refresh 键写失败，access 仍能写（本次运行可用）。
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureChannel, (call) async {
        final args = call.arguments as Map;
        if (call.method == 'write' && args['key'] == SecureStore.baiduRefreshToken) {
          throw PlatformException(code: 'keychain_unavailable');
        }
        return secureHandler(call);
      });
      try {
        final persisted = await BaiduStore.saveTokens(
          const BaiduTokens(accessToken: 'at.new', refreshToken: 'rt.new', expiresInSeconds: 3600, scope: 'basic,netdisk'),
          issuedAt: DateTime.now(),
        );
        expect(persisted, isFalse);
        expect(SecureStore.read(SecureStore.baiduAccessToken), 'at.new', reason: '内存/本次会话仍可用');
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(secureChannel, secureHandler);
      }
    });
  });
}
