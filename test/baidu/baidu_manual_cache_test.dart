import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 百度「手动缓存」（整目录 / 单集）回归：
/// * 清单 dir 记目标目录，不是当前播放的书；
/// * 手动与自动同时命中同一集只写一份文件；
/// * 任务之间互不打断；取消/清目录能立刻中断，且不误伤别的目录；
/// * 预算淘汰跳过正在手动缓存的目录。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer dlinkServer;
  final bodies = <String, Uint8List>{};
  final dlinkByFs = <int, String>{};
  var slowMs = 0;

  const folderA = '/听书/甲';
  const folderB = '/听书/乙';

  Uint8List bodyOf(String book, int i) {
    final key = '${book == '甲' ? 'a' : 'b'}$i.mp3';
    return bodies.putIfAbsent(
      key,
      () => Uint8List.fromList(
        List<int>.generate(256 * 1024, (n) => (n + i * 13 + book.codeUnitAt(0)) & 0xFF),
      ),
    );
  }

  BaiduEntry entryOf(String book, int i, int fsId) {
    final body = bodyOf(book, i);
    final name = '${book == '甲' ? 'a' : 'b'}$i.mp3';
    dlinkByFs[fsId] = name;
    return BaiduEntry(
      fsId: fsId,
      path: '${book == '甲' ? folderA : folderB}/$name',
      name: name,
      isDirectory: false,
      size: body.length,
      md5: BaiduCacheManager.md5OfBytes(body),
    );
  }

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
      const BaiduTokens(
        accessToken: 'at.live',
        refreshToken: 'rt.live',
        expiresInSeconds: 30 * 24 * 3600,
        scope: 'basic,netdisk',
      ),
      issuedAt: DateTime.now(),
    );

    temp = await Directory.systemTemp.createTemp('baidu_manual_cache_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');

    bodies.clear();
    dlinkByFs.clear();
    slowMs = 0;

    dlinkServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dlinkServer.listen((request) async {
      final name = request.uri.path.substring(1);
      final body = bodies[name];
      final response = request.response;
      if (body == null) {
        response.statusCode = 404;
        await response.close();
        return;
      }
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final slice = body.sublist(start);
      response.headers.set('content-type', 'audio/mpeg');
      if (start > 0) {
        response.statusCode = 206;
        response.headers.set('content-range', 'bytes $start-${body.length - 1}/${body.length}');
      } else {
        response.statusCode = 200;
      }
      response.contentLength = slice.length;
      if (slowMs > 0 && slice.length > 2048) {
        response.add(slice.sublist(0, 1024));
        await response.flush();
        await Future<void>.delayed(Duration(milliseconds: slowMs));
        response.add(slice.sublist(1024));
      } else {
        response.add(slice);
      }
      await response.close();
    });

    BaiduPanApi.httpGetJson = (url) async {
      final fsids = Uri.parse(url).queryParameters['fsids'] ?? '[]';
      final fsId = int.parse(RegExp(r'\d+').firstMatch(fsids)?.group(0) ?? '0');
      final name = dlinkByFs[fsId];
      if (name == null) throw StateError('未知 fsId: $fsId');
      return <String, dynamic>{
        'errno': 0,
        'list': [
          {
            'fs_id': fsId,
            'dlink': 'http://127.0.0.1:${dlinkServer.port}/$name',
          },
        ],
      };
    };
  });

  tearDown(() async {
    BaiduCacheManager.instance.cancelManualCache();
    BaiduCacheManager.instance.resetForTesting();
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await dlinkServer.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Directory cacheDirOf(String folderPath) => Directory(
      '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folderPath)}');

  File targetOf(String folderPath, BaiduEntry entry) => File(
      '${cacheDirOf(folderPath).path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(entry)}');

  test('手动缓存别的目录：清单 dir 记的是目标目录，不是当前播放的书', () async {
    final entry = entryOf('甲', 0, 2000);
    final result = await BaiduCacheManager.instance.cacheEntries(folderPath: folderA, entries: [entry]);
    expect(result.done, 1);
    expect(result.failed, 0);

    final manifestFile = File('${cacheDirOf(folderA).path}${Platform.pathSeparator}manifest.json');
    expect(await manifestFile.exists(), isTrue);
    final json = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    expect(json['dir'], folderA, reason: '没有正在播放的书时，清单目录不能写成空串');
  });

  test('手动与自动预取同时命中同一集：只写一份文件，内容完整', () async {
    slowMs = 400;
    final entry = entryOf('甲', 0, 2000);
    final manual = BaiduCacheManager.instance.cacheOne(folderA, entry);
    BaiduCacheManager.instance.setPlaylist(folderPath: folderA, entries: [entry], startIndex: 0);

    expect(await manual, isTrue);
    await BaiduCacheManager.instance.debugWaitIdle();

    final file = targetOf(folderA, entry);
    expect(await file.exists(), isTrue);
    expect(await file.readAsBytes(), bodyOf('甲', 0), reason: '并发双写会拼出坏文件，md5 校验会失败');
  });

  test('两本书并行手动缓存：互不打断', () async {
    slowMs = 300;
    final a = BaiduCacheManager.instance.cacheEntries(folderPath: folderA, entries: [entryOf('甲', 0, 2000)]);
    final b = BaiduCacheManager.instance.cacheEntries(folderPath: folderB, entries: [entryOf('乙', 0, 3000)]);

    final ra = await a;
    final rb = await b;
    expect(ra.done, 1, reason: '后启动的任务不能把先前任务作废');
    expect(rb.done, 1);
  });

  test('取消手动缓存：当前集立刻中断，不转正', () async {
    slowMs = 700;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    BaiduCacheManager.instance.cancelManualCache();

    expect(await future, isFalse);
    expect(await targetOf(folderB, entry).exists(), isFalse, reason: '取消后不能把残片转正');
  });

  test('清掉甲目录不会打断乙的手动缓存', () async {
    slowMs = 500;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    await BaiduCacheManager.instance.clearFolder(folderA);

    expect(await future, isTrue, reason: '清别的目录不能取消这台设备上其他目录的手动缓存');
  });

  test('预算淘汰跳过正在手动缓存的目录', () async {
    slowMs = 500;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    BaiduCacheManager.budgetOverrideForTesting = 0;
    await BaiduCacheManager.instance.enforceBudget();
    expect(await cacheDirOf(folderB).exists(), isTrue, reason: '正在手动缓存的目录不能被预算删掉');

    BaiduCacheManager.budgetOverrideForTesting = null;
    expect(await future, isTrue);
    expect(await targetOf(folderB, entry).exists(), isTrue);
  });

  test('整目录缓存跳过已缓存集：第二次进去只补缺的', () async {
    final first = entryOf('甲', 0, 2000);
    final second = entryOf('甲', 1, 2001);
    final result = await BaiduCacheManager.instance.cacheEntries(folderPath: folderA, entries: [first, second]);
    expect(result.done, 2);

    final again = await BaiduCacheManager.instance.cacheEntries(folderPath: folderA, entries: [first, second]);
    expect(again.done, 2, reason: '已缓存的集直接命中，不重复下载');
    expect(again.failed, 0);
  });

  test('取消后保留 .part 以便续传，且不转正', () async {
    slowMs = 700;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    BaiduCacheManager.instance.cancelManualCache();

    expect(await future, isFalse);
    final target = targetOf(folderB, entry);
    expect(await target.exists(), isFalse);
    expect(await File('${target.path}.part').exists(), isTrue,
        reason: '取消不是失败：残片要留着下次续传');
  });

  test('整目录缓存被取消：不把当前集算成失败', () async {
    slowMs = 700;
    final future = BaiduCacheManager.instance.cacheEntries(
      folderPath: folderB,
      entries: [entryOf('乙', 0, 3000)],
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    BaiduCacheManager.instance.cancelManualCache();

    final result = await future;
    expect(result.done, 0);
    expect(result.failed, 0, reason: '取消不是失败，不能计入 failed');
  });

  test('clearFolder 期间的在途手动下载不会把目录/清单「复活」', () async {
    slowMs = 500;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    await BaiduCacheManager.instance.clearFolder(folderB);

    expect(await future, isFalse);
    await BaiduCacheManager.instance.debugWaitIdle();
    final manifest = File('${cacheDirOf(folderB).path}${Platform.pathSeparator}manifest.json');
    expect(await manifest.exists(), isFalse, reason: '清掉的目录不能被在途下载写回清单');
    expect(await targetOf(folderB, entry).exists(), isFalse);
  });

  test('clearAll 期间的在途手动下载不会把目录/清单「复活」', () async {
    slowMs = 500;
    final entry = entryOf('乙', 0, 3000);
    final future = BaiduCacheManager.instance.cacheOne(folderB, entry);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    await BaiduCacheManager.instance.clearAll();

    expect(await future, isFalse);
    await BaiduCacheManager.instance.debugWaitIdle();
    final manifest = File('${cacheDirOf(folderB).path}${Platform.pathSeparator}manifest.json');
    expect(await manifest.exists(), isFalse, reason: '清空后不能被在途下载写回清单');
    expect(await targetOf(folderB, entry).exists(), isFalse);
    final root = Directory('${temp.path}${Platform.pathSeparator}cache');
    final leftovers = await root.list(followLinks: false).toList();
    expect(leftovers, isEmpty, reason: '清空后根目录不应残留书目录/残片');
  });
}
