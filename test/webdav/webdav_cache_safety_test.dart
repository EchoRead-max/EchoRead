import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓存清理与书库隔离的安全网：
/// 「清系统缓存」不能误删音频（清单丢了但目录里有音频的要幸存）、
/// 只清真正的残留；书库按 scopeKey（服务器/根路径/账号）隔离目录，
/// 旧版平铺的存量目录首次访问时整体迁入当前书库的子目录。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavCacheManager.resetForTesting();
    temp = await Directory.systemTemp.createTemp('wdav_cache_safety_');
    WebDavCacheManager.cacheRootOverride = temp.path;
  });

  tearDown(() async {
    await WebDavCacheManager.resetForTesting();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  WebDavConfig config({
    String host = 'example.com',
    String rootPath = '/dav',
    String username = 'user',
  }) =>
      WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: host,
        port: 443,
        rootPath: rootPath,
        username: username,
        password: 'pw',
        rememberPassword: true,
      );

  /// 手工搭一个书目录（默认带清单），模拟下载完成后的落盘布局。
  Future<Directory> createBookDir(
    String rootPath,
    String bookPath,
    String bookName,
    List<String> relPaths, {
    bool withManifest = true,
  }) async {
    final dir = Directory('$rootPath/${WebDavCacheManager.bookDirName(bookPath)}');
    await dir.create(recursive: true);
    for (final relPath in relPaths) {
      final file = File('${dir.path}/$relPath');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List.filled(3, 1));
    }
    if (withManifest) {
      await File('${dir.path}/manifest.json').writeAsString(jsonEncode({
        'v': 2,
        'bookPath': bookPath,
        'bookName': bookName,
        'total': relPaths.length,
        'files': {for (final relPath in relPaths) relPath: {'size': 3, 'listed': 3}},
      }));
    }
    return dir;
  }

  test('清系统缓存：清单丢了但目录里有音频的书目录幸存（含多层子目录）', () async {
    final root = await WebDavCacheManager.cacheRoot();
    // 清单被系统回收/写坏，但音频还在——清系统缓存绝不能把它当残留删掉。
    final dir = await createBookDir(
      root.path,
      '/book',
      '书名',
      ['01.mp3', 'CD1/01.mp3', 'CD1/Sub/02.mp3'],
      withManifest: false,
    );
    expect(await WebDavCacheManager.deleteSystemCache(), isTrue);
    expect(await dir.exists(), isTrue, reason: '有音频的目录不能被「清系统缓存」误删');
    expect(await File('${dir.path}/01.mp3').exists(), isTrue);
    expect(await File('${dir.path}/CD1/01.mp3').exists(), isTrue);
    expect(await File('${dir.path}/CD1/Sub/02.mp3').exists(), isTrue,
        reason: '多碟/多级目录里的音频同样不能被误删');
  });

  test('清系统缓存：真正的残留被清掉，带清单的书、scope 目录和封面各归各位', () async {
    final root = await WebDavCacheManager.cacheRoot();
    // 带清单的书：不动。
    final bookDir = await createBookDir(root.path, '/book', '书名', ['01.mp3']);
    // 残留目录：没清单、浅层也没有音频，清掉。
    final residue = Directory('${root.path}/residue');
    await residue.create(recursive: true);
    await File('${residue.path}/junk.txt').writeAsString('junk');
    final subData = File('${residue.path}/sub/data.bin');
    await subData.parent.create(recursive: true);
    await subData.writeAsBytes([1, 2, 3]);
    // 缓存根下的散文件：清掉。
    final stray = File('${root.path}/stray.log');
    await stray.writeAsString('log');
    // scope 目录（书库层）：整个跳过，不当残留删。
    final scopeKey = WebDavApi(config()).scopeKey;
    final scopeLeftover = File('${root.path}/$scopeKey/leftover.bin');
    await scopeLeftover.parent.create(recursive: true);
    await scopeLeftover.writeAsBytes([1]);
    // 封面目录：清系统缓存的目标之一。
    final covers = File('${temp.path}/webdav_covers/cover.img');
    await covers.parent.create(recursive: true);
    await covers.writeAsBytes([1]);

    expect(await WebDavCacheManager.deleteSystemCache(), isTrue);
    expect(await bookDir.exists(), isTrue, reason: '带清单的书目录不能被清掉');
    expect(await residue.exists(), isFalse, reason: '无清单无音频的目录是残留，要清');
    expect(await stray.exists(), isFalse);
    expect(await scopeLeftover.exists(), isTrue, reason: 'scope 目录是书库层，不当残留整删');
    expect(await covers.exists(), isFalse, reason: '封面属于系统缓存，要清');
  });

  test('scopeKey：十六进制命名，服务器/根路径/账号任一不同都不串', () async {
    final a = WebDavApi(config()).scopeKey;
    final aAgain = WebDavApi(config()).scopeKey;
    final otherHost = WebDavApi(config(host: 'other.com')).scopeKey;
    final otherRoot = WebDavApi(config(rootPath: '/books')).scopeKey;
    final otherUser = WebDavApi(config(username: 'someone')).scopeKey;
    // 目录名恒为 8 位小写十六进制，与书目录名（<hash>_<名字>，带下划线）可靠区分。
    expect(a, matches(RegExp('^[0-9a-f]{8}\$')));
    expect(a, aAgain);
    expect(a, isNot(otherHost));
    expect(a, isNot(otherRoot));
    expect(a, isNot(otherUser));
  });

  test('旧版平铺的书目录首次访问时整体迁入当前书库的 scope 子目录', () async {
    final root = await WebDavCacheManager.cacheRoot();
    // 单服务器时代的存量：书目录平铺在缓存根下。
    final legacyDir = await createBookDir(root.path, '/book', '书名', ['01.mp3']);
    final scopeKey = WebDavApi(config()).scopeKey;

    // 带着书库身份访问一次：迁移顺势完成，解析到的是 scope 里的新位置。
    final resolved = await WebDavCacheManager.existingBookDir('/book', scopeKey: scopeKey);
    expect(resolved, isNotNull);
    // _join 用平台分隔符，断言也按平台来（CI 在 Linux、本机在 Windows 都成立）。
    expect(resolved!.path, contains('${Platform.pathSeparator}$scopeKey${Platform.pathSeparator}'));
    expect(await File('${resolved.path}/01.mp3').exists(), isTrue);
    expect(await legacyDir.exists(), isFalse, reason: '旧位置已经整体搬走');

    // 磁盘视角照常列出，并带上书库归属。
    final books = await WebDavCacheManager.listCachedBooks();
    expect(books, hasLength(1));
    expect(books.single.bookPath, '/book');
    expect(books.single.scopeKey, scopeKey);

    // 别的书库访问同一本书：解析不到（scope 里没有、旧位置也已搬空），不串数据。
    final otherScope = WebDavApi(config(host: 'other.com')).scopeKey;
    expect(await WebDavCacheManager.existingBookDir('/book', scopeKey: otherScope), isNull);
  });

  test('封面目录不会被当成一本已缓存的书，也不算进音频缓存', () async {
    final root = await WebDavCacheManager.cacheRoot();
    await createBookDir(root.path, '/book', '书名', ['01.mp3']);
    final covers = File('${root.path}/webdav_covers/cover.img');
    await covers.parent.create(recursive: true);
    await covers.writeAsBytes([1, 2, 3, 4, 5]);

    final books = await WebDavCacheManager.listCachedBooks();
    expect(books, hasLength(1), reason: 'webdav_covers 不是书目录');
    expect(books.single.bookPath, '/book');
    expect(books.single.bookName, '书名');

    final audio = await WebDavCacheManager.audioCacheBytes();
    final total = await WebDavCacheManager.totalCacheBytes();
    expect(total - audio, greaterThanOrEqualTo(5), reason: '封面属于系统缓存，不是音频缓存');
  });
}
