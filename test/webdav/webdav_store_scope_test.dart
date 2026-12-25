import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书库隔离：两台服务器同名路径的进度/收藏/最近播放不能互相串。
/// 旧版本没有隔离的数据要能迁移到当前书库，换服务器后不再读到。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );

  WebDavConfig cfg(String host) => WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: host,
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );

  WebDavProgress progress(String bookPath, {double position = 30}) => WebDavProgress(
        bookPath: bookPath,
        fileIndex: 0,
        fileName: '01.mp3',
        filePath: '01.mp3',
        positionInFile: position,
        fileDuration: 600,
        fileCount: 3,
        updatedAt: '2026-12-15T10:00:00.000',
      );

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  test('两台服务器同路径：进度互不串读', () async {
    const book = '/dav/三国演义';
    final a = cfg('a.example.com');
    final b = cfg('b.example.com');

    await WebDavStore.saveConfig(a);
    WebDavStore.saveProgress(progress(book, position: 120));
    await WebDavStore.flushWrites();
    expect(WebDavStore.loadProgress(book)?.positionInFile, 120);

    await WebDavStore.saveConfig(b);
    expect(WebDavStore.loadProgress(book), isNull, reason: 'B 不能读到 A 留下的进度');
  });

  test('显式按某书库读写：即使当前配置已换，也能取回那个书库自己的进度', () async {
    const book = '/dav/三国演义';
    final a = cfg('a.example.com');
    final b = cfg('b.example.com');
    final scopeA = WebDavApi.scopeKeyOf(a);

    await WebDavStore.saveConfig(b);
    WebDavStore.saveProgress(progress(book, position: 55), scopeKey: scopeA);
    await WebDavStore.flushWrites();

    expect(
      WebDavStore.loadProgress(book, scopeKey: scopeA)?.positionInFile,
      55,
    );
    expect(WebDavStore.loadProgress(book), isNull, reason: '当前书库 B 仍应为空');
  });

  test('旧版无隔离进度：首次读取迁移到当前书库，并删除旧键', () async {
    const book = '/dav/旧书';
    final a = cfg('a.example.com');
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode(a.toJson()),
      'webdav_progress_$book': jsonEncode(progress(book).toJson()),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();

    expect(WebDavStore.loadProgress(book)?.positionInFile, 30);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final scopedKey = 'webdav_progress_${WebDavApi.scopeKeyOf(a)}_$book';
    expect(
      SPUtils.prefs?.getString(scopedKey),
      isNotNull,
      reason: '旧进度应搬进 A 的命名空间',
    );
    expect(
      SPUtils.prefs?.getString('webdav_progress_$book'),
      isNull,
      reason: '旧键迁完要删掉',
    );

    // 换成 B：迁移后的进度只属于 A，B 读不到。
    await WebDavStore.saveConfig(cfg('b.example.com'));
    expect(WebDavStore.loadProgress(book), isNull);
  });

  test('最近播放/收藏/书架按书库隔离', () async {
    final a = cfg('a.example.com');
    final b = cfg('b.example.com');
    await WebDavStore.saveConfig(a);
    WebDavStore.saveLastPlaying(bookPath: '/dav/x', bookName: 'X');
    expect(WebDavStore.toggleFavorite('/dav/x'), isTrue);
    WebDavStore.saveShelf('{"books":[]}');

    expect(WebDavStore.loadLastPlaying()?['bookPath'], '/dav/x');
    expect(WebDavStore.loadFavorites(), ['/dav/x']);
    expect(WebDavStore.loadShelf(), isNotNull);

    await WebDavStore.saveConfig(b);
    expect(WebDavStore.loadLastPlaying(), isNull);
    expect(WebDavStore.loadFavorites(), isEmpty);
    expect(WebDavStore.loadShelf(), isNull);
  });

  test('loadAllProgress 只统计当前书库的进度', () async {
    const bookA = '/dav/A书';
    const bookB = '/dav/B书';
    final a = cfg('a.example.com');
    final b = cfg('b.example.com');

    await WebDavStore.saveConfig(a);
    WebDavStore.saveProgress(progress(bookA));
    await WebDavStore.flushWrites();

    await WebDavStore.saveConfig(b);
    WebDavStore.saveProgress(progress(bookB));
    await WebDavStore.flushWrites();

    expect(
        WebDavStore.loadAllProgress().map((item) => item.bookPath),
        [
          bookB,
        ],
        reason: 'B 的「听完的书」不能包含 A 的书');
    expect(
      WebDavStore.loadAllProgress(
        scopeKey: WebDavApi.scopeKeyOf(a),
      ).map((item) => item.bookPath),
      [bookA],
    );
  });
}
