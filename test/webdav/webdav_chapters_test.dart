import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 内嵌章节的缓存门面：什么时候读文件、什么时候不读、什么时候重读。
/// 「读文件」被换成假的：只数次数、按需要抛错；真实解析在 audio_embedded 那边测。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebDavConfig(
    scheme: 'http',
    host: 'dav.test',
    port: 0,
    rootPath: '/dav',
    username: 'u',
    password: 'p',
    rememberPassword: true,
  );
  const bookPath = '/books/雪中悍刀行';
  late String scope;

  late Directory temp;
  var reads = 0;

  Uint8List fixture(String name) => File('test/fixtures/chapters/$name').readAsBytesSync();

  WebDavEntry entryOf(String name, {String etag = '"v1"', int? size, String modified = ''}) => WebDavEntry(
        hrefPath: '$bookPath/$name',
        name: name,
        isCollection: false,
        contentLength: size,
        etag: etag,
        lastModified: modified,
      );

  Future<WebDavEmbeddedFile?> load(WebDavEntry entry, {bool withCover = false, bool network = true}) =>
      WebDavChapters.loadFile(
        config: config,
        bookPath: bookPath,
        entry: entry,
        withCover: withCover,
        allowNetwork: network,
      );

  /// 假的「读文件」：每次调用记一笔，字节来自 [name] 这个样本。
  void serve(String name) {
    reads = 0;
    final bytes = fixture(name);
    WebDavChapters.readerOverrideForTesting = (_, _) {
      reads++;
      return MemoryAudioByteReader(bytes);
    };
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavCacheManager.resetForTesting();
    WebDavChapters.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    temp = await Directory.systemTemp.createTemp('wdav_chapters_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    WebDavChapters.dirOverride = null;
    scope = WebDavApi(config).scopeKey;
  });

  tearDown(() async {
    WebDavChapters.readerOverrideForTesting = null;
    WebDavChapters.dirOverride = null;
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  group('什么时候读文件', () {
    test('读过的不再读：内存里有，同步也查得到', () async {
      serve('track.m4b');
      final entry = entryOf('book.m4b');
      final first = await load(entry);
      expect(first?.chapters.map((c) => c.title), ['第一章 雪中悍刀行', 'Chapter Two', '第三节 Chapter & <Special> "Chars"']);
      expect(await load(entry), isNotNull);
      expect(reads, 1);
      expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), hasLength(3));
      // 换一台服务器（另一个书库）同路径的文件：各读各的。
      final other = const WebDavConfig(
        scheme: 'http',
        host: 'dav2.test',
        port: 0,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: true,
      );
      await WebDavChapters.loadFile(config: other, bookPath: bookPath, entry: entry);
      expect(reads, 2);
    });

    test('同时来两次只读一次', () async {
      serve('track.m4b');
      final entry = entryOf('book.m4b');
      final results = await Future.wait([load(entry), load(entry)]);
      expect(results[0]?.chapters, hasLength(3));
      expect(results[1]?.chapters, hasLength(3));
      expect(reads, 1);
    });

    test('没有章节的也记下来，不为它白读第二次', () async {
      serve('plain.m4a');
      final entry = entryOf('book.m4a');
      expect((await load(entry))?.chapters, isEmpty);
      await load(entry);
      expect(reads, 1);
      expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), isEmpty);
    });

    test('读不了的（断流、服务器不理 Range）不缓存，下次再试', () async {
      reads = 0;
      WebDavChapters.readerOverrideForTesting = (_, _) {
        reads++;
        throw const AudioReadException('range status 200');
      };
      final entry = entryOf('book.m4b');
      expect(await load(entry), isNull);
      expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), isNull);
      serve('track.m4b');
      expect((await load(entry))?.chapters, hasLength(3));
      expect(reads, 1);
    });
  });

  group('什么时候重读', () {
    test('强 ETag 变了', () async {
      serve('track.m4b');
      await load(entryOf('book.m4b', etag: '"v1"'));
      await load(entryOf('book.m4b', etag: '"v1"'));
      expect(reads, 1);
      await load(entryOf('book.m4b', etag: '"v2"'));
      expect(reads, 2);
    });

    test('弱 ETag 不算数：按修改时间认；都没有按大小', () async {
      serve('track.m4b');
      const modified = 'Wed, 01 Jan 2025 00:00:00 GMT';
      await load(entryOf('book.m4b', etag: 'W/"weak"', modified: modified));
      await load(entryOf('book.m4b', etag: 'W/"weak"', modified: modified));
      expect(reads, 1);
      await load(entryOf('book.m4b', etag: 'W/"weak"', modified: 'Thu, 02 Jan 2025 00:00:00 GMT'));
      expect(reads, 2);
      await load(entryOf('book.m4b', etag: '', size: 20670));
      await load(entryOf('book.m4b', etag: '', size: 20670));
      expect(reads, 3);
      await load(entryOf('book.m4b', etag: '', size: 99999));
      expect(reads, 4);
    });

    test('落了盘的：重启后（内存清空）直接用，版本变了才重读', () async {
      serve('track.m4b');
      final entry = entryOf('book.m4b');
      await load(entry);
      WebDavChapters.resetForTesting();
      expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), isNull, reason: '内存里没有了');
      expect((await load(entry))?.chapters, hasLength(3));
      expect(reads, 1, reason: '从磁盘缓存读，没碰文件');
      expect(WebDavChapters.cached(scopeKey: scope, hrefPath: entry.hrefPath), hasLength(3));
      await load(entryOf('book.m4b', etag: '"v2"'));
      expect(reads, 2);
    });

    test('缓存文件坏了、对不上：当没有，重读', () async {
      serve('track.m4b');
      final entry = entryOf('book.m4b');
      await load(entry);
      final file = File('${temp.path}${Platform.pathSeparator}webdav_chapters${Platform.pathSeparator}$scope'
          '${Platform.pathSeparator}${WebDavApi.djb2Hex(entry.hrefPath)}.json');
      expect(await file.exists(), isTrue);
      await file.writeAsString('{坏了');
      WebDavChapters.resetForTesting();
      expect((await load(entry))?.chapters, hasLength(3));
      expect(reads, 2);
    });
  });

  group('离线与本地缓存', () {
    test('离线、本地又没缓存过：读不了，也不去碰服务器', () async {
      serve('track.m4b');
      WebDavNetwork.status.value = WebDavNetworkType.offline;
      expect(await load(entryOf('book.m4b')), isNull);
      expect(reads, 0);
    });

    test('离线但整份文件缓存过：读本地那份', () async {
      WebDavChapters.readerOverrideForTesting = null;
      final bytes = fixture('track.m4b');
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scope);
      expect(dir, isNull);
      final target = Directory(
        '${temp.path}${Platform.pathSeparator}webdav_cache${Platform.pathSeparator}$scope'
        '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(bookPath)}${Platform.pathSeparator}CD1',
      );
      await target.create(recursive: true);
      await File('${target.path}${Platform.pathSeparator}01.m4b').writeAsBytes(bytes);
      WebDavNetwork.status.value = WebDavNetworkType.offline;
      final result = await load(entryOf('CD1/01.m4b', size: bytes.length));
      expect(result?.chapters, hasLength(3));
    });

    test('本地那份和服务器上的不是同一份（大小对不上）：不读本地', () async {
      final bytes = fixture('track.m4b');
      final target = Directory(
        '${temp.path}${Platform.pathSeparator}webdav_cache${Platform.pathSeparator}$scope'
        '${Platform.pathSeparator}${WebDavCacheManager.bookDirName(bookPath)}',
      );
      await target.create(recursive: true);
      await File('${target.path}${Platform.pathSeparator}book.m4b').writeAsBytes(fixture('plain.m4a'));
      serve('track.m4b');
      // 本地是另一个文件的字节，大小不同 → 当成没缓存，走服务器。
      final result = await load(entryOf('book.m4b', size: bytes.length));
      expect(reads, 1);
      expect(result?.chapters, hasLength(3));
    });

    test('调用方不许联网时只认本地和缓存', () async {
      serve('track.m4b');
      expect(await load(entryOf('book.m4b'), network: false), isNull);
      expect(reads, 0);
    });
  });

  group('内嵌封面', () {
    test('M4B 的封面在目录区里：读章节时顺手存下，之后再要封面不碰文件', () async {
      serve('chpl.m4b');
      final entry = entryOf('book.m4b');
      expect((await load(entry))?.cover, isNull, reason: '没要就不给');
      final withCover = await load(entry, withCover: true);
      expect(withCover?.cover?.isPng, isTrue);
      expect(withCover?.chapters, hasLength(3));
      expect(reads, 1);
      // 封面字节跟着章节目录落了盘：内存清了也一样。
      WebDavChapters.resetForTesting();
      expect((await load(entry, withCover: true))?.cover?.isPng, isTrue);
      expect(reads, 1);
    });

    test('存的封面被清掉了：重读一遍文件', () async {
      serve('chpl.m4b');
      final entry = entryOf('book.m4b');
      await load(entry, withCover: true);
      final image = File('${temp.path}${Platform.pathSeparator}webdav_chapters${Platform.pathSeparator}$scope'
          '${Platform.pathSeparator}${WebDavApi.djb2Hex(entry.hrefPath)}.img');
      expect(await image.exists(), isTrue);
      await image.delete();
      expect((await load(entry, withCover: true))?.cover?.isPng, isTrue);
      expect(reads, 2);
    });

    test('没有封面的：问过一次就一直是没有', () async {
      serve('track.m4b');
      final entry = entryOf('book.m4b');
      await load(entry, withCover: true);
      await load(entry, withCover: true);
      expect(reads, 1);
    });

    test('登记成书的封面：进封面缓存、地址带内嵌前缀（不会被当成 WebDAV 文件去下载）', () async {
      serve('chpl.m4b');
      final entry = entryOf('book.m4b');
      final file = await WebDavChapters.adoptEmbeddedCover(config: config, bookPath: bookPath, entry: entry);
      expect(file, isNotNull);
      expect(await file!.exists(), isTrue);
      final href = WebDavStore.loadCoverHref(bookPath, scopeKey: scope);
      expect(href, startsWith(WebDavChapters.embeddedCoverPrefix));
      expect(await WebDavCacheManager.cachedCoverFile(href!, scopeKey: scope), isNotNull);
      // 书目录里没有封面图：这本以后就认内嵌封面。
      WebDavChapters.resetForTesting();
      final again = await WebDavChapters.adoptEmbeddedCover(config: config, bookPath: bookPath, entry: entry);
      expect(again, isNotNull);
      expect(reads, 1, reason: '封面从章节缓存里拿');
    });

    test('文件里没有封面：登记不了', () async {
      serve('track.m4b');
      expect(await WebDavChapters.adoptEmbeddedCover(config: config, bookPath: bookPath, entry: entryOf('book.m4b')), isNull);
    });
  });

  test('只有路径时从目录缓存里找条目，找不到按路径拼一个', () {
    final api = WebDavApi(config);
    final listed = entryOf('book.m4b', etag: '"abc"', size: 20670);
    WebDavDirCache.put(api, bookPath, [listed, WebDavEntry(hrefPath: '$bookPath/CD1', name: 'CD1', isCollection: true)]);
    expect(WebDavChapters.entryOf(config, bookPath, 'book.m4b').etag, '"abc"');
    final made = WebDavChapters.entryOf(config, bookPath, 'CD2/02.mp3');
    expect(made.hrefPath, '$bookPath/CD2/02.mp3');
    expect(made.etag, '');
    expect(WebDavChapters.validatorOf(made), '');
  });

  test('清空全部缓存时章节缓存也一起清掉', () async {
    serve('track.m4b');
    await load(entryOf('book.m4b'));
    final dir = Directory('${temp.path}/webdav_chapters');
    expect(await dir.exists(), isTrue);
    await WebDavChapters.clearAll();
    expect(await dir.exists(), isFalse);
    expect(WebDavChapters.cached(scopeKey: scope, hrefPath: '$bookPath/book.m4b'), isNull);
  });
}
