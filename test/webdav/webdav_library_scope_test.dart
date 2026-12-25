import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书签、元数据、收听统计、封面缓存也要按书库隔离：换服务器不能读到上一台
/// 同名路径的书的数据。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  WebDavConfig cfg(String host) => WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: host,
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );

  const book = '/dav/三国演义';

  Future<void> switchTo(WebDavConfig config) => WebDavStore.saveConfig(config);

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavListenLog.resetCache();
    WebDavListenLog.resetSession();
    await WebDavCacheManager.resetForTesting();
  });

  group('元数据', () {
    test('两台服务器同路径：匹配结果不串', () async {
      const meta = WebDavMeta(title: '三国演义', author: '罗贯中', description: '简介', coverUrl: '');
      await switchTo(cfg('a.example.com'));
      WebDavMetadata.save(book, meta);
      expect(WebDavMetadata.load(book)?.title, '三国演义');

      await switchTo(cfg('b.example.com'));
      expect(WebDavMetadata.load(book), isNull, reason: 'B 不能拿到 A 匹配的元数据');
      expect(WebDavMetadata.autoChecked(book), isFalse);
    });

    test('旧版无隔离元数据：读取时迁移到当前书库', () async {
      const meta = WebDavMeta(title: '旧元数据', author: '', description: '', coverUrl: '');
      final a = cfg('a.example.com');
      final baseKey = 'webdav_meta_${WebDavApi.djb2Hex(book)}';
      SharedPreferences.setMockInitialValues({
        'webdav_config': jsonEncode(a.toJson()),
        baseKey: jsonEncode(meta.toJson()),
        'webdav_meta_auto_${WebDavApi.djb2Hex(book)}': true,
      });
      SPUtils.prefs = await SharedPreferences.getInstance();

      expect(WebDavMetadata.load(book)?.title, '旧元数据');
      expect(WebDavMetadata.autoChecked(book), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(SPUtils.prefs?.getString(WebDavStore.scopedRecordKey(baseKey)), isNotNull);
      expect(SPUtils.prefs?.getString(baseKey), isNull, reason: '旧键迁完要删掉');
      expect(SPUtils.prefs?.getBool('webdav_meta_auto_${WebDavApi.djb2Hex(book)}'), isNull);
    });
  });

  group('书签', () {
    test('两台服务器同路径：书签不串', () async {
      WebDavBookmark bookmark() => WebDavBookmark(
            bookPath: book,
            filePath: 'CD2/03.mp3',
            fileIndex: 2,
            positionSeconds: 120,
            label: '第3集',
            episodeTitle: '03',
            createdAt: DateTime.fromMillisecondsSinceEpoch(1000),
          );

      await switchTo(cfg('a.example.com'));
      WebDavBookmarks.add(bookmark());
      expect(WebDavBookmarks.load(book), hasLength(1));

      await switchTo(cfg('b.example.com'));
      expect(WebDavBookmarks.load(book), isEmpty, reason: 'B 不能读到 A 的书签');

      await switchTo(cfg('a.example.com'));
      expect(WebDavBookmarks.load(book), hasLength(1), reason: '切回 A 书签还在');
    });

    test('切到 B 后继续播 A 的书：显式 scope 的书签不能读/写进 B', () async {
      WebDavBookmark bookmark({int at = 1000, String file = 'CD2/03.mp3'}) => WebDavBookmark(
            bookPath: book,
            filePath: file,
            fileIndex: 2,
            positionSeconds: 120,
            label: '第3集',
            episodeTitle: '03',
            createdAt: DateTime.fromMillisecondsSinceEpoch(at),
          );
      final aScope = WebDavApi(cfg('a.example.com')).scopeKey;
      final first = bookmark();
      final second = bookmark(at: 2000, file: 'CD1/01.mp3');

      await switchTo(cfg('a.example.com'));
      expect(WebDavStore.currentScopeKey, aScope, reason: '前置：A 的 scope 要对上');
      WebDavBookmarks.add(first);
      await switchTo(cfg('b.example.com'));

      expect(WebDavBookmarks.load(book, scopeKey: aScope), hasLength(1));
      WebDavBookmarks.add(second, scopeKey: aScope);
      expect(WebDavBookmarks.load(book), isEmpty, reason: '不能写进当前 B 书库');
      expect(WebDavBookmarks.load(book, scopeKey: aScope), hasLength(2));
      WebDavBookmarks.remove(book, second, scopeKey: aScope);
      expect(WebDavBookmarks.load(book, scopeKey: aScope), hasLength(1));
    });

    test('坏字段不拖垮整份书签', () async {
      final baseKey = 'webdav_bookmarks_${WebDavApi.djb2Hex(book)}';
      SharedPreferences.setMockInitialValues({
        baseKey: jsonEncode([
          {
            'bookPath': book,
            'filePath': 123,
            'fileIndex': 'x',
            'positionSeconds': 'bad',
            'label': 5,
            'episodeTitle': null,
            'createdAt': 'bad',
          },
          {
            'bookPath': book,
            'filePath': '01.mp3',
            'fileIndex': 1,
            'positionSeconds': 10,
            'label': 'ok',
            'episodeTitle': '1',
            'createdAt': 1000,
          },
        ]),
      });
      SPUtils.prefs = await SharedPreferences.getInstance();

      final bookmarks = WebDavBookmarks.load(book);
      expect(bookmarks, hasLength(2), reason: '坏字段按默认值保留，不丢整份');
      expect(bookmarks.first.filePath, '123');
      expect(bookmarks.first.positionSeconds, 0);
      expect(bookmarks.last.label, 'ok');
    });
  });

  group('收听统计', () {
    test('两台服务器同路径：历史记录不串（缓存自动按书库失效）', () async {
      await switchTo(cfg('a.example.com'));
      WebDavListenLog.recordPlay(
        bookPath: book,
        bookName: '三国演义',
        title: '01',
        filePath: '01.mp3',
      );
      expect(WebDavListenLog.history(), hasLength(1));

      await switchTo(cfg('b.example.com'));
      expect(WebDavListenLog.history(), isEmpty, reason: 'B 不能看到 A 的播放历史');

      await switchTo(cfg('a.example.com'));
      expect(WebDavListenLog.history(), hasLength(1), reason: '切回 A 历史还在');
    });

    test('切换书库后第一次心跳不被上一个书库的落盘节流挡住', () async {
      final originalNow = WebDavListenLog.now;
      addTearDown(() => WebDavListenLog.now = originalNow);
      var clock = DateTime(2026, 12, 12, 10);
      WebDavListenLog.now = () => clock;

      MediaItem item(String path, String name) => MediaItem(
            id: path,
            title: name,
            extras: {
              'sourceType': WebDavListenLog.sourceType,
              'webdavBookPath': path,
              'webdavBookName': name,
              'webdavFilePath': '01.mp3',
            },
          );

      await switchTo(cfg('a.example.com'));
      final a = item('/dav/A', 'A');
      WebDavListenLog.onPlayerState(true, a);
      clock = clock.add(const Duration(seconds: 2));
      WebDavListenLog.heartbeat(); // 落盘 A，并把节流时间推到当前
      WebDavListenLog.onPlayerState(false, a);

      await switchTo(cfg('b.example.com'));
      final b = item('/dav/B', 'B');
      WebDavListenLog.onPlayerState(true, b);
      clock = clock.add(const Duration(seconds: 2));
      WebDavListenLog.heartbeat(); // 换书库后的第一笔必须落盘
      WebDavListenLog.resetCache();

      final days = WebDavListenLog.days();
      expect(
        days.values.any((day) => day.books.containsKey('/dav/B')),
        isTrue,
        reason: '新书库的时长不能被旧书库的节流吞掉',
      );
    });

    test('存储里混进坏日期键/坏数值时不崩，也不拖垮其它记录', () async {
      SharedPreferences.setMockInitialValues({
        'webdav_listen_days': jsonEncode({
          'x': {'t': 5, 'b': <String, int>{}},
          '2026-13-40': {'t': 7, 'b': <String, int>{}},
          '2026-12-01': {'t': 60, 'b': <String, int>{}},
          '2026-12-02': {'t': 'bad', 'b': <String, int>{}},
        }),
      });
      SPUtils.prefs = await SharedPreferences.getInstance();
      WebDavListenLog.resetCache();

      expect(() => WebDavListenLog.years(), returnsNormally);
      expect(WebDavListenLog.years(), contains(2026));
      final days = WebDavListenLog.days();
      expect(days.containsKey('x'), isFalse, reason: '非法日期键直接丢弃');
      expect(days.containsKey('2026-13-40'), isFalse);
      expect(days['2026-12-01']?.total, 60);
      expect(days['2026-12-02']?.total, 0, reason: '坏数值按 0 处理，不丢整天的记录');
    });
  });

  group('封面缓存', () {
    test('两台服务器同路径封面各存各的', () async {
      final temp = Directory.systemTemp.createTempSync('wdav_cover_scope_');
      addTearDown(() {
        WebDavCacheManager.cacheRootOverride = null;
        try {
          temp.deleteSync(recursive: true);
        } catch (_) {}
      });
      WebDavCacheManager.cacheRootOverride = temp.path;
      await WebDavCacheManager.resetForTesting();

      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      await switchTo(cfg('a.example.com'));
      final fileA = await WebDavCacheManager.saveCoverBytes('/dav/cover.jpg', bytes);
      expect(fileA, isNotNull);
      expect(await WebDavCacheManager.cachedCoverFile('/dav/cover.jpg'), isNotNull);

      await switchTo(cfg('b.example.com'));
      expect(
        await WebDavCacheManager.cachedCoverFile('/dav/cover.jpg'),
        isNull,
        reason: 'B 不能复用 A 的封面文件',
      );
      final fileB = await WebDavCacheManager.saveCoverBytes('/dav/cover.jpg', bytes);
      expect(fileB, isNotNull);
      expect(fileB!.path, isNot(fileA!.path));
    });
  });

  group('听完自动清缓存', () {
    WebDavProgress finished() => WebDavProgress(
          bookPath: book,
          fileIndex: 2,
          fileName: '03.mp3',
          filePath: '03.mp3',
          positionInFile: 600,
          fileDuration: 600,
          fileCount: 3,
          updatedAt: '2026-12-15T10:00:00.000',
        );

    Directory seedCache(Directory temp, String scope, String bookPath) {
      final dir = Directory(
        '${temp.path}${Platform.pathSeparator}webdav_cache${Platform.pathSeparator}'
        '$scope${Platform.pathSeparator}${WebDavCacheManager.bookDirName(bookPath)}',
      );
      dir.createSync(recursive: true);
      File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytesSync(<int>[1, 2, 3]);
      File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsStringSync(jsonEncode({
        'v': 2,
        'bookPath': bookPath,
        'bookName': '书',
        'total': 3,
        'files': {
          '01.mp3': {'size': 3, 'at': '2026-12-15T10:00:00.000', 'listed': 3},
        },
      }));
      return dir;
    }

    test('只按这本书自己的书库判断，另一台服务器同路径的缓存不被误删', () async {
      final temp = Directory.systemTemp.createTempSync('wdav_cleanup_scope_');
      addTearDown(() {
        WebDavCacheManager.cacheRootOverride = null;
        try {
          temp.deleteSync(recursive: true);
        } catch (_) {}
      });
      WebDavCacheManager.cacheRootOverride = temp.path;
      await WebDavCacheManager.resetForTesting();

      final a = cfg('a.example.com');
      final b = cfg('b.example.com');
      final scopeA = WebDavApi.scopeKeyOf(a);
      final dirA = seedCache(temp, scopeA, book);

      // A 的书还没听完；当前配置切到 B。
      await switchTo(a);
      WebDavStore.saveProgress(WebDavProgress(
        bookPath: book,
        fileIndex: 1,
        fileName: '02.mp3',
        filePath: '02.mp3',
        positionInFile: 10,
        fileDuration: 600,
        fileCount: 3,
        updatedAt: '2026-12-15T10:00:00.000',
      ), scopeKey: scopeA);
      await WebDavStore.flushWrites();
      await switchTo(b);

      await WebDavCacheManager.cleanupFinishedIfEnabled(exceptBookPath: '/dav/other');
      expect(dirA.existsSync(), isTrue, reason: 'B 的进度不能导致 A 的缓存被删');

      // A 的书听完后，下次清理按 A 自己的书库删掉。
      await switchTo(a);
      WebDavStore.saveProgress(finished(), scopeKey: scopeA);
      await WebDavStore.flushWrites();
      await switchTo(b);
      await WebDavCacheManager.cleanupFinishedIfEnabled(exceptBookPath: '/dav/other');
      expect(dirA.existsSync(), isFalse);
    });
  });
}
