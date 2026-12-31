import 'dart:convert';

import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 进度写盘的串行队列 + 密码迁移的安全路径。
///
/// BUG-09：清除进度和排队的写盘挂在同一条串行链上，清除不会被
/// 随后才落盘的写入「复活」，flushWrites 也能等到清除完成。
/// BUG-11：钥匙串写失败时明文留在原地等下次启动重试——这会儿删掉
/// 等于把唯一一份密码弄丢。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  /// 挂上假通道：钥匙串读写走「成功」路径（测试环境没有平台实现）。
  void mockSecureStorageOk() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
  }

  /// 摘掉假通道：平台调用抛 MissingPluginException，
  /// [SecureStore.write] 捕获后返回 false，正好是「钥匙串写失败」分支。
  void mockSecureStorageBroken() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
  }

  setUp(() async {
    mockSecureStorageBroken();
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await SecureStore.delete(SecureStore.webdavPassword);
  });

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

  group('进度写盘串行链（BUG-09：清除不会被排队的写入复活）', () {
    test('写入还在排队时就清除：清除排在写入后面，进度不会「复活」', () async {
      const book = '/dav/书';
      WebDavStore.saveProgress(progress(book));
      // 故意不等 save 落盘就清除。如果清除是同步执行的，
      // remove 会先于排队的 setString 生效，进度随后被写回——这正是要防的 BUG。
      WebDavStore.clearProgress(book);
      await WebDavStore.flushWrites();
      expect(WebDavStore.loadProgress(book), isNull, reason: '清除必须发生在排队的写入之后');
    });

    test('清除后再写零进度：重置在播的书，落盘的是零进度记录', () async {
      const book = '/dav/书';
      WebDavStore.clearProgress(book);
      WebDavStore.saveProgress(progress(book, position: 0));
      await WebDavStore.flushWrites();
      final loaded = WebDavStore.loadProgress(book);
      expect(loaded, isNotNull, reason: '重置在播的书要留一条零进度，而不是整条记录消失');
      expect(loaded!.positionInFile, 0);
    });

    test('flushWrites 能等到链上全部动作完成，后写的覆盖先写的', () async {
      const book = '/dav/书';
      WebDavStore.saveProgress(progress(book));
      WebDavStore.saveProgress(progress(book, position: 90));
      await WebDavStore.flushWrites();
      expect(WebDavStore.loadProgress(book)?.positionInFile, 90);
    });

    test('清除只影响目标书，别的书的进度不受牵连', () async {
      WebDavStore.saveProgress(progress('/dav/甲'));
      WebDavStore.saveProgress(progress('/dav/乙'));
      WebDavStore.clearProgress('/dav/甲');
      await WebDavStore.flushWrites();
      expect(WebDavStore.loadProgress('/dav/甲'), isNull);
      expect(WebDavStore.loadProgress('/dav/乙'), isNotNull);
    });
  });

  group('密码迁移的安全路径（BUG-11：写失败不丢唯一一份密码）', () {
    test('WebDAV：钥匙串写失败时明文留在配置 JSON 里', () async {
      mockSecureStorageBroken();
      final legacy = jsonEncode({
        'scheme': 'https',
        'host': 'example.com',
        'port': 8443,
        'rootPath': '/dav',
        'username': 'user',
        'password': 'legacy-pw',
        'rememberPassword': true,
      });
      await SPUtils.prefs?.setString('webdav_config', legacy);
      await WebDavStore.migrateLegacyPassword();
      final raw = SPUtils.prefs?.getString('webdav_config') ?? '';
      expect(raw.contains('legacy-pw'), isTrue, reason: '钥匙串没写进去，明文必须留下次重试');
    });

    test('WebDAV：钥匙串写成功后明文才从配置 JSON 清空', () async {
      mockSecureStorageOk();
      final legacy = jsonEncode({
        'scheme': 'https',
        'host': 'example.com',
        'port': 8443,
        'rootPath': '/dav',
        'username': 'user',
        'password': 'legacy-pw',
        'rememberPassword': true,
      });
      await SPUtils.prefs?.setString('webdav_config', legacy);
      await WebDavStore.migrateLegacyPassword();
      final raw = SPUtils.prefs?.getString('webdav_config') ?? '';
      expect(raw.contains('legacy-pw'), isFalse, reason: '写进钥匙串后配置里不能再有明文');
      expect(SecureStore.read(SecureStore.webdavPassword), 'legacy-pw');
      expect(WebDavStore.loadConfig()!.password, 'legacy-pw');
    });
  });
}
