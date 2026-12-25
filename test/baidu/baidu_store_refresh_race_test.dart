import 'dart:async';

import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 百度令牌层竞态：退出登录必须能压过在途自动续期。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    SecureStore.resetCacheForTesting();
    BaiduStore.resetForTesting();
    BaiduOAuth.injectHttpForTesting(null);
  });

  tearDown(() {
    BaiduOAuth.injectHttpForTesting(null);
  });

  Future<void> saveExpired() => BaiduStore.saveTokens(
        const BaiduTokens(
          accessToken: 'at.old',
          refreshToken: 'rt.old',
          expiresInSeconds: 60,
          scope: 'basic,netdisk',
        ),
        issuedAt: DateTime.now().subtract(const Duration(hours: 2)),
      );

  test('续期请求在途时退出登录：晚到的令牌不能把用户重新登回去', () async {
    await saveExpired();

    final gate = Completer<void>();
    BaiduOAuth.injectHttpForTesting((url) async {
      await gate.future;
      return <String, dynamic>{
        'access_token': 'at.fresh',
        'refresh_token': 'rt.fresh',
        'expires_in': 30 * 24 * 3600,
        'scope': 'basic,netdisk',
      };
    });

    final flight = BaiduStore.validAccessToken();
    await Future<void>.delayed(Duration.zero);
    await BaiduStore.clear();
    gate.complete();

    expect(await flight, isNull, reason: '登出后这次续期结果必须作废');
    expect(BaiduStore.loadTokens(), isNull);
    expect(BaiduStore.isAuthorized, isFalse);
    expect(SecureStore.read(SecureStore.baiduAccessToken), isNull);
    expect(SecureStore.read(SecureStore.baiduRefreshToken), isNull);
  });

  test('续期响应不带新 refresh_token：旧引用仍留在内存里，不丢授权', () async {
    await saveExpired();

    BaiduOAuth.injectHttpForTesting((url) async => <String, dynamic>{
          'access_token': 'at.fresh',
          'expires_in': 3600,
          'scope': 'basic,netdisk',
        });

    expect(await BaiduStore.validAccessToken(), 'at.fresh');
    expect(await BaiduStore.refreshToken(), 'rt.old', reason: '没有新 refresh_token 时要沿用旧的');
    expect(BaiduStore.isAuthorized, isTrue, reason: '不能因为续期没带 refresh_token 就当成掉登录');
  });

  test('授权失效显式信号：消费一次即清，重新授权/登出也会清零', () async {
    expect(BaiduStore.consumeAuthRequired(), isFalse);
    BaiduStore.noteAuthRequired();
    expect(BaiduStore.consumeAuthRequired(), isTrue);
    expect(BaiduStore.consumeAuthRequired(), isFalse);

    BaiduStore.noteAuthRequired();
    await BaiduStore.clear();
    expect(BaiduStore.consumeAuthRequired(), isFalse);

    BaiduStore.noteAuthRequired();
    await saveExpired();
    expect(BaiduStore.consumeAuthRequired(), isFalse);
  });
}
