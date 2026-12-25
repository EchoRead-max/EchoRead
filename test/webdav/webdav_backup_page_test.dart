import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_backup_page.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 备份页：备份按钮真的把数据写到传输层并记住时间；恢复按钮读到服务器备份、
/// 确认后合并进本地。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );
  final scope = WebDavApi(config).scopeKey;

  late _FakeTransport transport;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': false,
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    ToastUtils.enabled = false;
    transport = _FakeTransport();
    WebDavProgressBackup.transport = transport;
  });

  tearDown(() async {
    ToastUtils.enabled = true;
    WebDavProgressBackup.resetForTesting();
  });

  Future<void> openPage(WidgetTester tester) async {
    await tester.pumpWidget(GetMaterialApp(
      key: UniqueKey(),
      home: const WebDavBackupPage(),
    ));
    await tester.pump();
  }

  testWidgets('备份写盘异常后按钮不卡死，可再次点击', (tester) async {
    await openPage(tester);
    transport.failPut = true;
    await tester.tap(find.byKey(const ValueKey<String>('backup_now')));
    // 失败路径会短暂显示 busy 指示器；用有限 pump，避免全量并发下
    // pumpAndSettle 等无限动画而超时。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(transport.puts, hasLength(1));

    transport.failPut = false;
    await tester.tap(find.byKey(const ValueKey<String>('backup_now')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(transport.puts, hasLength(2), reason: '异常后 _busy 必须释放，按钮可再次点');
    expect(tester.takeException(), isNull);
  });

  testWidgets('备份：把当前数据写进传输层，时间记下来', (tester) async {
    WebDavStore.saveProgress(const WebDavProgress(
      bookPath: '/甲',
      fileIndex: 0,
      fileName: '01.mp3',
      positionInFile: 30,
      fileDuration: 300,
      fileCount: 5,
      updatedAt: '2026-12-19T08:00:00.000',
    ), scopeKey: scope);
    await WebDavStore.flushWrites();

    await openPage(tester);
    expect(find.byKey(const ValueKey<String>('backup_now')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('backup_now')));
    await tester.pumpAndSettle();

    expect(transport.puts, hasLength(1));
    expect(transport.puts.single.$1, '/echoread-backup.json');
    expect(transport.puts.single.$2, contains('甲'));
    expect(WebDavProgressBackup.lastBackupAt(), isNotNull);
    // toast 的 2 秒消失定时器要走完，不然测试收尾报 pending timer。
    await tester.pump(const Duration(seconds: 3));
    // 进度写盘链必须在本测试的时钟里排干：它跨测试共享，留一条挂在已销毁的
    // 假时钟 zone 上，后面所有测试的写盘都会死锁。
    await WebDavStore.flushWrites();
    expect(tester.takeException(), isNull);
  });

  testWidgets('恢复：服务器上没有备份就提示，不动本地', (tester) async {
    await openPage(tester);
    await tester.tap(find.byKey(const ValueKey<String>('backup_restore')));
    await tester.pumpAndSettle();

    // 契约：没有备份 → 不弹确认框、不动本地数据（toast 在 styled_toast 的全局
    // 状态里，widget 测试里不硬断言它）。
    expect(find.byType(AlertDialog), findsNothing);
    expect(WebDavStore.loadProgress('/远', scopeKey: scope), isNull);
    expect(tester.takeException(), isNull);
  });
}

class _FakeTransport implements WebDavBackupTransport {
  final server = <String, String>{};
  final puts = <(String, String)>[];

  /// 模拟写盘抛异常，验证按钮异常路径不卡死。
  bool failPut = false;

  @override
  Future<bool> put(WebDavConfig config, String path, String body) async {
    puts.add((path, body));
    if (failPut) throw StateError('fake disk failure');
    server[path] = body;
    return true;
  }

  @override
  Future<String?> get(WebDavConfig config, String path) async => server[path];
}
