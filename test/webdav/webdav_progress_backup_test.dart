import 'dart:async';
import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 进度备份：打包/解析、合并口径（进度较新者赢、置顶并集、元数据分类标签只补缺）、
/// 自动备份的节流和网络条件。传输换成内存假件，不联网。
void main() {
  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  late _FakeTransport transport;

  WebDavProgress progress(String book, {double position = 30, String at = '2026-12-19T08:00:00.000'}) =>
      WebDavProgress(
        bookPath: book,
        fileIndex: 0,
        fileName: '01.mp3',
        positionInFile: position,
        fileDuration: 300,
        fileCount: 5,
        updatedAt: at,
      );

  final scope = WebDavApi(config).scopeKey;

  setUp(() async {
    // currentScopeKey 从这份配置来：存取进度必须同一个书库隔离键。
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
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavPrefs.setAutoBackup(true);
    transport = _FakeTransport();
    WebDavProgressBackup.transport = transport;
  });

  tearDown(() async {
    WebDavProgressBackup.resetForTesting();
    await WebDavNetwork.resetForTesting();
  });

  test('打包/解析：进度、置顶、元数据、分类标签都在；根目录不算书', () async {
    WebDavStore.saveProgress(progress('/甲'), scopeKey: scope);
    await WebDavStore.flushWrites();
    WebDavStore.toggleFavorite('/乙');
    WebDavMetadata.save('/乙', const WebDavMeta(title: '乙书', author: '作者', description: '简介', coverUrl: ''));
    WebDavStore.setBookCategory('/乙', '连载');
    WebDavStore.setBookTags('/乙', ['多人', '完结']);

    final data = WebDavProgressBackup.parse(WebDavProgressBackup.dump())!;
    expect(data.progress.map((item) => item.bookPath), ['/甲']);
    expect(data.favorites, ['/乙']);
    expect(data.books.map((book) => book.path), containsAll(['/甲', '/乙']));
    final bookB = data.books.firstWhere((book) => book.path == '/乙');
    expect(bookB.meta!.title, '乙书');
    expect(bookB.category, '连载');
    expect(bookB.tags, ['多人', '完结']);
  });

  test('合并：进度较新者赢；置顶并集；元数据/分类/标签只补缺', () async {
    // 本地：甲停在 30 秒（12-19），丙有元数据。
    WebDavStore.saveProgress(progress('/甲', position: 30, at: '2026-12-19T08:00:00.000'), scopeKey: scope);
    WebDavMetadata.save('/丙', const WebDavMeta(title: '丙书本地版', author: '', description: '', coverUrl: ''));
    WebDavStore.setBookCategory('/丙', '本地分类');

    final data = WebDavBackupData.parse(jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [
        progress('/甲', position: 90, at: '2026-12-20T09:00:00.000').toJson(), // 比本地新
        progress('/乙', position: 10, at: '2026-12-18T09:00:00.000').toJson(), // 本地没有
      ],
      'favorites': ['/乙', '/丙', '/丙'],
      'books': [
        {'p': '/丙', 'meta': const WebDavMeta(title: '丙书备份版', author: '备份作者', description: '', coverUrl: '').toJson(), 'category': '备份分类', 'tags': ['备份标签']},
        {'p': '/丁', 'meta': const WebDavMeta(title: '丁书', author: '', description: '', coverUrl: '').toJson(), 'category': '连载', 'tags': <String>[]},
      ],
    }))!;

    final result = WebDavProgressBackup.merge(data);
    await WebDavStore.flushWrites();
    // 进度：甲被新备份顶掉；乙是本地没有的直接进来。
    expect(result.progressApplied, 2);
    expect(result.progressKept, 0);
    expect(WebDavStore.loadProgress('/甲')!.positionInFile, 90);
    expect(WebDavStore.loadProgress('/乙')!.positionInFile, 10);

    // 置顶并集：乙、丙补进来，不重复。
    expect(result.favoritesAdded, 2);
    expect(WebDavStore.loadFavorites(), containsAll(['/乙', '/丙']));

    // 元数据只补缺：丙本地有标题，保持本地版；分类本地有，保持本地；丁全空 → 全补。
    expect(WebDavMetadata.load('/丙')!.title, '丙书本地版');
    expect(WebDavStore.categoryOf('/丙'), '本地分类');
    final ding = WebDavMetadata.load('/丁');
    expect(ding!.title, '丁书');
    expect(result.metaFilled, 1);
    expect(result.categoriesFilled, 1, reason: '丁本地没有分类，用备份的补上');
    expect(WebDavStore.categoryOf('/丁'), '连载');
    expect(result.tagsFilled, 1, reason: '丙本地没标签、备份有 → 补上；丁两边都没有 → 不动');
    expect(WebDavStore.tagsOf('/丙'), ['备份标签']);

    // 本地较新的进度不会被顶掉（换个方向再验一次）。
    WebDavStore.saveProgress(progress('/甲', position: 120, at: '2026-12-21T08:00:00.000'), scopeKey: scope);
    await WebDavStore.flushWrites();
    final newer = WebDavProgressBackup.merge(WebDavBackupData.parse(jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/甲', position: 5, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': <String>[],
      'books': <Object>[],
    }))!);
    expect(newer.progressKept, 1);
    expect(WebDavStore.loadProgress('/甲')!.positionInFile, 120);
  });

  test('备份到服务器：写盘 + 记上次时间；服务器 404 恢复返回 null', () async {
    WebDavStore.saveProgress(progress('/甲'), scopeKey: scope);
    await WebDavStore.flushWrites();

    expect(WebDavProgressBackup.lastBackupAt(), isNull);
    final result = await WebDavProgressBackup.backupNow(config);
    expect(result.ok, isTrue);
    expect(result.books, 1);
    expect(transport.puts.single.$1, '/echoread-backup.json');
    expect(transport.puts.single.$2, contains('甲'));
    expect(WebDavProgressBackup.lastBackupAt(), isNotNull);

    transport.server.clear();
    expect(await WebDavProgressBackup.restoreFrom(config), isNull, reason: '假件没放备份，404');
  });

  test('BUG-12：并发触发共享同一次备份；恢复等备份收尾', () async {
    WebDavStore.saveProgress(progress('/甲'), scopeKey: scope);
    await WebDavStore.flushWrites();

    transport.gate = Completer<void>();
    final first = WebDavProgressBackup.backupNow(config);
    // 撞车的第二次：共享第一次，不再发新 PUT。
    final second = WebDavProgressBackup.backupNow(config);
    expect(WebDavProgressBackup.isBusy, isTrue, reason: '备份进行中');

    transport.gate!.complete();
    final firstResult = await first;
    final secondResult = await second;
    expect(firstResult.ok, isTrue);
    expect(identical(firstResult, secondResult), isTrue, reason: '共享同一次操作的结果');
    expect(transport.puts, hasLength(1), reason: '只发了一次');
    expect(WebDavProgressBackup.isBusy, isFalse);

    // 恢复与备份互斥：备份在跑时恢复排队等它收尾，再读服务器。
    transport.gate = Completer<void>();
    final backup = WebDavProgressBackup.backupNow(config);
    transport.gate!.complete();
    final backupResult = await backup;
    expect(backupResult.ok, isTrue);

    // 备份收尾后，往服务器上放一份「另一台设备」的备份（含 /远 的进度）。
    transport.server['/echoread-backup.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/远', position: 66, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': ['/远'],
      'books': <Object>[],
    });
    final restored = WebDavProgressBackup.restoreFrom(config);
    await WebDavStore.flushWrites();
    final result = await restored;
    expect(result, isNotNull, reason: '备份收尾后恢复照常拿到网盘上的备份');
    expect(result!.progressApplied, 1, reason: '/远 本地没有 → 恢复进来');
  });

  test('从服务器恢复：读到备份就合并', () async {
    transport.server['/echoread-backup.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/远', position: 66, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': ['/远'],
      'books': <Object>[],
    });
    final result = await WebDavProgressBackup.restoreFrom(config);
    expect(result, isNotNull);
    await WebDavStore.flushWrites();
    expect(result!.progressApplied, 1);
    expect(WebDavStore.loadProgress('/远')!.positionInFile, 66);
    expect(WebDavStore.loadFavorites(), contains('/远'));
  });

  test('自动备份：一天一次、只放行的网络、开关管得住', () async {
    WebDavStore.saveProgress(progress('/甲'), scopeKey: scope);
    await WebDavStore.flushWrites();

    // 第一次：直接备份成功。
    await WebDavProgressBackup.maybeAutoBackup();
    expect(transport.puts, hasLength(1));

    // 一天内的第二次：节流掉。
    await WebDavProgressBackup.maybeAutoBackup();
    expect(transport.puts, hasLength(1));

    // 关掉开关：不动。
    WebDavPrefs.setAutoBackup(false);
    WebDavProgressBackup.resetForTesting(); // 清掉「上次备份」时间
    await WebDavProgressBackup.maybeAutoBackup();
    expect(transport.puts, hasLength(1));

    // 开回来但断网：不动。
    WebDavPrefs.setAutoBackup(true);
    WebDavNetwork.status.value = WebDavNetworkType.offline;
    await WebDavProgressBackup.maybeAutoBackup();
    expect(transport.puts, hasLength(1));

    // 移动网络 + 默认「仅 Wi-Fi」：不动。
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    await WebDavProgressBackup.maybeAutoBackup();
    expect(transport.puts, hasLength(1));
  });

  test('恢复合并收尾后不得残留占位任务，后续备份照常执行', () async {
    final data = WebDavProgressBackup.parse(jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/远', position: 66, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': [],
      'books': <Object>[],
    }));
    expect(data, isNotNull);

    final restored = await WebDavProgressBackup.mergeExclusive(data!);
    expect(restored.progressApplied, 1);
    expect(WebDavProgressBackup.isBusy, isFalse, reason: '恢复完成后占位必须释放');

    final backup = await WebDavProgressBackup.backupNow(config);
    expect(backup.ok, isTrue, reason: '恢复后再备份不能被旧的失败占位顶掉');
    expect(transport.puts, hasLength(1));
  });

  test('恢复读盘期间挡住并发备份，收尾后释放占位', () async {
    transport.server['/echoread-backup.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/远', position: 66, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': [],
      'books': <Object>[],
    });
    transport.getGate = Completer<void>();

    final restore = WebDavProgressBackup.restoreFrom(config);
    expect(WebDavProgressBackup.isBusy, isTrue, reason: '读盘期间占位应生效');
    // 撞车的自动备份复用占位，不发起新 PUT。
    final concurrent = WebDavProgressBackup.backupNow(config);
    expect(transport.puts, isEmpty);

    transport.getGate!.complete();
    expect(await restore, isNotNull);
    await concurrent; // 复用占位空转，不发起新 PUT。
    expect(WebDavProgressBackup.isBusy, isFalse);
    expect(transport.puts, isEmpty);

    // 占位彻底释放后，后续备份照常执行。
    final again = await WebDavProgressBackup.backupNow(config);
    expect(again.ok, isTrue);
    expect(transport.puts, hasLength(1));
  });

  test('多个恢复同时进来：严格串行，不会并发读盘/合并', () async {
    transport.server['/echoread-backup.json'] = jsonEncode({
      'v': 1,
      'at': '2026-12-20T09:00:00.000',
      'progress': [progress('/远', position: 66, at: '2026-12-20T09:00:00.000').toJson()],
      'favorites': [],
      'books': <Object>[],
    });
    transport.getGate = Completer<void>();

    final restores = [
      for (var i = 0; i < 5; i++) WebDavProgressBackup.restoreFrom(config),
    ];
    await Future<void>.delayed(Duration.zero);
    expect(transport.getCalls, 1, reason: '同一时刻只允许一个恢复在读盘');

    transport.getGate!.complete();
    await Future.wait(restores);
    expect(transport.getCalls, 5);
    expect(transport.maxConcurrentGets, 1,
        reason: '排队的恢复必须一个接一个跑，不能同时合并同一份进度');
    expect(WebDavProgressBackup.isBusy, isFalse);
  });
}

class _FakeTransport implements WebDavBackupTransport {
  final server = <String, String>{};
  final puts = <(String, String)>[];

  /// 非 null：put 挂起直到放行（测试并发/互斥）。
  Completer<void>? gate;

  /// 非 null：get 挂起直到放行（测试恢复读盘期间的互斥）。
  Completer<void>? getGate;

  /// 并发观测：同时有多少个 get 在跑（互斥失效会 >1）。
  int getCalls = 0;
  int activeGets = 0;
  int maxConcurrentGets = 0;

  @override
  Future<bool> put(WebDavConfig config, String path, String body) async {
    puts.add((path, body));
    if (gate != null) await gate!.future;
    server[path] = body;
    return true;
  }

  @override
  Future<String?> get(WebDavConfig config, String path) async {
    getCalls++;
    activeGets++;
    if (activeGets > maxConcurrentGets) maxConcurrentGets = activeGets;
    try {
      if (getGate != null) await getGate!.future;
      return server[path];
    } finally {
      activeGets--;
    }
  }
}
