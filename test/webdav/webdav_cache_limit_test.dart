import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓存上限 + LRU：超限时只淘汰没在播、没在下载的旧书，正在播放的书不动。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  const bookA = '/dav/旧书';
  const bookB = '/dav/新书';

  late Directory temp;
  late WebDavConfig config;
  late String scope;

  WebDavConfig cfg() => WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: 'limit.example.com',
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );

  Directory seed(String bookPath) {
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}webdav_cache${Platform.pathSeparator}'
      '$scope${Platform.pathSeparator}${WebDavCacheManager.bookDirName(bookPath)}',
    );
    dir.createSync(recursive: true);
    File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytesSync(Uint8List(700 * 1024));
    File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsStringSync(jsonEncode({
      'v': 2,
      'bookPath': bookPath,
      'bookName': bookPath.split('/').last,
      'total': 1,
      'files': {
        '01.mp3': {'size': 700 * 1024, 'at': '2026-12-01T10:00:00.000', 'listed': 700 * 1024},
      },
    }));
    return dir;
  }

  WebDavProgress progress(String bookPath, String at) => WebDavProgress(
        bookPath: bookPath,
        fileIndex: 0,
        fileName: '01.mp3',
        filePath: '01.mp3',
        positionInFile: 10,
        fileDuration: 100,
        fileCount: 1,
        updatedAt: at,
      );

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.notePlaying('', null);
    temp = Directory.systemTemp.createTempSync('wdav_limit_test_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    config = cfg();
    scope = WebDavApi.scopeKeyOf(config);
    await WebDavStore.saveConfig(config);
    // 两本各 700KB，限 1MB：必然要淘汰一本。
    WebDavPrefs.setCacheLimitMb(1);
  });

  tearDown(() async {
    WebDavCacheManager.notePlaying('', null);
    WebDavPrefs.setCacheLimitMb(0);
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    try {
      temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('超限按最后收听时间淘汰最旧的书', () async {
    final dirA = seed(bookA);
    final dirB = seed(bookB);
    WebDavStore.saveProgress(progress(bookA, '2026-12-01T10:00:00.000'), scopeKey: scope);
    WebDavStore.saveProgress(progress(bookB, '2026-12-15T10:00:00.000'), scopeKey: scope);
    await WebDavStore.flushWrites();

    expect(await WebDavCacheManager.enforceCacheLimit(), isTrue);
    expect(dirA.existsSync(), isFalse, reason: 'A 更久没听，先淘汰');
    expect(dirB.existsSync(), isTrue);
  });

  test('正在播放的书永不淘汰', () async {
    final dirA = seed(bookA);
    final dirB = seed(bookB);
    WebDavStore.saveProgress(progress(bookA, '2026-12-01T10:00:00.000'), scopeKey: scope);
    WebDavStore.saveProgress(progress(bookB, '2026-12-15T10:00:00.000'), scopeKey: scope);
    await WebDavStore.flushWrites();
    WebDavCacheManager.notePlaying(bookA, scope);

    expect(await WebDavCacheManager.enforceCacheLimit(), isTrue);
    expect(dirA.existsSync(), isTrue, reason: '正在播放的 A 不能删');
    expect(dirB.existsSync(), isFalse, reason: '只能淘汰 B');
  });

  test('上限设为 0（不限）时不动任何缓存', () async {
    WebDavPrefs.setCacheLimitMb(0);
    final dirA = seed(bookA);
    final dirB = seed(bookB);
    expect(await WebDavCacheManager.enforceCacheLimit(), isFalse);
    expect(dirA.existsSync(), isTrue);
    expect(dirB.existsSync(), isTrue);
  });
}
