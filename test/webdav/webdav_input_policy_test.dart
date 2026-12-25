import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 服务器配置输入校验、路径规范化、重定向安全策略。
void main() {
  WebDavConfigDraft draft({
    String scheme = WebDavConfig.schemeHttps,
    String host = 'example.com',
    String port = '',
    String rootPath = '/dav',
    String username = 'u',
    String password = 'p',
    bool rememberPassword = true,
  }) {
    return WebDavConfig.fromInput(
      scheme: scheme,
      host: host,
      port: port,
      rootPath: rootPath,
      username: username,
      password: password,
      rememberPassword: rememberPassword,
    );
  }

  group('服务器地址/端口校验', () {
    test('主机为空给 host_required', () {
      expect(draft(host: '   ').errorKey, 'webdav.host_required');
    });

    test('主机带协议/路径/空白/端口都拒绝，不猜用户想连哪里', () {
      for (final host in [
        'https://example.com',
        'example.com/dav',
        'example.com:8443',
        'exa mple.com',
        'example..com',
        '.example.com',
      ]) {
        expect(draft(host: host).errorKey, 'webdav.host_invalid', reason: host);
      }
    });

    test('IPv6 字面量支持带方括号和不带方括号', () {
      final bracketed = draft(host: '[::1]', port: '8443');
      expect(bracketed.config?.host, '::1');
      expect(bracketed.config?.port, 8443);
      expect(draft(host: '2001:db8::1').config?.host, '2001:db8::1');
      expect(draft(host: 'gggg::1').errorKey, 'webdav.host_invalid');
    });

    test('端口留空 = 默认端口；显式非法值一律报错，不静默变成默认端口', () {
      expect(draft(port: '').config?.port, 0);
      expect(draft(port: '  ').config?.port, 0);
      expect(draft(port: '443').config?.port, 443);
      expect(draft(port: '65535').config?.port, 65535);
      for (final bad in ['abc', '0', '-1', '65536', '1.5', '+80']) {
        final result = draft(port: bad);
        expect(result.config, isNull, reason: bad);
        expect(result.errorKey, 'webdav.port_invalid', reason: bad);
      }
    });

    test('根路径规范化；问号/井号拒绝', () {
      expect(draft(rootPath: '').config?.rootPath, '');
      expect(draft(rootPath: '/dav/').config?.rootPath, '/dav');
      expect(
        draft(rootPath: '/dav/../private').config?.rootPath,
        '/dav/private',
      );
      expect(draft(rootPath: '/dav?a=b').errorKey, 'webdav.root_path_invalid');
      expect(draft(rootPath: '/dav#x').errorKey, 'webdav.root_path_invalid');
    });
  });

  group('href 规范化：不允许越出根路径', () {
    test('点段（含百分号编码）直接丢弃', () {
      expect(WebDavHref.normalize('/dav/%2e%2e/private'), '/dav/private');
      expect(WebDavHref.normalize('/dav/a/../b'), '/dav/a/b');
      expect(WebDavHref.normalize('/dav/./a'), '/dav/a');
      expect(WebDavHref.normalize('https://host/dav/%2e%2e'), '/dav');
    });

    test('编码斜杠拆成多段后仍逐段校验', () {
      expect(WebDavHref.normalize('/dav/a%2F..%2Fb'), '/dav/a/b');
      expect(WebDavHref.normalize('/dav/a%2Fb'), '/dav/a/b');
    });

    test('NUL 段不进入路径', () {
      expect(WebDavHref.normalize('/dav/a%00b'), '/dav');
    });
  });

  group('重定向安全', () {
    Uri u(String value) => Uri.parse(value);

    test('HTTPS 不允许降级到 HTTP', () {
      expect(
        () => WebDavApi.ensureSafeRedirect(u('https://h/a'), u('http://h/b')),
        throwsA(isA<WebDavException>()),
      );
    });

    test('HTTPS→HTTPS、HTTP→HTTP 正常放行', () {
      // returnsNormally 是真断言：校验逻辑被改坏成全拒绝时这里会红。
      expect(() => WebDavApi.ensureSafeRedirect(u('https://h/a'), u('https://h/b')), returnsNormally);
      expect(() => WebDavApi.ensureSafeRedirect(u('http://h/a'), u('http://h/b')), returnsNormally);
    });

    test('非 http(s) 协议、带 user:pass@ 的目标拒绝', () {
      expect(
        () => WebDavApi.ensureSafeRedirect(u('https://h/a'), u('ftp://h/b')),
        throwsA(isA<WebDavException>()),
      );
      expect(
        () => WebDavApi.ensureSafeRedirect(u('http://h/a'), u('http://u:p@h/b')),
        throwsA(isA<WebDavException>()),
      );
    });
  });
}
