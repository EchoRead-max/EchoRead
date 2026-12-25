import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 目录会话缓存的驱逐顺序：必须是访问序（LRU）。
///
/// 书架一轮扫描会把几百本灌进缓存；如果按插入序驱逐，正在听/常听的书会被
/// 挤出去，每次换书都冷启动重新 PROPFIND（CD2 网关一次 1-2 秒，最伤换书）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  WebDavConfig config() => WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: 'example.com',
        port: 443,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: true,
      );

  test('DirCache 驱逐按访问序（LRU），被访问过的热书在扫描灌满后幸存', () {
    final api = WebDavApi(config());
    WebDavDirCache.clear();
    expect(WebDavDirCache.maxEntries, greaterThan(10));

    // 灌满缓存。
    for (var i = 0; i < WebDavDirCache.maxEntries; i++) {
      WebDavDirCache.put(api, '/book$i', const <WebDavEntry>[]);
    }
    // 最老放入的 /book0 被访问一次 → 续期到最新。
    expect(WebDavDirCache.get(api, '/book0'), isNotNull);
    // 再塞一本新的：被挤出去的应是最久未访问的 /book1，而不是刚访问过的 /book0。
    WebDavDirCache.put(api, '/book-new', const <WebDavEntry>[]);
    expect(WebDavDirCache.get(api, '/book0'), isNotNull,
        reason: '访问过的热书必须在扫描灌满后幸存');
    expect(WebDavDirCache.get(api, '/book1'), isNull, reason: '最久未访问的先被驱逐');
    expect(WebDavDirCache.get(api, '/book-new'), isNotNull);

    // put 已存在的键 = 更新内容，也按「刚访问」续期，不会重复占两个坑。
    WebDavDirCache.put(api, '/book0', const <WebDavEntry>[]);
    expect(WebDavDirCache.get(api, '/book0'), isNotNull);
  });
}
