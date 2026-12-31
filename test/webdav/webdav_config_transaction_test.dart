import 'dart:convert';

import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 配置/凭据保存事务回归（T031/T032/T033，D14）：
/// * 成功保存新密码；配置角色只留空串；
/// * 配置写失败：安全存储 + 会话密码回滚到旧值，旧服务器仍可用；
/// * 凭据写失败：不写配置；
/// * 删除配置失败：保留旧配置/旧会话/旧密码，不假装已断开；
/// * 换服务器不会把上一台的密码带给新服务器，也不会把新密码带回旧服务器。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  var secureWriteOk = true;

  WebDavConfig config({
    String host = 'a.example.com',
    String password = '',
    bool remember = true,
  }) =>
      WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: host,
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: password,
        rememberPassword: remember,
      );

  void mockSecureChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async {
      if (call.method == 'write' && !secureWriteOk) {
        throw PlatformException(code: 'secure_write_failed');
      }
      return null;
    });
  }

  setUp(() async {
    secureWriteOk = true;
    WebDavStore.configWriteOverride = null;
    WebDavStore.configRemoveOverride = null;
    mockSecureChannel();
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.clearConfig();
    await SecureStore.delete(SecureStore.webdavPassword);
  });

  tearDown(() {
    WebDavStore.configWriteOverride = null;
    WebDavStore.configRemoveOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
  });

  test('成功保存新密码：凭据进安全存储，配置 JSON 不含明文，revision 递增', () async {
    final before = WebDavStore.revision.value;
    final stored = await WebDavStore.saveConfig(config(password: 'secret-a'));
    expect(stored, isTrue);
    expect(SecureStore.read(SecureStore.webdavPassword), 'secret-a');
    expect(SPUtils.prefs!.getString('webdav_config')!.contains('secret-a'), isFalse);
    final loaded = WebDavStore.loadConfig()!;
    expect(loaded.host, 'a.example.com');
    expect(loaded.password, 'secret-a');
    expect(WebDavStore.revision.value, greaterThan(before));
    expect(WebDavStore.lastConfigWriteFailed, isFalse);
    expect(WebDavStore.lastCredentialCleanupFailed, isFalse);
  });

  test('配置写失败：恢复旧凭据与会话密码，旧服务器仍可用，revision 不递增', () async {
    await WebDavStore.saveConfig(config(password: 'pw-a'));
    final before = WebDavStore.revision.value;

    WebDavStore.configWriteOverride = (key, value) async => false;
    final stored = await WebDavStore.saveConfig(config(host: 'b.example.com', password: 'pw-b'));

    expect(stored, isFalse);
    expect(WebDavStore.lastConfigWriteFailed, isTrue);
    expect(WebDavStore.revision.value, before, reason: '配置未落盘不能递增 revision');
    final loaded = WebDavStore.loadConfig()!;
    expect(loaded.host, 'a.example.com', reason: '旧配置必须保留');
    expect(loaded.password, 'pw-a', reason: '旧服务器不能拿到新密码');
    expect(SecureStore.read(SecureStore.webdavPassword), 'pw-a', reason: '安全存储要回滚');
    expect(SPUtils.prefs!.getString('webdav_config')!.contains('pw-b'), isFalse);
  });

  test('凭据写失败：不写配置，旧配置/旧密码保持不变', () async {
    await WebDavStore.saveConfig(config(password: 'pw-a'));
    final before = WebDavStore.revision.value;
    secureWriteOk = false;

    final stored = await WebDavStore.saveConfig(config(host: 'b.example.com', password: 'pw-b'));
    expect(stored, isFalse);
    expect(WebDavStore.lastConfigWriteFailed, isTrue);
    expect(WebDavStore.revision.value, before);
    final loaded = WebDavStore.loadConfig()!;
    expect(loaded.host, 'a.example.com', reason: '凭据没写成功时不能写新配置');
    expect(loaded.password, 'pw-a', reason: '回滚到旧密码');
    expect(SecureStore.read(SecureStore.webdavPassword), 'pw-a');
  });

  test('删除配置失败：保留旧会话与旧密码，不能假装已断开', () async {
    await WebDavStore.saveConfig(config(password: 'pw-a'));
    final before = WebDavStore.revision.value;
    WebDavStore.configRemoveOverride = (key) async => false;

    final cleared = await WebDavStore.clearConfig();
    expect(cleared, isFalse);
    expect(WebDavStore.lastConfigDeleteFailed, isTrue);
    expect(WebDavStore.lastCredentialCleanupFailed, isFalse);
    expect(WebDavStore.revision.value, before, reason: '断开失败不能通知界面');
    final loaded = WebDavStore.loadConfig()!;
    expect(loaded.host, 'a.example.com');
    expect(loaded.password, 'pw-a', reason: '配置删除失败时旧会话密码必须保留');
    expect(SecureStore.read(SecureStore.webdavPassword), 'pw-a');
  });

  test('断开成功：先删配置，再清安全存储与会话密码', () async {
    await WebDavStore.saveConfig(config(password: 'pw-a'));
    final before = WebDavStore.revision.value;
    final cleared = await WebDavStore.clearConfig();
    expect(cleared, isTrue);
    expect(WebDavStore.loadConfig(), isNull);
    expect(SecureStore.read(SecureStore.webdavPassword), isNull);
    expect(WebDavStore.revision.value, greaterThan(before));
    expect(WebDavStore.lastConfigDeleteFailed, isFalse);
  });

  test('换服务器不串密码：B 不拿 A 的密码，A 也不拿 B 的密码', () async {
    await WebDavStore.saveConfig(config(password: 'pw-a'));
    await WebDavStore.saveConfig(config(host: 'b.example.com', password: 'pw-b'));
    expect(WebDavStore.loadConfig()!.password, 'pw-b');

    // 切回 A、且不填密码：绝不能把 B 的密码带回来。
    final stored = await WebDavStore.saveConfig(config(password: '', remember: false));
    expect(stored, isTrue);
    final loadedA = WebDavStore.loadConfig()!;
    expect(loadedA.host, 'a.example.com');
    expect(loadedA.password, isEmpty);
    expect(SecureStore.read(SecureStore.webdavPassword), isNull);
    // 配置 JSON 里始终没有明文密码。
    final raw = SPUtils.prefs!.getString('webdav_config')!;
    expect(raw.contains('pw-a'), isFalse);
    expect(raw.contains('pw-b'), isFalse);
    expect(jsonDecode(raw)['rememberPassword'], isFalse);
  });
}
