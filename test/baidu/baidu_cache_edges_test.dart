import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 目录里算「真实音频」的文件：排除 manifest.json、清单原子写的
/// `manifest.json.<micros>.tmp` 残片、`<file>.part`/`.part.meta` 下载残片。
bool isAudioEntry(FileSystemEntity e) =>
    e is File &&
    !e.path.endsWith('.json') &&
    !e.path.endsWith('.tmp') &&
    !e.path.contains('.part');

/// 第二轮审计修复的回归：根目录窗口、size=0 条目、下载中换窗口/清空、
/// 清理功能（本书/全部）、预算字段。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer dlinkServer;
  final bodies = <String, Uint8List>{};
  var failFirstN = 0;

  Uint8List bodyOf(int i, {int size = 64 * 1024}) => bodies.putIfAbsent(
      '${i.toString().padLeft(2, '0')}.mp3',
      () => Uint8List.fromList(List<int>.generate(size, (n) => (n + i * 11) & 0xFF)));

  BaiduEntry entryOf(int i, {String folder = '/听书/书一'}) => BaiduEntry(
        fsId: 1000 + i,
        path: '$folder/${i.toString().padLeft(2, '0')}.mp3',
        name: '${i.toString().padLeft(2, '0')}.mp3',
        isDirectory: false,
        size: bodyOf(i).length,
      );

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    BaiduStore.resetForTesting();
    await BaiduStore.saveTokens(
      const BaiduTokens(accessToken: 'at.live', refreshToken: 'rt.live', expiresInSeconds: 30 * 24 * 3600, scope: 'basic,netdisk'),
      issuedAt: DateTime.now(),
    );
    temp = await Directory.systemTemp.createTemp('baidu_cache_edges_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');
    bodies.clear();
    failFirstN = 0;
    dlinkServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dlinkServer.listen((request) async {
      final name = request.uri.path.substring(1);
      final body = bodies[name];
      if (body == null) {
        request.response.statusCode = 404;
        await request.response.close();
        return;
      }
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final slice = body.sublist(start);
      request.response.headers.set('content-type', 'audio/mpeg');
      if (start > 0) {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}');
      } else {
        request.response.statusCode = 200;
      }
      request.response.contentLength = slice.length;
      request.response.add(slice);
      await request.response.close();
    });
    BaiduPanApi.httpGetJson = (url) async {
      // filemetas 端点：query 是 fsids=[1001]（值带方括号编码）。
      final fsidsRaw = Uri.parse(url).queryParameters['fsids'] ?? '[0]';
      final fsId = int.tryParse(fsidsRaw.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
      final i = fsId - 1000;
      if (failFirstN > 0) {
        failFirstN--;
        return <String, dynamic>{'errno': -1, 'errmsg': 'injected'};
      }
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {
            'fs_id': fsId,
            'dlink': 'http://127.0.0.1:${dlinkServer.port}/${i.toString().padLeft(2, '0')}.mp3',
          },
        ],
      };
    };
  });

  tearDown(() async {
    BaiduOAuth.injectHttpForTesting(null);
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    // 先停写盘器（pump 里可能还握着 .part 句柄），Windows 上才删得掉 temp。
    BaiduCacheManager.instance.resetForTesting();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    StorageSpace.resetCache();
    await WebDavNetwork.resetForTesting();
    await dlinkServer.close(force: true);
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } on PathAccessException {
      // 句柄仍在释放中：留给系统临时目录回收，不影响断言。
    }
  });

  Directory folderDirOf(String folder) => Directory(
      '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folder)}');

  test('根目录直接放音频：folderDirName 不再抛 StateError，预取正常', () async {
    // 修复前：'/' 切完是空表取 .last 抛 StateError，把预取整个毒死。
    expect(BaiduCacheManager.folderDirName('/'), contains('__root__'));
    final entries = [for (var i = 0; i < 3; i++) entryOf(i, folder: '/')];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/', entries: entries, startIndex: 0);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      final dir = folderDirOf('/');
      if (await dir.exists()) {
        final files = await dir.list().toList();
        if (files.any(isAudioEntry)) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await BaiduCacheManager.instance.debugWaitIdle();
    final files = await folderDirOf('/').list().toList();
    expect(files.whereType<File>().where(isAudioEntry), hasLength(2),
        reason: '根目录的书也能预取后续 2 集（当前集不重复下载）');
  });

  test('size=0 的条目：跳过不计失败、不毒死 pump', () async {
    final zero = BaiduEntry(
      fsId: 1001,
      path: '/听书/书一/01.mp3',
      name: '01.mp3',
      isDirectory: false,
      size: 0,
    );
    final entries = [entryOf(0), zero, entryOf(2)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      final dir = folderDirOf('/听书/书一');
      if (await dir.exists()) {
        final files = await dir.list().toList();
        final done = files.whereType<File>().where(isAudioEntry).length;
        // 等队列真正排空再断言：只等「出现 1 个」会在第 2 个还没落盘时提前放行。
        // （原来是 `done >= 2`，和下面的 `expect(done, 1)` 矛盾，每次都空烧满 10 秒。）
        if (done >= 1 && BaiduCacheManager.instance.pendingSnapshot().isEmpty) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final files = await folderDirOf('/听书/书一').list().toList();
    final done = files.whereType<File>().where(isAudioEntry).length;
    // 窗口只含后续3集 → [1(size=0跳过), 2✓] = 1 个，当前集不重复下载。
    expect(done, 1, reason: '第2集正常下完，size=0 与当前集均跳过；pump 没被毒死');
  });

  test('下载中清空/换窗口：不错删、不 RangeError、新窗口仍被消费', () async {
    // 让第一集的 dlink 解析先失败几次，制造「下载挂起中」的窗口期。
    failFirstN = 1;
    final entries = [for (var i = 0; i < 5; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    // 下载挂起期间：换窗口（模拟快进两集）。
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 2);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    // 再切走（清空）→ 再回来：全程不应抛未处理异常（RangeError/错删由轮询兜底）。
    BaiduCacheManager.instance.clearPlaylist();
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    // 最终窗口 [1,2,3] 应该全部落盘（错删修复的核心断言）。
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      final dir = folderDirOf('/听书/书一');
      if (await dir.exists()) {
        final files = await dir.list().toList();
        final done = files.whereType<File>().where(isAudioEntry).length;
        if (done >= 3) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final files = await folderDirOf('/听书/书一').list().toList();
    final done = files.whereType<File>().where(isAudioEntry).length;
    expect(done, greaterThanOrEqualTo(3), reason: '换窗口竞态修复后新窗口不被错删');
  });

  test('clearFolder/clearAll：释放统计正确、目录清空', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      final dir = folderDirOf('/听书/书一');
      if (await dir.exists()) {
        final files = await dir.list().toList();
        if (files.whereType<File>().where(isAudioEntry).isNotEmpty) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // 测量前等下载收尾：后台还在写盘时 stat 出来的数字是竞态值。
    await BaiduCacheManager.instance.debugWaitIdle();
    final before = await BaiduCacheManager.instance.totalSize();
    expect(before, greaterThan(0));
    // 清这本书（正是当前窗口的书）。
    final freed = await BaiduCacheManager.instance.clearFolder('/听书/书一');
    expect(freed, before);
    await BaiduCacheManager.instance.debugWaitIdle();
    expect(await BaiduCacheManager.instance.totalSize(), 0);
  });

  test('cacheFileName：同名不同 fsId 不再互踩', () {
    final a = entryOf(1);
    final b = BaiduEntry(
      fsId: 9001,
      path: a.path,
      name: a.name,
      isDirectory: false,
      size: a.size,
    );
    expect(BaiduCacheManager.cacheFileName(a), isNot(BaiduCacheManager.cacheFileName(b)));
    // 特殊字符折叠安全：冒号/反斜杠归下划线但 fsId 后缀仍区分。
    final c = BaiduEntry(fsId: 7, path: '/x', name: 'a:1.mp3', isDirectory: false, size: 1);
    final d = BaiduEntry(fsId: 8, path: '/x', name: r'a\1.mp3', isDirectory: false, size: 1);
    expect(BaiduCacheManager.cacheFileName(c), isNot(BaiduCacheManager.cacheFileName(d)));
  });

  test('清除正在播的书：在途下载收尾被代数拦下，目录不「复活」', () async {
    // dlink 解析先失败几次 → 第一集下载挂起中 → 此刻清掉这本书。
    failFirstN = 2;
    final entries = [for (var i = 0; i < 3; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await BaiduCacheManager.instance.clearFolder('/听书/书一');
    // 等 pump 把挂起的下载收尾（代数不匹配 → 丢弃残片返回 false）。
    // 固定 600ms 在并发跑全量测试时会被调度抖动拖过（下载还没收尾就断言），
    // 用 debugWaitIdle 等到 pump 真正空闲。
    await BaiduCacheManager.instance.debugWaitIdle(timeout: const Duration(seconds: 10));
    final dir = folderDirOf('/听书/书一');
    var fileCount = 0;
    if (await dir.exists()) {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) fileCount++;
      }
    }
    expect(fileCount, 0, reason: '清理后在途下载不得把目录/文件复活出来');
    expect(await BaiduCacheManager.instance.totalSize(), 0);
  });

  test('cachedRecordsFor：清单驱动的每集记录(名称/大小)', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      if ((await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一')).isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final records = await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一');
    expect(records, isNotEmpty);
    expect(records.first.size, greaterThan(0));
    expect(records.every((r) => r.name.isNotEmpty), isTrue);
    // 没缓存过的书 → 空列表（不抛）。
    expect(await BaiduCacheManager.instance.cachedRecordsFor('/另一本'), isEmpty);
  });

  test('cachedEntriesFor：还原可点播单集(含 fsId/path)，排除坏文件', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    // 自动预取只下后续集（不含当前集）；这里用显式手动缓存把两集都落盘。
    final result = await BaiduCacheManager.instance.cacheEntries(folderPath: '/听书/书一', entries: entries);
    expect(result.failed, 0);
    final cached = await BaiduCacheManager.instance.cachedEntriesFor('/听书/书一');
    expect(cached, hasLength(2));
    expect(cached.map((e) => e.fsId).toList(), containsAll([1000, 1001]));
    expect(cached.every((e) => e.path.startsWith('/听书/书一/') && e.size > 0 && !e.isDirectory), isTrue);
    expect(await BaiduCacheManager.instance.cachedEntriesFor('/另一本'), isEmpty);
    // 统一缓存窗口据此反向列出有缓存的网盘目录。
    expect(await BaiduCacheManager.instance.cachedFolders(), contains('/听书/书一'));
  });
}
