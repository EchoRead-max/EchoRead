import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_backup_page.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 恢复页流程（独立文件：恢复合并的写盘链和「备份」用例同文件会互相污染）。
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
    transport = _FakeTransport();
    WebDavProgressBackup.transport = transport;
  });

  tearDown(() async {
    WebDavProgressBackup.resetForTesting();
  });

  Future<void> openPage(WidgetTester tester) async {
    await tester.pumpWidget(GetMaterialApp(
      key: UniqueKey(),
      home: const WebDavBackupPage(),
    ));
    await tester.pump();
  }

  testWidgets('恢复：读到服务器备份，确认后合并进本地', (tester) async {
    transport.server['/echoread-backup.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [const WebDavProgress(
        bookPath: '/远',
        fileIndex: 2,
        fileName: '03.mp3',
        positionInFile: 66,
        fileDuration: 300,
        fileCount: 5,
        updatedAt: '2026-12-20T09:00:00.000',
      ).toJson()],
      'favorites': ['/远'],
      'books': <Object>[],
    });

    await openPage(tester);
    await tester.tap(find.byKey(const ValueKey<String>('backup_restore')));
    await tester.pumpAndSettle();

    // 确认弹窗（测试环境没有翻译，.tr 返回 key 本身），点「确定」才动本地。
    expect(find.text('webdav.backup_confirm_title'), findsOneWidget);
    await tester.tap(find.text('webdav.confirm'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));

    // 合并里的进度写盘是异步链：先排干再断言。
    await WebDavStore.flushWrites();
    final got = WebDavStore.loadProgress('/远', scopeKey: scope);
    expect(got, isNotNull, reason: 'progress keys=${SPUtils.prefs?.getKeys().where((k) => '$k'.contains('progress')).toList()}');
    expect(got!.positionInFile, 66);
    expect(WebDavStore.loadFavorites(), contains('/远'));
    expect(tester.takeException(), isNull);
  });

}

class _FakeTransport implements WebDavBackupTransport {
  final server = <String, String>{};
  final puts = <(String, String)>[];

  @override
  Future<bool> put(WebDavConfig config, String path, String body) async {
    puts.add((path, body));
    server[path] = body;
    return true;
  }

  @override
  Future<String?> get(WebDavConfig config, String path) async => server[path];
}
