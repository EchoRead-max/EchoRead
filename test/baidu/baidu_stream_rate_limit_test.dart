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

/// 百度流源 CDN 429 原地退避与二次 403 清理共享缓存回归。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final storage = <String, String>{};
  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final sleeps = <Duration>[];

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

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    storage.clear();
    sleeps.clear();
    SecureStore.resetCacheForTesting();
    BaiduStore.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, secureHandler);
    await BaiduStore.saveTokens(
      const BaiduTokens(
        accessToken: 'at.live',
        refreshToken: 'rt.live',
        expiresInSeconds: 30 * 24 * 3600,
        scope: 'basic,netdisk',
      ),
      issuedAt: DateTime.now(),
    );
    BaiduStreamAudioSource.rateLimitSleep = (d) async {
      sleeps.add(d);
    };
  });

  tearDown(() {
    BaiduStreamAudioSource.clientFactory = http.Client.new;
    BaiduStreamAudioSource.rateLimitSleep = (d) async {
      await Future<void>.delayed(d);
    };
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
    BaiduStore.resetForTesting();
    SecureStore.resetCacheForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
  });

  test('CDN 429：按 Retry-After 原地退避，不清 dlink 也不重打 filemetas', () async {
    var apiCalls = 0;
    BaiduPanApi.httpGetJson = (url) async {
      apiCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': [
          <String, dynamic>{'fs_id': 1, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1'},
        ],
      };
    };
    final body = List<int>.generate(100, (i) => i);
    var hits = 0;
    BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
      hits++;
      if (hits <= 2) {
        return http.StreamedResponse(
          const Stream<List<int>>.empty(),
          429,
          headers: const <String, String>{'retry-after': '2'},
          contentLength: 0,
        );
      }
      return http.StreamedResponse(
        http.ByteStream.fromBytes(body),
        206,
        headers: const <String, String>{'content-range': 'bytes 0-99/100'},
        contentLength: 100,
      );
    });

    final source = BaiduStreamAudioSource(fsId: 1, path: '/b/01.mp3', name: '01.mp3', size: 100);
    final res = await source.request(0, 100);
    final got = <int>[];
    await for (final c in res.stream) {
      got.addAll(c);
    }
    expect(got, body);
    expect(hits, 3);
    expect(apiCalls, 1, reason: '429 是节点限频不是直链失效，绝不能重打 filemetas');
    expect(sleeps, const <Duration>[Duration(seconds: 2), Duration(seconds: 2)], reason: '尊重 Retry-After 头');
  });

  test('CDN 429 连续超预算：抛 BaiduApiError 且不在流层热循环', () async {
    var apiCalls = 0;
    BaiduPanApi.httpGetJson = (url) async {
      apiCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': [
          <String, dynamic>{'fs_id': 2, 'dlink': 'https://d.pcs.baidu.com/file/a?sig=1'},
        ],
      };
    };
    var hits = 0;
    BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
      hits++;
      return http.StreamedResponse(const Stream<List<int>>.empty(), 429, contentLength: 0);
    });

    final source = BaiduStreamAudioSource(fsId: 2, path: '/b/02.mp3', name: '02.mp3', size: 100);
    await expectLater(source.request(0, null), throwsA(isA<BaiduApiError>()));
    expect(hits, 4, reason: '首发 1 次 + 原地退避 3 次 = 4 次后交还上层恢复');
    expect(apiCalls, 1);
    expect(sleeps, hasLength(3));
    expect(sleeps[0] < sleeps[2], isTrue, reason: '无 Retry-After 时按指数递增退避');
  });

  test('第二次仍 403/410：把第二次的坏直链也清出共享缓存，不留给后续重试', () async {
    var apiCalls = 0;
    BaiduPanApi.httpGetJson = (url) async {
      apiCalls++;
      return <String, dynamic>{
        'errno': 0,
        'list': [
          <String, dynamic>{'fs_id': 3, 'dlink': 'https://d.pcs.baidu.com/file/b?sig=$apiCalls'},
        ],
      };
    };
    var hits = 0;
    BaiduStreamAudioSource.clientFactory = () => MockClient.streaming((request, bodyStream) async {
      hits++;
      return http.StreamedResponse(const Stream<List<int>>.empty(), 403, contentLength: 0);
    });

    final cache = BaiduDlinkCache();
    final source = BaiduStreamAudioSource(
      fsId: 3,
      path: '/b/03.mp3',
      name: '03.mp3',
      size: 100,
      dlinkCache: cache,
    );
    await expectLater(source.request(0, null), throwsA(isA<BaiduApiError>()));
    expect(hits, 2);
    expect(apiCalls, 2);
    expect(cache.peekFresh(3), isNull, reason: '第二次失败的直链也不得残留在共享缓存里');
  });
}
