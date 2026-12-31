import 'package:echoread/business/baidu/baidu_login_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// 百度授权页纯逻辑回归：授权码粘贴归一化、WebView 错误脱敏映射。
void main() {
  group('BaiduLoginPage.normalizeCode', () {
    test('纯授权码原样保留，去掉首尾与中间空白', () {
      expect(BaiduLoginPage.normalizeCode('ab12_CD34-ef56'), 'ab12_CD34-ef56');
      expect(BaiduLoginPage.normalizeCode('  ab12cd34\n  ef56  '), 'ab12cd34ef56');
    });

    test('整段回调 URL 或 code= 片段能取出纯 code', () {
      const code = 'a1b2c3d4e5f6g7h8';
      expect(
        BaiduLoginPage.normalizeCode('http://openapi.baidu.com/oauth/2.0/login_success?code=$code&state=1'),
        code,
      );
      expect(BaiduLoginPage.normalizeCode('code=$code&state=abc'), code);
      expect(BaiduLoginPage.normalizeCode('授权码：code=$code'), code);
    });

    test('「您的授权码：xxxx」整句复制只取授权码本体，不带中文说明', () {
      const code = 'a1b2c3d4e5f6g7h8i9j0';
      expect(BaiduLoginPage.normalizeCode('您的授权码是：$code，请尽快使用'), code);
      expect(BaiduLoginPage.normalizeCode('请在百度网盘页面复制授权码 $code'), code);
    });

    test('空输入返回空串', () {
      expect(BaiduLoginPage.normalizeCode('   '), '');
    });
  });

  group('BaiduLoginPage.mapLoadError', () {
    test('网络类错误映射为离线提示，且绝不回显原始 URL/query', () {
      final mapped = BaiduLoginPage.mapLoadError(
        'net::ERR_INTERNET_DISCONNECTED (https://openapi.baidu.com/oauth/2.0/authorize?client_id=secret&state=xyz)',
      );
      expect(mapped.key, 'webdav.baidu_auth_load_offline');
      expect(mapped.offline, isTrue);
      expect(mapped.key, isNot(contains('client_id')));
      expect(mapped.key, isNot(contains('state')));
    });

    test('连接超时/DNS 失败归为离线提示', () {
      expect(BaiduLoginPage.mapLoadError('net::ERR_CONNECTION_TIMED_OUT').offline, isTrue);
      expect(BaiduLoginPage.mapLoadError('net::ERR_NAME_NOT_RESOLVED').offline, isTrue);
    });

    test('非网络类错误映射为通用加载失败提示', () {
      final mapped = BaiduLoginPage.mapLoadError('net::ERR_CERT_AUTHORITY_INVALID');
      expect(mapped.key, 'webdav.baidu_auth_load_fail');
      expect(mapped.offline, isFalse);
    });
  });
}
