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
