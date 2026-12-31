import 'dart:async';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 强制刷新与在途请求的并发：force 必须发新请求；旧响应晚到不能覆盖新缓存。
class _ControlledApi extends WebDavApi {
  _ControlledApi(super.config);

  final calls = <Completer<List<WebDavEntry>>>[];

  @override
  Future<List<WebDavEntry>> listDir(String dirPath) {
    final completer = Completer<List<WebDavEntry>>();
    calls.add(completer);
    return completer.future;
  }
}

void main() {
  const path = '/dav/book';

  WebDavConfig config() => const WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: 'cache-race.example.com',
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );

  WebDavEntry file(String name) => WebDavEntry(hrefPath: '$path/$name', name: name, isCollection: false);

  setUp(WebDavDirCache.clear);
  tearDown(WebDavDirCache.clear);

  test('force 刷新不复用旧在途请求；旧响应晚到也不覆盖新结果', () async {
    final api = _ControlledApi(config());
    final fresh = [file('new.mp3')];
    final stale = [file('old.mp3')];

    final first = WebDavDirCache.list(api, path);
    expect(api.calls, hasLength(1));

    final second = WebDavDirCache.list(api, path, force: true);
    expect(api.calls, hasLength(2), reason: 'force 必须发起新请求，不能复用刷新前的在途请求');

    api.calls[1].complete(fresh);
    expect(await second, same(fresh));
    expect(WebDavDirCache.get(api, path), same(fresh));

    // 旧请求晚到：值照旧返回给旧调用方，但缓存不能被写回旧数据。
    api.calls[0].complete(stale);
    expect(await first, same(stale));
    expect(WebDavDirCache.get(api, path), same(fresh), reason: '旧响应不能覆盖新缓存');
  });

  test('invalidate 之后旧响应不能写回缓存', () async {
    final api = _ControlledApi(config());
    final stale = [file('old.mp3')];

    final first = WebDavDirCache.list(api, path);
    WebDavDirCache.invalidate(api, path);
    final second = WebDavDirCache.list(api, path);
    expect(api.calls, hasLength(2));

    api.calls[1].complete([file('new.mp3')]);
    await second;
    api.calls[0].complete(stale);
    await first;
    expect(WebDavDirCache.get(api, path)?.single.name, 'new.mp3');
  });

  test('clear 之后旧响应不能把缓存写回来', () async {
    final api = _ControlledApi(config());
    final first = WebDavDirCache.list(api, path);
    WebDavDirCache.clear();
    api.calls[0].complete([file('old.mp3')]);
    await first;
    expect(WebDavDirCache.get(api, path), isNull);
  });

  test('目录缓存过期后不再返回旧数据', () {
    final api = _ControlledApi(config());
    WebDavDirCache.put(api, path, [file('old.mp3')]);
    expect(WebDavDirCache.get(api, path), isNotNull);

    WebDavDirCache.ttl = Duration.zero;
    addTearDown(() => WebDavDirCache.ttl = const Duration(minutes: 10));
    expect(WebDavDirCache.get(api, path), isNull, reason: '过期后必须重新拉取，不能一直看旧书单');
  });
}
