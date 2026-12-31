import 'dart:async';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_config_page.dart' show WebDavConfigPage, WebDavUrlParser;
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 配置页「整段粘贴 URL」回归：粘贴即权威——协议/主机/端口/目录全部以粘贴的
/// 地址为准，旧目录（属于上一台服务器）必须被覆盖，不能只填空字段。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 输入框顺序：0=地址栏 1=端口 2=目录 3=用户名 4=密码。
  Finder field(int index) => find.byType(TextField).at(index);

  // flutter_tester 下 InkSparkle 涟漪要异步读 shaders/ink_sparkle.frag，全量并发跑时偶发
  // 「Asset not found」导致用例假失败：测试里关掉墨水涟漪，不影响验证业务逻辑。
  Future<void> pumpPage(WidgetTester tester) =>
      tester.pumpWidget(GetMaterialApp(theme: ThemeData(splashFactory: NoSplash.splashFactory), home: const WebDavConfigPage()));

  testWidgets('粘贴新地址覆盖旧目录：主机/端口/目录全部以粘贴值为准', (tester) async {    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 钥匙串通道 mock 成功：凭据写失败时 store 会故意不写配置（事务设计），
    // 这里只关心「粘贴解析」本身，让配置能正常落盘。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async {
      if (call.method == 'write' || call.method == 'read') return call.method == 'read' ? null : null;
      return null;
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    // 上一台服务器留下的旧目录还在输入框里。
    await tester.enterText(field(2), '/dav');
    // 整段粘贴新地址（带新目录 /audio）。
    await tester.enterText(field(0), 'https://new.example.com/audio');
    await tester.pump();

    await tester.tap(find.text('webdav.save_and_open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // styled_toast 的 2 秒消失定时器挂着会让收尾校验报 pending timer。
    await tester.pump(const Duration(seconds: 3));

    final config = WebDavStore.loadConfig();
    expect(config, isNotNull, reason: '合法配置应已保存（测试环境无钥匙串，密码未入存储属预期）');
    expect(config!.host, 'new.example.com');
    expect(config.port, 0, reason: '未带端口按 store 语义记 0=协议默认端口');
    expect(config.rootPath, '/audio', reason: '旧目录 /dav 必须被粘贴值 /audio 覆盖');
  });

  testWidgets('粘贴带查询参数的地址：整段拒绝，不改表单也不落盘', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'https://new.example.com/audio?token=abc');
    await tester.pump();

    await tester.tap(find.text('webdav.save_and_open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // styled_toast 的 2 秒消失定时器挂着会让收尾校验报 pending timer。
    await tester.pump(const Duration(seconds: 3));

    expect(WebDavStore.loadConfig(), isNull, reason: '带查询参数的粘贴应被拒绝，什么都不能保存');
  });

  testWidgets('粘贴到另一台服务器：旧账号密码必须清空，不能带给新主机', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'old.example.com');
    await tester.enterText(field(3), 'olduser');
    await tester.enterText(field(4), 'oldpass');
    await tester.pump();

    // 整段粘贴新服务器地址（不带账号）。
    await tester.enterText(field(0), 'https://new.example.com/dav');
    await tester.tap(find.text('webdav.save_and_open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), 'new.example.com');
    expect(textOf(2), '/dav');
    expect(textOf(3), isEmpty, reason: '换服务器后旧用户名不能保留');
    expect(textOf(4), isEmpty, reason: '换服务器后旧密码不能保留');
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('同一台服务器粘贴 URL：保留已填的账号密码', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'old.example.com');
    await tester.enterText(field(3), 'olduser');
    await tester.enterText(field(4), 'oldpass');
    await tester.pump();

    await tester.enterText(field(0), 'https://old.example.com/dav');
    await tester.tap(find.text('webdav.save_and_open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(3), 'olduser', reason: '同一台服务器不必重输用户名');
    expect(textOf(4), 'oldpass', reason: '同一台服务器不必重输密码');
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('粘贴整段 URL 即时拆分端口与根路径，无需先点测试连接', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'http://192.168.1.10:8080/audiobooks');
    await tester.pump();

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), '192.168.1.10', reason: '地址栏即时变成纯主机');
    expect(textOf(1), '8080', reason: '端口即时拆出，不必先点测试连接');
    expect(textOf(2), '/audiobooks', reason: '根路径即时拆出');
  });

  testWidgets('输入 host:port/path（无协议）即时拆分，协议沿用当前选择', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'nas.local:5005/dav');
    await tester.pump();

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), 'nas.local');
    expect(textOf(1), '5005');
    expect(textOf(2), '/dav');
  });

  testWidgets('逐字符输入 host:port/path 不拆分：后续按键不会拼进主机框', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    const target = 'example.com:8080/dav';
    for (var i = 1; i <= target.length; i++) {
      await tester.enterText(field(0), target.substring(0, i));
      await tester.pump();
    }

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), target, reason: '逐字输入期间地址栏不能被抢占拆分');
    expect(textOf(1), isEmpty, reason: '端口不该在输入过程中被拆走');
    expect(textOf(2), isEmpty, reason: '路径不该在输入过程中被拆走');
  });

  testWidgets('同一台服务器粘贴带端口/路径的地址：已填账号密码必须保留', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'nas.local');
    await tester.enterText(field(3), 'nasuser');
    await tester.enterText(field(4), 'nasp@ss:1');
    await tester.pump();

    // 整段插入（粘贴语义）：主机没变，只是带了端口和目录。
    await tester.enterText(field(0), 'nas.local:5005/dav');
    await tester.pump();

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), 'nas.local');
    expect(textOf(1), '5005');
    expect(textOf(2), '/dav');
    expect(textOf(3), 'nasuser', reason: '同一台服务器不能误判成换主机');
    expect(textOf(4), 'nasp@ss:1', reason: '同一台服务器不能误清密码');
  });

  testWidgets('静默探测晚返回：不覆盖用户刚点的「测试连接」结果', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'dav.example.com',
      port: 8443,
      rootPath: '/dav',
      username: 'u',
      password: '',
      rememberPassword: false,
    ));

    final pendingProbe = Completer<String?>();
    var calls = 0;
    await tester.pumpWidget(GetMaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: WebDavConfigPage(probeOverride: (config) {
        calls++;
        // 第一次是进页面的静默探测（挂起直到测试手动放行）；之后是「测试连接」。
        if (calls == 1) return pendingProbe.future;
        return Future<String?>.value(null);
      }),
    ));
    await tester.pump();

    await tester.tap(find.text('webdav.test_connection'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget, reason: '测试连接成功应显示在线');

    // 慢探测以旧配置返回失败：不能把刚测出来的「在线」改成「离线」。
    pendingProbe.complete('offline');
    await tester.pump();
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    expect(find.byIcon(Icons.error_outline_rounded), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('探测期间改了密码：旧的探测结果不能标「在线」', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'dav.example.com',
      port: 8443,
      rootPath: '/dav',
      username: 'u',
      password: '',
      rememberPassword: false,
    ));

    final pendingProbe = Completer<String?>();
    await tester.pumpWidget(GetMaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: WebDavConfigPage(probeOverride: (config) => pendingProbe.future),
    ));
    await tester.pump();

    await tester.enterText(field(4), 'new-secret');
    await tester.pump();

    pendingProbe.complete(null);
    await tester.pump();
    expect(find.byIcon(Icons.check_circle_rounded), findsNothing, reason: '密码已改，旧密码探测成功不代表在线');
    expect(find.byIcon(Icons.help_outline_rounded), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('粘贴更短地址替换长旧文本：也要即时拆分', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();
    await pumpPage(tester);
    await tester.pump();

    await tester.enterText(field(0), 'https://very-long-subdomain.example.com/audiobooks');
    await tester.pump();
    // 整段替换成更短的文本：长度是变小的，但仍然要拆。
    await tester.enterText(field(0), 'nas.local:5005/dav');
    await tester.pump();

    String textOf(int index) => tester.widget<TextField>(field(index)).controller!.text;
    expect(textOf(0), 'nas.local');
    expect(textOf(1), '5005');
    expect(textOf(2), '/dav');
  });

  testWidgets('测试连接期间改了表单：结果不再标成在线/离线', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (call) async => null);
    SPUtils.prefs = await SharedPreferences.getInstance();

    final gate = Completer<String?>();
    await tester.pumpWidget(GetMaterialApp(
      theme: ThemeData(splashFactory: NoSplash.splashFactory),
      home: WebDavConfigPage(probeOverride: (config) => gate.future),
    ));
    await tester.pump();

    await tester.enterText(field(0), 'dav.example.com');
    await tester.enterText(field(1), '8443');
    await tester.pump();

    await tester.tap(find.text('webdav.test_connection'));
    await tester.pump();
    expect(find.byIcon(Icons.sync_rounded), findsOneWidget, reason: '测试中');

    // 测试还没回来，用户改了端口。
    await tester.enterText(field(1), '9443');
    await tester.pump();

    gate.complete(null);
    await tester.pump();

    expect(find.byIcon(Icons.check_circle_rounded), findsNothing,
        reason: '被测的是旧端口，不能拿它的结果标当前表单在线');
    expect(find.byIcon(Icons.help_outline_rounded), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  group('WebDavUrlParser', () {
    test('完整 URL：协议/主机/端口/目录/账号全部识别', () {
      final m = WebDavUrlParser.parse('https://u:p@dav.example.com:8443/a%20b');
      expect(m.matched, isTrue);
      expect(m.scheme, 'https');
      expect(m.host, 'dav.example.com');
      expect(m.port, '8443');
      expect(m.rootPath, '/a b');
      expect(m.username, 'u');
      expect(m.password, 'p');
      expect(m.hasUserInfo, isTrue);
    });

    test('无协议带端口/路径：沿用传入协议，不擅自切换', () {
      final m = WebDavUrlParser.parse('192.168.1.10:8080/dav', fallbackScheme: 'http');
      expect(m.matched, isTrue);
      expect(m.scheme, 'http');
      expect(m.host, '192.168.1.10');
      expect(m.port, '8080');
      expect(m.rootPath, '/dav');
    });

    test('纯主机名视为未输完，不拆分不误判', () {
      final m = WebDavUrlParser.parse('192.168.1.10');
      expect(m.matched, isFalse);
      expect(m.rejected, isNull);
    });

    test('IPv6 带端口可识别', () {
      final m = WebDavUrlParser.parse('https://[::1]:8080/dav');
      expect(m.matched, isTrue);
      expect(m.host, '::1');
      expect(m.port, '8080');
    });

    test('非 HTTP(S) 协议与带查询参数明确拒绝', () {
      expect(WebDavUrlParser.parse('ftp://example.com/dav').rejected, 'webdav.paste_bad_scheme');
      expect(WebDavUrlParser.parse('https://example.com/dav?token=x').rejected, 'webdav.paste_has_query');
      expect(WebDavUrlParser.parse('example.com/dav?x=1').rejected, 'webdav.paste_has_query');
    });

    test('账号密码按百分号解码：%40/%3A 不会变成字面量，也不会拆错用户名', () {
      final m = WebDavUrlParser.parse('https://us%3Aer:p%40ss@host.example.com/dav');
      expect(m.username, 'us:er', reason: '账号里的 %3A 要解码，且不能当成用户名/密码分隔符');
      expect(m.password, 'p@ss');
      expect(m.hasUserInfo, isTrue);
    });

    test('只带密码（无用户名）：密码要导入且如实标记', () {
      final m = WebDavUrlParser.parse('https://:secret@host.example.com/dav');
      expect(m.username, isNull);
      expect(m.password, 'secret');
      expect(m.hasUserInfo, isTrue);
    });
  });

  group('WebDavConfig.baseUrl', () {
    test('IPv6 主机拼地址必须带方括号', () {
      const config = WebDavConfig(
        scheme: WebDavConfig.schemeHttps,
        host: '::1',
        port: 8080,
        rootPath: '/dav',
        username: '',
        password: '',
        rememberPassword: false,
      );
      expect(config.baseUrl, 'https://[::1]:8080/dav');
      expect(config.displayHost, '[::1]:8080');
      expect(config.uriFor('a b.mp3').toString(), 'https://[::1]:8080/dav/a%20b.mp3');
    });
  });
}
