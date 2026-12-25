import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/local_backup.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本地备份「同一账号」判定：IPv6 服务器必须用带方括号的 displayHost 对比，
/// 否则裸 `$host:$port` 与 `[::1]:port` 不相等，会把不含密码的备份导回同一台
/// IPv6 服务器时误判成「换了服务器」而清空本机已存密码。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final secureStorage = <String, String>{};
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    secureStorage.clear();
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

  test('IPv6 同一账号导回不含密码备份：保留本机已存密码', () async {
    const cfg = WebDavConfig(
      scheme: 'https', host: '2001:db8::1', port: 8443, rootPath: '/dav',
      username: 'boss', password: 'Secret6', rememberPassword: true,
    );
    await WebDavStore.saveConfig(cfg);
    await WebDavStore.flushWrites();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final withoutSecrets = await LocalBackup.build(includeSecrets: false);
    final r = await LocalBackup.restore(withoutSecrets);
    expect(r.configRestored, isTrue);
    expect(WebDavStore.loadConfig()?.password, 'Secret6',
        reason: 'IPv6 同一台服务器不应被 displayHost 括号差异误判成换账号');
    expect(WebDavStore.loadConfig()?.rememberPassword, isTrue);
  });

  test('换另一台 IPv6 服务器：不沿用旧密码', () async {
    const cfg = WebDavConfig(
      scheme: 'https', host: '2001:db8::1', port: 8443, rootPath: '/dav',
      username: 'boss', password: 'Secret6', rememberPassword: true,
    );
    await WebDavStore.saveConfig(cfg);
    await WebDavStore.flushWrites();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final withoutSecrets = await LocalBackup.build(includeSecrets: false);
    // 改配置里的目标地址到另一台 IPv6 主机，模拟用户导入别的服务器的备份。
    final other = <String, dynamic>{
      ...withoutSecrets,
      'config': <String, dynamic>{
        ...(withoutSecrets['config'] as Map<String, dynamic>),
        'host': '2001:db8::2',
      },
    };
    final r = await LocalBackup.restore(other);
    expect(r.configRestored, isTrue);
    expect(WebDavStore.loadConfig()?.host, '2001:db8::2');
    expect(WebDavStore.loadConfig()?.password, '',
        reason: '换了服务器绝不能把旧密码发给新地址');
  });
}
