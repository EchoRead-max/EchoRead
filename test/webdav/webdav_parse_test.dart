import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 207 Multi-Status 解析：href 路径统一成「相对配置根路径」。
///
/// 真机抓到的关键 bug：网关（CloudDrive2）在 href 里回带根路径前缀
/// （根路径 /dav 时，子项 href 是 /dav/书名），不去掉的话下一次请求会拼成
/// /dav/dav/书名，每个子目录全部 404。
void main() {
  String multistatus(List<(String href, {bool dir})> items) {
    final buffer = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?>')
      ..write('<D:multistatus xmlns:D="DAV:">');
    for (final (href, :dir) in items) {
      buffer
        ..write('<D:response><D:href>$href</D:href><D:propstat><D:prop>')
        ..write(dir ? '<D:resourcetype><D:collection/></D:resourcetype>' : '<D:resourcetype/><D:getcontentlength>123</D:getcontentlength>')
        ..write('</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>');
    }
    buffer.write('</D:multistatus>');
    return buffer.toString();
  }

  test('根目录(/dav)返回带前缀的 href：剥掉根路径前缀', () {
    final entries = WebDavApi.parseMultiStatus(multistatus([
      ('/dav/', dir: true),
      ('/dav/602%E6%9D%80%E4%BA%BA%E5%85%AC%E5%AF%93/', dir: true),
      ('/dav/%E4%B8%89%E4%BD%93/', dir: true),
    ]), requestPath: '/dav', rootPath: '/dav');
    expect(entries.map((e) => e.hrefPath), unorderedEquals(['/602杀人公寓', '/三体']));
  });

  test('子目录(/dav/书名)的文件同样剥前缀，保留子目录层级', () {
    final entries = WebDavApi.parseMultiStatus(multistatus([
      ('/dav/%E4%B8%89%E4%BD%93/', dir: true),
      ('/dav/%E4%B8%89%E4%BD%93/CD1%2F01.mp3', dir: false),
      ('/dav/%E4%B8%89%E4%BD%93/CD1%2F02.mp3', dir: false),
    ]), requestPath: '/dav/三体', rootPath: '/dav');
    expect(entries.map((e) => e.hrefPath), ['/三体/CD1/01.mp3', '/三体/CD1/02.mp3']);
    expect(entries.every((e) => e.isCollection == false), isTrue);
  });

  test('根路径就是 /（没有前缀可剥）时 href 保持不变', () {
    final entries = WebDavApi.parseMultiStatus(multistatus([
      ('/', dir: true),
      ('/%E4%B8%89%E4%BD%93/', dir: true),
    ]), requestPath: '/');
    expect(entries.map((e) => e.hrefPath), ['/三体']);
  });

  test('不带前缀的服务器（href 本来就相对根路径）不受影响', () {
    final entries = WebDavApi.parseMultiStatus(multistatus([
      ('/dav/', dir: true),
      ('/%E4%B8%89%E4%BD%93/', dir: true),
    ]), requestPath: '/dav', rootPath: '/dav');
    // 子项不以 /dav/ 开头：不做任何剥离
    expect(entries.map((e) => e.hrefPath), ['/三体']);
  });

  test('percent 编码的子目录名正常解码，路径仍正确剥离', () {
    final entries = WebDavApi.parseMultiStatus(multistatus([
      ('/dav/%E7%BA%A2%E6%A5%BC%E6%A2%A6/', dir: true),
      ('/dav/%E7%BA%A2%E6%A5%BC%E6%A2%A6/%E4%B8%8A%E5%86%8C/', dir: true),
      ('/dav/%E7%BA%A2%E6%A5%BC%E6%A2%A6/%E4%B8%8A%E5%86%8C/001.mp3', dir: false),
    ]), requestPath: '/dav/红楼梦', rootPath: '/dav');
    expect(entries.map((e) => e.hrefPath), ['/红楼梦/上册', '/红楼梦/上册/001.mp3']);
  });

  test('配置的根路径带百分号编码时解码一次，不会双重编码', () {
    // 粘贴 https://example.com/dav%20folder 这类地址时，内部要存解码后的形态，
    // 不然 uriFor 再编码一次就成了 %2520。
    expect(WebDavHref.normalize('/dav%20folder'), '/dav folder');
    expect(WebDavHref.normalize('/dav/%E7%BA%A2%E6%A5%BC%E6%A2%A6'), '/dav/红楼梦');
    expect(WebDavHref.normalize('/a 100% 纯'), '/a 100% 纯', reason: '不是合法转义的 % 原样保留');
  });

  test('getetag 解析到条目上（续传/缓存校验用）', () {
    const body = '<?xml version="1.0" encoding="utf-8"?>'
        '<D:multistatus xmlns:D="DAV:">'
        '<D:response><D:href>/dav/%E4%B8%89%E4%BD%93/</D:href>'
        '<D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>'
        '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
        '<D:response><D:href>/dav/%E4%B8%89%E4%BD%93/01.mp3</D:href>'
        '<D:propstat><D:prop><D:resourcetype/><D:getcontentlength>123</D:getcontentlength>'
        '<D:getetag>"abc123"</D:getetag></D:prop>'
        '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
        '</D:multistatus>';
    final entries = WebDavApi.parseMultiStatus(body, requestPath: '/dav/三体', rootPath: '/dav');
    expect(entries, hasLength(1));
    expect(entries.single.etag, '"abc123"');
    expect(entries.single.contentLength, 123);
  });

  test('目录缓存按服务器隔离：同一路径在两台服务器（或换账号）下互不串', () {
    WebDavConfig conf(String host, String user) => WebDavConfig(
          scheme: WebDavConfig.schemeHttps,
          host: host,
          port: 8443,
          rootPath: '/dav',
          username: user,
          password: '',
          rememberPassword: true,
        );
    final serverA = WebDavApi(conf('a.example.com', 'user'));
    final serverB = WebDavApi(conf('b.example.com', 'user'));
    final serverA2 = WebDavApi(conf('a.example.com', 'other'));
    const path = '/Books/三体';
    final entries = [WebDavEntry(hrefPath: '/Books/三体/01.mp3', name: '01.mp3', isCollection: false)];

    WebDavDirCache.put(serverA, path, entries);
    expect(WebDavDirCache.get(serverA, path), hasLength(1));
    expect(WebDavDirCache.get(serverB, path), isNull, reason: '别的服务器不能读到这份目录');
    expect(WebDavDirCache.get(serverA2, path), isNull, reason: '换账号也不能读到');
    expect(WebDavDirCache.get(serverA, '/Books'), isNull, reason: '不同路径不受影响');

    WebDavDirCache.invalidate(serverA, path);
    expect(WebDavDirCache.get(serverA, path), isNull);
  });

  test('207 里资源级 404 的条目跳过，不混进目录列表', () {
    const body = '<?xml version="1.0" encoding="utf-8"?>'
        '<D:multistatus xmlns:D="DAV:">'
        '<D:response><D:href>/missing.mp3</D:href>'
        '<D:status>HTTP/1.1 404 Not Found</D:status></D:response>'
        '<D:response><D:href>/ok.mp3</D:href><D:propstat><D:prop>'
        '<D:resourcetype/><D:getcontentlength>10</D:getcontentlength>'
        '</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>'
        '</D:multistatus>';
    final entries = WebDavApi.parseMultiStatus(body, requestPath: '/');
    expect(entries.map((e) => e.hrefPath), ['/ok.mp3']);
  });

  test('propstat 混合状态：只读 200 那组属性', () {
    const body = '<?xml version="1.0" encoding="utf-8"?>'
        '<D:multistatus xmlns:D="DAV:">'
        '<D:response><D:href>/a.mp3</D:href>'
        '<D:propstat><D:prop><D:getetag>"old"</D:getetag></D:prop>'
        '<D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>'
        '<D:propstat><D:prop><D:resourcetype/><D:getcontentlength>42</D:getcontentlength>'
        '<D:getetag>"ok"</D:getetag></D:prop>'
        '<D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
        '</D:response></D:multistatus>';
    final entries = WebDavApi.parseMultiStatus(body, requestPath: '/');
    expect(entries, hasLength(1));
    expect(entries.single.contentLength, 42);
    expect(entries.single.etag, '"ok"');
  });

  test('所有 propstat 都失败：整个条目不可信，跳过', () {
    const body = '<?xml version="1.0" encoding="utf-8"?>'
        '<D:multistatus xmlns:D="DAV:">'
        '<D:response><D:href>/a.mp3</D:href>'
        '<D:propstat><D:prop><D:getcontentlength>9</D:getcontentlength></D:prop>'
        '<D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat>'
        '</D:response></D:multistatus>';
    expect(WebDavApi.parseMultiStatus(body, requestPath: '/'), isEmpty);
  });

  test('服务器返回坏 XML：抛可展示的解析错误，不让调用方拿到半份目录', () {
    expect(
      () => WebDavApi.parseMultiStatus('<html>not a dav response', requestPath: '/'),
      throwsA(isA<WebDavException>()),
    );
  });
}
