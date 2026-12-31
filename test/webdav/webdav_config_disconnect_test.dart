import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_config_page.dart' show WebDavConfigPage;
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 断开连接失败时不能提前清掉书架缓存：配置还在本机，用户的书架不能白屏。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureChannel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() async {
    ToastUtils.enabled = false;
    WebDavStore.configRemoveOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (call) async => null);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.clearConfig();
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'example.com',
      port: 0,
      rootPath: '/dav',
      username: 'u',
      password: '',
      rememberPassword: false,
    ));
  });

  tearDown(() {
    ToastUtils.enabled = true;
    WebDavStore.configRemoveOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
  });

  testWidgets('断开配置失败：保留书架扫描缓存与配置，不把用户书架清空', (tester) async {
    final shelf = '{"books":[{"p":"/dav/书","n":"书","s":"书"}]}';
    WebDavStore.saveShelf(shelf);
    WebDavStore.configRemoveOverride = (key) async => false;

    await tester.pumpWidget(GetMaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: WebDavConfigPage(probeOverride: (config) async => null),
    ));
    await tester.pump();

    final disconnectButton = find.text('webdav.disconnect');
    await tester.scrollUntilVisible(disconnectButton, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(disconnectButton);
    await tester.pump();
    await tester.tap(find.text('webdav.disconnect').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(WebDavStore.loadConfig(), isNotNull, reason: '配置删除失败时必须保留配置');
    expect(WebDavStore.loadShelf(), shelf, reason: '配置仍在时不能清掉书架缓存');
  });
}
