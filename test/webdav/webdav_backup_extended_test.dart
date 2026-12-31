import 'dart:convert';

import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_backup_page.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 扩展备份：书签 + 删除墓碑 + 跳过设置入备份与合并、多设备独立备份文件互不覆盖。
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

  late _MemTransport transport;

  WebDavBookmark mark(String book, String file, int minute, {double pos = 42}) => WebDavBookmark(
        bookPath: book,
        filePath: file,
        fileIndex: 0,
        positionSeconds: pos,
        label: '书签',
        episodeTitle: file,
        createdAt: DateTime(2026, 12, 20, 10, minute),
      );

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
    WebDavPrefs.setAutoBackup(true);
    WebDavProgressBackup.resetForTesting();
    transport = _MemTransport();
    WebDavProgressBackup.transport = transport;
  });

  tearDown(() {
    WebDavProgressBackup.resetForTesting();
  });

  test('dump/parse 带上书签、删除墓碑与跳过设置；旧版 v:1 无新字段照常解析', () async {
    WebDavBookmarks.add(mark('/甲', '01.mp3', 1), scopeKey: scope);
    final removed = mark('/甲', '02.mp3', 2);
    WebDavBookmarks.add(removed, scopeKey: scope);
    WebDavBookmarks.remove('/甲', removed, scopeKey: scope);
    WebDavStore.saveSkip('/甲', const WebDavSkipSettings(introEnabled: true, introSeconds: 15), scopeKey: scope);
    // 只加在索引里、还没产生进度或置顶的书，书签也要能被打包出来。
    WebDavBookmarks.add(mark('/只有书签的书', '01.mp3', 3), scopeKey: scope);
    await WebDavStore.flushWrites();

    final raw = WebDavProgressBackup.dump();
    final data = WebDavProgressBackup.parse(raw)!;
    expect(data.bookmarks.map((b) => b.filePath), containsAll(['01.mp3']));
    expect(data.bookmarks.any((b) => b.bookPath == '/只有书签的书'), isTrue);
    expect(data.bookmarks.any((b) => b.filePath == '02.mp3'), isFalse, reason: '已删书签本身不在备份列表里');
    expect(data.bookmarkTombstones, isNotEmpty, reason: '删除墓碑写进备份，防止别的设备复活');
    expect(data.skipSettings['/甲']?.introSeconds, 15);

    // 旧版 v:1 备份没有这三个字段：正常解析为空集合。
    final legacy = WebDavProgressBackup.parse(jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': <Object>[],
      'favorites': <String>[],
      'books': <Object>[],
    }))!;
    expect(legacy.bookmarks, isEmpty);
    expect(legacy.bookmarkTombstones, isEmpty);
    expect(legacy.skipSettings, isEmpty);
  });

  test('删除墓碑跨设备合并不复活旧书签，删除后新加的书签不受影响', () async {
    final b1 = mark('/甲', '01.mp3', 1);
    WebDavBookmarks.add(b1, scopeKey: scope);
    await WebDavStore.flushWrites();
    // 设备 B 的「旧备份」里还有 b1。
    final oldBackup = WebDavProgressBackup.dump();

    // 本机删掉 b1，产生墓碑。
    WebDavBookmarks.remove('/甲', b1, scopeKey: scope);
    await Future<void>.delayed(Duration.zero);
    expect(WebDavBookmarks.load('/甲', scopeKey: scope), isEmpty);

    // 合并设备 B 的旧备份：b1 不得复活。
    final result = WebDavProgressBackup.merge(WebDavProgressBackup.parse(oldBackup)!);
    await Future<void>.delayed(Duration.zero);
    expect(result.bookmarksAdded, 0);
    expect(WebDavBookmarks.load('/甲', scopeKey: scope), isEmpty, reason: '墓碑挡住旧备份里的已删书签');

    // 用户后来又加了一条新书签（createdAt 不同、键不同），不受旧墓碑影响。
    final b2 = mark('/甲', '01.mp3', 5, pos: 88);
    WebDavBookmarks.add(b2, scopeKey: scope);
    WebDavProgressBackup.merge(WebDavProgressBackup.parse(oldBackup)!);
    await Future<void>.delayed(Duration.zero);
    expect(WebDavBookmarks.load('/甲', scopeKey: scope).map((b) => b.createdAt), [b2.createdAt]);
  });

  test('墓碑随备份同步到另一台设备：另一台本地残留的已删书签会被清掉', () async {
    final b1 = mark('/甲', '01.mp3', 1);
    WebDavBookmarks.add(b1, scopeKey: scope);
    await WebDavStore.flushWrites();
    WebDavBookmarks.remove('/甲', b1, scopeKey: scope);
    final fromA = WebDavProgressBackup.parse(WebDavProgressBackup.dump())!;

    // 模拟设备 B：本地有 b1、没有墓碑（清空墓碑键模拟另一台设备）。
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
    final b1Copy = WebDavBookmark(
      bookPath: b1.bookPath,
      filePath: b1.filePath,
      fileIndex: b1.fileIndex,
      positionSeconds: b1.positionSeconds,
      label: b1.label,
      episodeTitle: b1.episodeTitle,
      createdAt: b1.createdAt,
    );
    WebDavBookmarks.add(b1Copy, scopeKey: scope);
    await Future<void>.delayed(Duration.zero);
    expect(WebDavBookmarks.load('/甲', scopeKey: scope), hasLength(1));

    WebDavProgressBackup.merge(fromA);
    await Future<void>.delayed(Duration.zero);
    expect(WebDavBookmarks.load('/甲', scopeKey: scope), isEmpty, reason: 'A 设备删除过的书签同步到 B 后也被删除');
  });

  test('跳过设置合并只补缺：本地已有设置不被覆盖', () async {
    WebDavStore.saveSkip('/甲', const WebDavSkipSettings(introEnabled: true, introSeconds: 5), scopeKey: scope);
    final data = WebDavProgressBackup.parse(jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': <Object>[],
      'favorites': <String>[],
      'books': <Object>[],
      'skipSettings': {
        '/甲': const WebDavSkipSettings(introEnabled: true, introSeconds: 30).toJson(),
        '/乙': const WebDavSkipSettings(outroEnabled: true, outroSeconds: 20).toJson(),
      },
    }))!;
    final result = WebDavProgressBackup.merge(data);
    expect(result.skipSettingsAdded, 1);
    expect(WebDavStore.loadSkip('/甲', scopeKey: scope)!.introSeconds, 5);
    expect(WebDavStore.loadSkip('/乙', scopeKey: scope)!.outroSeconds, 20);
  });

  test('多设备独立文件备份互不覆盖；restoreFromDevices 汇总各设备进度与书签并容错缺失文件', () async {
    final myId = WebDavProgressBackup.deviceId();
    expect(myId, isNotEmpty);
    expect(WebDavProgressBackup.deviceFileName(), 'echoread-backup-$myId.json');

    // 设备 A（本机）进度 30s + 书签 A。
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: '/书A',
        fileIndex: 0,
        fileName: '01.mp3',
        positionInFile: 30,
        fileDuration: 300,
        fileCount: 2,
        updatedAt: '2026-12-20T08:00:00.000',
      ),
      scopeKey: scope,
    );
    WebDavBookmarks.add(mark('/书A', '01.mp3', 1), scopeKey: scope);
    await WebDavStore.flushWrites();

    final okA = await WebDavProgressBackup.backupToDeviceFile(config);
    expect(okA.ok, isTrue);
    expect(transport.server.containsKey('/echoread-backup-$myId.json'), isTrue);

    // 设备 B 的文件与索引直接放进服务器：与 A 文件名不同、内容互不覆盖。
    const otherId = 'device-b-xyz';
    transport.server['/echoread-backup-$otherId.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-21T09:00:00.000',
      'device': otherId,
      'progress': [
        WebDavProgress(
          bookPath: '/书B',
          fileIndex: 0,
          fileName: '01.mp3',
          positionInFile: 77,
          fileDuration: 300,
          fileCount: 2,
          updatedAt: '2026-12-21T09:00:00.000',
        ).toJson(),
      ],
      'favorites': <String>[],
      'books': <Object>[],
      'bookmarks': [mark('/书B', '01.mp3', 2, pos: 77).toJson()],
    });
    transport.server['/${WebDavProgressBackup.deviceIndexFileName}'] = jsonEncode({
      'devices': [myId, otherId, 'ghost-missing-device'],
    });

    // 本机备份文件内容没有被设备 B 覆盖。
    expect(transport.server['/echoread-backup-$myId.json'], contains('/书A'));

    // 清掉本地数据模拟第三台设备恢复：同时合并 A、B 两台的数据，ghost 文件 404 不报错。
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
    // 保留与生产一致的书库 scope：写入新 prefs 后 WebDavStore.currentScopeKey 相同。

    final restored = await WebDavProgressBackup.restoreFromDevices(config);
    expect(restored, isNotNull);
    await WebDavStore.flushWrites();
    expect(WebDavStore.loadProgress('/书A', scopeKey: scope)?.positionInFile, 30);
    expect(WebDavStore.loadProgress('/书B', scopeKey: scope)?.positionInFile, 77);
    expect(WebDavBookmarks.load('/书A', scopeKey: scope), hasLength(1));
    expect(WebDavBookmarks.load('/书B', scopeKey: scope), hasLength(1));
  });
  test('书签 3 秒防抖同步：连续修改只上传一次本机设备文件，尊重网络策略', () async {
    // 用 fake_async 不方便直接引第三方包，改用短 debounce Duration 实测 Timer 合并。
    WebDavBookmarks.onLocalChange = () => WebDavProgressBackup.scheduleBookmarkSync(debounce: const Duration(milliseconds: 50));
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavBookmarks.add(mark('/防抖', '01.mp3', 1), scopeKey: scope);
    WebDavBookmarks.add(mark('/防抖', '01.mp3', 2), scopeKey: scope);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(transport.puts.where((e) => e.$1.endsWith('.json') && !e.$1.contains('devices')), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final devicePuts = transport.puts.where((e) => e.$1 == '/${WebDavProgressBackup.deviceFileName()}');
    expect(devicePuts.length, 1, reason: '连续两次书签改动在防抖窗口内合并为一次设备快照上传');
    WebDavBookmarks.onLocalChange = null;
  });

  testWidgets('备份页多设备按钮：写本机独立快照与汇总恢复各设备数据', (tester) async {
    ToastUtils.enabled = false;
    addTearDown(() => ToastUtils.enabled = true);
    await tester.runAsync(() async {
      WebDavStore.saveProgress(
        WebDavProgress(
          bookPath: '/设备页甲',
          fileIndex: 0,
          fileName: '01.mp3',
          positionInFile: 15,
          fileDuration: 100,
          fileCount: 1,
          updatedAt: '2026-12-20T08:00:00.000',
        ),
        scopeKey: scope,
      );
      await WebDavStore.flushWrites();
    });
    await tester.pumpWidget(GetMaterialApp(home: const WebDavBackupPage()));
    await tester.pump();

    final nowBtn = find.byKey(const ValueKey<String>('backup_device_now'));
    await tester.ensureVisible(nowBtn);
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(nowBtn);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(transport.server['/echoread-backup-${WebDavProgressBackup.deviceId()}.json'], isNotNull);

      // 往另一台设备文件放一条进度，点汇总恢复后合并进来。
      const otherId = 'otherdev1';
      transport.server['/echoread-backup-$otherId.json'] = jsonEncode({
        'v': 1,
        'at': '2026-12-21T09:00:00.000',
        'progress': [
          WebDavProgress(
            bookPath: '/设备页乙',
            fileIndex: 0,
            fileName: '01.mp3',
            positionInFile: 66,
            fileDuration: 100,
            fileCount: 1,
            updatedAt: '2026-12-21T09:00:00.000',
          ).toJson(),
        ],
        'favorites': <String>[],
        'books': <Object>[],
      });
      transport.server['/${WebDavProgressBackup.deviceIndexFileName}'] = jsonEncode({'devices': [otherId]});
    });
    await tester.pump();

    final restoreBtn = find.byKey(const ValueKey<String>('backup_device_restore'));
    await tester.ensureVisible(restoreBtn);
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(restoreBtn);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await WebDavStore.flushWrites();
      expect(WebDavStore.loadProgress('/设备页乙', scopeKey: scope)?.positionInFile, 66);
    });
    await tester.pump(const Duration(seconds: 3));
    await tester.runAsync(() async => WebDavStore.flushWrites());
    expect(tester.takeException(), isNull);
  });

}


class _MemTransport implements WebDavBackupTransport {
  final server = <String, String>{};
  final puts = <(String, String)>[];

  @override
  Future<bool> put(WebDavConfig config, String path, String body) async {
    puts.add((path, body));
    server[path] = body;
    return true;
  }

  @override
  Future<String?> get(WebDavConfig config, String path) async {
    return server[path];
  }
}
