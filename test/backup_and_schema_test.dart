import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/local_backup.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机备份 round-trip + 缓存版本失效：
/// - 导出包含进度/置顶/服务器配置；includeSecrets=false 时不含密码明文
/// - 导入走服务器备份同一条 merge 链 + 配置重建（密码进 Keychain 链路）
/// - WebDAV/百度 缓存代数升级 → 清空对应缓存树并记新版本
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Keychain mock：SecureStore 的密码链路（saveConfig/导出读取）都走它。
  final secureStorage = <String, String>{};
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    secureStorage.clear();
    SecureStore.resetCacheForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'read':
          return secureStorage[args?['key'] as String?];
        case 'write':
          secureStorage[args?['key'] as String? ?? ''] = args?['value'] as String? ?? '';
          return null;
        case 'delete':
          secureStorage.remove(args?['key'] as String?);
          return null;
        case 'readAll':
          return Map<String, String>.of(secureStorage);
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), null);
  });

  test('本机备份 round-trip：进度/配置恢复，includeSecrets=false 不含密码', () async {
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: 'http', host: 'nas.lan', port: 5005, rootPath: '/dav',
      username: 'boss', password: 'S3cret!', rememberPassword: true,
    ));
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: '/dav/书一', fileIndex: 2, fileName: '03.mp3',
        filePath: '/dav/书一/03.mp3', positionInFile: 120, fileDuration: 600,
        fileCount: 10, partialList: false,
        updatedAt: '2026-12-24T10:00:00.000',
      ),
    );
    // saveConfig/saveProgress 是异步 FIFO 链（含 Keychain 写）：等落盘。
    await WebDavStore.flushWrites();
    await Future<void>.delayed(const Duration(milliseconds: 100));


    // 含密码导出 → 文件里有明文密码（用户被提示过）
    final withSecrets = await LocalBackup.build(includeSecrets: true);
    expect(jsonEncode(withSecrets), contains('S3cret!'));
    expect(withSecrets['config'], isNotNull);
    expect(withSecrets['kind'], 'echoread-local-backup');

    // 不含密码导出 → 密码绝不出现在导出内容里
    final withoutSecrets = await LocalBackup.build(includeSecrets: false);
    expect(jsonEncode(withoutSecrets), isNot(contains('S3cret!')));

    // 清掉本地状态模拟换机 → 导入恢复
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // setMockInitialValues 只换新实例的底层存储：必须重新取实例，否则
    // SPUtils.prefs 仍指向带旧进度/旧配置的实例，测不出换机场景。
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: 'http', host: 'placeholder', port: 80, rootPath: '/',
      username: 'x', password: '', rememberPassword: false,
    ));
    final r = await LocalBackup.restore(withSecrets);
    expect(r.progressApplied, 1, reason: '进度走服务器备份同一条 merge 链');
    expect(r.configRestored, isTrue);
    final cfg = WebDavStore.loadConfig();
    expect(cfg?.host, 'nas.lan');
    expect(cfg?.username, 'boss');
    // 密码恢复进配置对象（落 Keychain 的链路走 saveConfig）
    expect(cfg?.password, 'S3cret!');
    // 进度必须落在恢复后的书库 scope：先合并后恢复配置会把进度写进旧/空 scope。
    expect(WebDavStore.loadProgress('/dav/书一')?.fileIndex, 2,
        reason: '换机导入后进度要在新书库下可见');

    // 同一账号再导一次「不含密码」的备份：不能把本机已存的密码清掉。
    final r2 = await LocalBackup.restore(withoutSecrets);
    expect(r2.configRestored, isTrue);
    expect(WebDavStore.loadConfig()?.password, 'S3cret!',
        reason: '不含密码的备份导回同一账号，本机已存密码应保留');
  });

  test('IPv6 服务器：不含密码的备份导回同一账号仍保留密码', () async {
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: 'https',
      host: '::1',
      port: 8443,
      rootPath: '/dav',
      username: 'boss',
      password: 'S3cret!',
      rememberPassword: true,
    ));
    await WebDavStore.flushWrites();

    final withoutSecrets = await LocalBackup.build(includeSecrets: false);
    expect(jsonEncode(withoutSecrets), isNot(contains('S3cret!')));

    final r = await LocalBackup.restore(withoutSecrets);
    expect(r.configRestored, isTrue);
    expect(WebDavStore.loadConfig()?.host, '::1');
    expect(WebDavStore.loadConfig()?.password, 'S3cret!',
        reason: 'IPv6 的 displayHost 带方括号，同一账号不能被误判成换了服务器');
  });

  test('备份带配置但配置恢复失败（安全存储写不进）：不合并进度，防进度串到另一台服务器', () async {
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: 'http', host: 'nas.lan', port: 5005, rootPath: '/dav',
      username: 'boss', password: 'S3cret!', rememberPassword: true,
    ));
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: '/dav/书一', fileIndex: 2, fileName: '03.mp3',
        filePath: '/dav/书一/03.mp3', positionInFile: 120, fileDuration: 600,
        fileCount: 10, partialList: false,
        updatedAt: '2026-12-24T10:00:00.000',
      ),
    );
    await WebDavStore.flushWrites();
    final backup = await LocalBackup.build(includeSecrets: true);

    // 换机：本地状态清空。
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    SecureStore.resetCacheForTesting();

    // 钥匙串写不进：saveConfig 会返回 false。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (call) async {
      if (call.method == 'write') {
        throw PlatformException(code: 'write-failed');
      }
      if (call.method == 'read') return null;
      return null;
    });

    final r = await LocalBackup.restore(backup);
    expect(r.configFailed, isTrue, reason: '配置没保存成功要如实标记');
    expect(r.configRestored, isFalse);
    expect(r.progressApplied, 0, reason: '配置未恢复时不能把进度合入当前（另一台服务器）书库');
    expect(WebDavStore.loadProgress('/dav/书一'), isNull, reason: '进度不能串库');
  });

  test('WebDAV 缓存代数升级 → 清音频缓存并记新版本', () async {
    final temp = await Directory.systemTemp.createTemp('wdav_schema_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}cache';
    // 与 cacheRoot() 一致：override 下还有 webdav_cache 段。
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory('${root.path}${Platform.pathSeparator}00aa_旧书');
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(List.filled(100, 0));
    // 封面目录与缓存代数无关：升级清音频缓存时必须保留（重刮要花配额）。
    final covers = Directory('${root.path}${Platform.pathSeparator}webdav_covers');
    await covers.create(recursive: true);
    final coverFile = File('${covers.path}${Platform.pathSeparator}cover_a.jpg');
    await coverFile.writeAsBytes(List.filled(10, 1));

    // 模拟旧代数：把 SP 里的版本号改小
    final prefs = SPUtils.prefs!;
    await prefs.setInt('webdav_cache_schema_v', WebDavCacheManager.cacheSchemaVersion - 1);
    await WebDavCacheManager.invalidateOnSchemaChange();
    expect(await dir.exists(), isFalse, reason: '代数升级要清掉音频缓存树');
    expect(await coverFile.exists(), isTrue, reason: '封面目录不在清理范围内');
    expect(prefs.getInt('webdav_cache_schema_v'), WebDavCacheManager.cacheSchemaVersion);

    // 同代数：不清
    await dir.create(recursive: true);
    await WebDavCacheManager.invalidateOnSchemaChange();
    expect(await dir.exists(), isTrue, reason: '同代数不动缓存');
    WebDavCacheManager.cacheRootOverride = null;
  });

  test('百度缓存代数升级 → 清百度缓存树', () async {
    final temp = await Directory.systemTemp.createTemp('baidu_schema_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    await BaiduCacheManager.instance.debugInitForTesting(temp.path);
    final dir = Directory(
        '${temp.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听')}');
    await dir.create(recursive: true);
    await File('${dir.path}${Platform.pathSeparator}01.mp3').writeAsBytes(List.filled(50, 0));

    final prefs = SPUtils.prefs!;
    await prefs.setInt('baidu_cache_schema_v', BaiduCacheManager.cacheSchemaVersion - 1);
    await BaiduCacheManager.instance.invalidateOnSchemaChange();
    expect(prefs.getInt('baidu_cache_schema_v'), BaiduCacheManager.cacheSchemaVersion);
    final exists = await dir.exists();
    expect(exists, isFalse, reason: '代数升级清百度缓存树');
  });

  test('首次引入缓存代数键：存量 WebDAV 缓存保留，只记账', () async {
    final temp = await Directory.systemTemp.createTemp('wdav_schema_first_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}cache';
    final root = await WebDavCacheManager.cacheRoot();
    final dir = Directory('${root.path}${Platform.pathSeparator}00aa_存量书');
    await dir.create(recursive: true);
    final prefs = SPUtils.prefs!;
    await prefs.remove('webdav_cache_schema_v');
    await WebDavCacheManager.invalidateOnSchemaChange();
    expect(await dir.exists(), isTrue, reason: '升级首启不能清掉已下载的离线缓存');
    expect(prefs.getInt('webdav_cache_schema_v'), WebDavCacheManager.cacheSchemaVersion);
    WebDavCacheManager.cacheRootOverride = null;
  });

  test('首次引入缓存代数键：存量百度缓存保留，只记账', () async {
    final temp = await Directory.systemTemp.createTemp('baidu_schema_first_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    await BaiduCacheManager.instance.debugInitForTesting(temp.path);
    final dir = Directory('${temp.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听')}');
    await dir.create(recursive: true);
    final prefs = SPUtils.prefs!;
    await prefs.remove('baidu_cache_schema_v');
    await BaiduCacheManager.instance.invalidateOnSchemaChange();
    expect(await dir.exists(), isTrue, reason: '升级首启不能清掉已下载的离线缓存');
    expect(prefs.getInt('baidu_cache_schema_v'), BaiduCacheManager.cacheSchemaVersion);
  });
}
