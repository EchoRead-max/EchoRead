import 'dart:convert';

import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// WebDAV 配置密码进安全存储：配置 JSON 里不再有明文，老数据自动迁移。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
  // 给 flutter_secure_storage 挂上假通道：测试环境没有平台实现，
  // 让 write/delete 走「成功」路径，测的是真实迁移逻辑而不是降级分支。
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async => null);
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.clearConfig();
    await SecureStore.delete(SecureStore.webdavPassword);
  });

  WebDavConfig config({String password = '', bool remember = true}) => WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: 'example.com',
        port: 8443,
        rootPath: '/dav',
        username: 'user',
        password: password,
        rememberPassword: remember,
      );

  test('记住密码：进安全存储，配置 JSON 里只有空串，加载时从安全存储合入', () async {
    await WebDavStore.saveConfig(config(password: 'dav-pw'));
    final raw = SPUtils.prefs?.getString('webdav_config') ?? '';
    expect(raw.contains('dav-pw'), isFalse, reason: '配置文件里不能有明文密码');
    final loaded = WebDavStore.loadConfig()!;
    expect(loaded.password, 'dav-pw');
  });

  test('不记住密码：连安全存储里的旧密码一起清掉', () async {
    await WebDavStore.saveConfig(config(password: 'old-pw', remember: true));
    expect(WebDavStore.loadConfig()!.password, 'old-pw');
    await WebDavStore.saveConfig(config(password: '', remember: false));
    expect(SecureStore.read(SecureStore.webdavPassword), isNull);
    // 本次运行期输入过密码的话仍在会话缓存里（原行为保持）。
    expect(WebDavStore.loadConfig()!.password, 'old-pw', reason: '会话密码兜底不丢失');
  });

  test('断开连接清掉一切凭据', () async {
    await WebDavStore.saveConfig(config(password: 'gone'));
    await WebDavStore.clearConfig();
    expect(WebDavStore.loadConfig(), isNull);
    expect(SecureStore.read(SecureStore.webdavPassword), isNull);
  });

  test('断开连接：钥匙串删除失败要如实返回 false，但配置仍然清掉', () async {
    await WebDavStore.saveConfig(config(password: 'x'));
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
    });

    final cleared = await WebDavStore.clearConfig();
    expect(cleared, isFalse, reason: '持久层删除失败不能报告成功');
    expect(WebDavStore.loadConfig(), isNull, reason: '配置仍然要断开');
  });

  test('关掉记住密码但旧密码清不掉：saveConfig 要标记清理失败', () async {
    await WebDavStore.saveConfig(config(password: 'old-pw', remember: true));
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => null);
    });

    await WebDavStore.saveConfig(config(password: '', remember: false));
    expect(WebDavStore.lastCredentialCleanupFailed, isTrue);
  });

  test('旧版本明文配置自动迁移：密码进安全存储、JSON 清空', () async {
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
    expect(raw.contains('legacy-pw'), isFalse);
    expect(WebDavStore.loadConfig()!.password, 'legacy-pw');
  });

  test('旧版本未记住密码的配置迁移后不再保留密码', () async {
    final legacy = jsonEncode({
      'scheme': 'https',
      'host': 'example.com',
      'port': 8443,
      'rootPath': '/dav',
      'username': 'user',
      'password': 'not-remembered',
      'rememberPassword': false,
    });
    await SPUtils.prefs?.setString('webdav_config', legacy);
    await WebDavStore.migrateLegacyPassword();
    expect(WebDavStore.loadConfig()!.password, '');
    expect(SecureStore.read(SecureStore.webdavPassword), isNull);
  });

  test('存储里的配置非法时当作未配置，不让 Uri 构造在运行期炸', () async {
    await SPUtils.prefs?.setString('webdav_config', jsonEncode({
      'scheme': 'https',
      'host': 'bad host',
      'port': 99999,
      'rootPath': '/dav',
      'username': 'u',
      'password': '',
      'rememberPassword': false,
    }));
    expect(WebDavStore.loadConfig(), isNull);

    // 可修正的旧数据：根路径里的点段在加载时规范化，而不是拒绝。
    await SPUtils.prefs?.setString('webdav_config', jsonEncode({
      'scheme': 'https',
      'host': 'example.com',
      'port': 8443,
      'rootPath': '/dav/../private',
      'username': 'u',
      'password': '',
      'rememberPassword': false,
    }));
    expect(WebDavStore.loadConfig()?.rootPath, '/dav/private');
  });

  test('配置变化会通知（首屏网关据此切换书架/配置页）', () async {
    var notified = 0;
    void listener() => notified++;
    WebDavStore.revision.addListener(listener);
    addTearDown(() => WebDavStore.revision.removeListener(listener));
    await WebDavStore.saveConfig(config(password: 'x'));
    await WebDavStore.clearConfig();
    expect(notified, 2);
  });

  test('保存配置：通知到达时配置已经落盘可读（首次配置不会停在配置页）', () async {
    WebDavConfig? seen;
    void listener() => seen = WebDavStore.loadConfig();
    WebDavStore.revision.addListener(listener);
    addTearDown(() => WebDavStore.revision.removeListener(listener));
    await WebDavStore.saveConfig(config(password: ''));
    expect(seen, isNotNull, reason: '收到通知时必须能读到新配置');
    expect(seen!.host, 'example.com');
    expect(seen!.port, 8443);
  });

  test('断开连接：通知到达时配置已经删除（不会闪回旧书架）', () async {
    await WebDavStore.saveConfig(config(password: ''));
    var configDuringNotify = true;
    void listener() => configDuringNotify = WebDavStore.loadConfig() != null;
    WebDavStore.revision.addListener(listener);
    addTearDown(() => WebDavStore.revision.removeListener(listener));
    await WebDavStore.clearConfig();
    expect(configDuringNotify, isFalse);
  });

  group('置顶的书 + 听完列表', () {
    test('收藏/取消/顺序：最新收藏的在前，互不影响别的书', () async {
      expect(WebDavStore.loadFavorites(), isEmpty);
      expect(WebDavStore.toggleFavorite('/dav/a'), isTrue);
      expect(WebDavStore.toggleFavorite('/dav/b'), isTrue);
      expect(WebDavStore.loadFavorites(), ['/dav/b', '/dav/a'], reason: '最新收藏的在前');
      expect(WebDavStore.toggleFavorite('/dav/a'), isFalse, reason: '再点一次=取消');
      expect(WebDavStore.loadFavorites(), ['/dav/b']);
      expect(WebDavStore.toggleFavorite('/dav/a'), isTrue);
      expect(WebDavStore.loadFavorites(), ['/dav/a', '/dav/b']);
    });

    test('收藏数据坏了不炸：当没有', () async {
      await SPUtils.prefs?.setString('webdav_favorites', '{oops');
      expect(WebDavStore.loadFavorites(), isEmpty);
    });

    test('loadAllProgress：按更新时间新的在前，最后一集听到结尾的算听完', () async {
      // 「听完」是按进度算出来的：最后一集 + 位置到结尾（容差 2 秒）。
      await SPUtils.prefs?.setString('webdav_progress_/dav/旧', jsonEncode({
        'bookPath': '/dav/旧',
        'fileIndex': 0,
        'fileName': '01.mp3',
        'filePath': '01.mp3',
        'positionInFile': 60.0,
        'fileDuration': 600.0,
        'fileCount': 3,
        'updatedAt': '2026-12-01T10:00:00.000',
      }));
      await SPUtils.prefs?.setString('webdav_progress_/dav/新', jsonEncode({
        'bookPath': '/dav/新',
        'fileIndex': 2,
        'fileName': '03.mp3',
        'filePath': '03.mp3',
        'positionInFile': 599.0,
        'fileDuration': 600.0,
        'fileCount': 3,
        'updatedAt': '2026-12-12T10:00:00.000',
      }));
      // 别的键不混进来
      await SPUtils.prefs?.setString('webdav_meta_x', 'junk');
      final all = WebDavStore.loadAllProgress();
      expect(all.map((p) => p.bookPath), ['/dav/新', '/dav/旧']);
      final finished = all.where((p) => p.isFinished).toList();
      expect(finished, hasLength(1));
      expect(finished.single.bookPath, '/dav/新');
    });
  });
}
