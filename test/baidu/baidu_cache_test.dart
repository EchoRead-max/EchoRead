import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 百度自动缓存：预取窗口（接下来 3 集）、断点续传、md5 校验、
/// 已缓存集播放走本地（不发网络）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late HttpServer dlinkServer;
  final bodies = <String, Uint8List>{};
  var truncateResponses = false;
  var dlinkHits = 0;
  int? forceRangeStart;
  int? maxChunk;

  Uint8List bodyOf(int i, {int size = 256 * 1024}) {
    // 键用 dlink 里的真实文件名（服务器按路径名查）。
    final key = '${i.toString().padLeft(2, '0')}.mp3';
    return bodies.putIfAbsent(
        key,
        () => Uint8List.fromList(List<int>.generate(size, (n) => (n + i * 7) & 0xFF)));
  }

  BaiduEntry entryOf(int i) => BaiduEntry(
        fsId: 1000 + i,
        path: '/听书/书一/${i.toString().padLeft(2, '0')}.mp3',
        name: '${i.toString().padLeft(2, '0')}.mp3',
        isDirectory: false,
        size: bodyOf(i).length,
        md5: BaiduCacheManager.md5OfBytes(bodyOf(i)),
      );

  setUp(() async {
    // widget-test binding 装的假 HttpOverrides 会把真连接拦成 400；
    // 本文件要用真实 HTTP 栈打 loopback 假 dlink 服务器（与 webdav 缓存测试同法）。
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
    temp = await Directory.systemTemp.createTemp('baidu_cache_');
    BaiduCacheManager.instance.resetForTesting();
    await BaiduCacheManager.instance.debugInitForTesting('${temp.path}${Platform.pathSeparator}cache');

    bodies.clear();
    truncateResponses = false;
    dlinkHits = 0;
    forceRangeStart = null;
    maxChunk = null;
    dlinkServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    dlinkServer.listen((request) async {
      dlinkHits++;
      final name = request.uri.path.substring(1); // /01.mp3
      final body = bodies[name]!;
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-').firstMatch(range);
      var start = int.parse(match?.group(1) ?? '0');
      if (forceRangeStart != null && start > 0) start = forceRangeStart!;
      var slice = body.sublist(start);
      if (truncateResponses) {
        slice = slice.sublist(0, slice.length ~/ 2);
      }
      if (maxChunk != null && slice.length > maxChunk!) {
        slice = slice.sublist(0, maxChunk!);
      }
      request.response.headers.set('content-type', 'audio/mpeg');
      if (start > 0 || forceRangeStart != null || maxChunk != null) {
        request.response.statusCode = 206;
        final end = slice.isEmpty ? start : start + slice.length - 1;
        request.response.headers.set('content-range', 'bytes $start-$end/${body.length}');
      } else {
        request.response.statusCode = 200;
      }
      request.response.contentLength = slice.length;
      request.response.add(slice);
      await request.response.close();
    });
    BaiduPanApi.httpGetJson = (url) async {
      final fsids = Uri.parse(url).queryParameters['fsids'] ?? '[]';
      final match = RegExp(r'\d+').firstMatch(fsids);
      final fsId = int.parse(match?.group(0) ?? '0');
      // 换文件用例的替身 fsId（9001）也映射回 01.mp3。
      final i = fsId == 9001 ? 1 : fsId - 1000;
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

  Future<void> waitPendingEmpty({Duration timeout = const Duration(seconds: 10)}) async {
    final deadline = DateTime.now().add(timeout);
    while (BaiduCacheManager.instance.pendingSnapshot().isNotEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  tearDown(() async {
    await waitPendingEmpty(timeout: const Duration(seconds: 5));
    BaiduStreamAudioSource.clientFactory = http.Client.new;
    BaiduOAuth.injectHttpForTesting(null);
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
    BaiduCacheManager.instance.resetForTesting();
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await dlinkServer.close(force: true);
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<void> waitDownloads(int count, {Duration timeout = const Duration(seconds: 10)}) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      // 以清单记账为准（rename 先于 manifest 写，只看磁盘有竞态窗口）。
      final records = await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一');
      if (records.length >= count) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Directory cacheDirOf() => Directory(
      '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');

  String cacheNameOf(BaiduEntry entry) => BaiduCacheManager.cacheFileName(entry);

  test('窗口=接下来3集：第0集起播缓存1/2/3，不重复下正在在线播的当前集', () async {
    final entries = [for (var i = 0; i < 6; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitDownloads(3);
    await BaiduCacheManager.instance.debugWaitIdle();
    final cacheDir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
    final names = <String>[];
    await for (final e in cacheDir.list()) {
      if (e is File && !e.path.endsWith('.json')) names.add(e.uri.pathSegments.last);
    }
    expect(
        names.toSet(),
        {
          cacheNameOf(entryOf(1)),
          cacheNameOf(entryOf(2)),
          cacheNameOf(entryOf(3)),
        },
        reason: '只预取后续3集，避免当前集在线流播时再整集下载的双份流量；4/5集不取');
  });

  test('下载内容逐字节一致 + 清单记账(fs_id/size/md5)', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitDownloads(2);
    final cacheDir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
    final file = File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}');
    expect(await file.exists(), isTrue);
    expect(await file.readAsBytes(), bodyOf(1));
  });

  test('下载直链遇到 errno=111：换新 token 后重试成功', () async {
    var linkCalls = 0;
    BaiduPanApi.onTokenExpired = ([String? _]) async {
      await BaiduStore.saveTokens(
        const BaiduTokens(
          accessToken: 'at.new',
          refreshToken: 'rt.live',
          expiresInSeconds: 30 * 24 * 3600,
          scope: 'basic,netdisk',
        ),
        issuedAt: DateTime.now(),
      );
    };
    BaiduPanApi.httpGetJson = (url) async {
      linkCalls++;
      if (linkCalls == 1) {
        return <String, dynamic>{'errno': 111, 'errmsg': 'token expired'};
      }
      final fsids = Uri.parse(url).queryParameters['fsids'] ?? '[]';
      final match = RegExp(r'\d+').firstMatch(fsids);
      final fsId = int.parse(match?.group(0) ?? '0');
      final i = fsId - 1000;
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
    final entries = [entryOf(0), entryOf(1)];
    final folderPath = BaiduCacheManager.parentOf(entryOf(0).path);
    BaiduCacheManager.instance.setPlaylist(folderPath: folderPath, entries: entries, startIndex: 0);
    await waitDownloads(2);
    final cacheDir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folderPath)}');
    final file = File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}');
    expect(await file.exists(), isTrue, reason: '刷新 token 后重试必须能下完');
    expect(await file.readAsBytes(), bodyOf(1));
    expect(linkCalls, greaterThanOrEqualTo(2));
  });

  test('md5 不符：丢弃不转正', () async {
    final entries = [
      entryOf(0),
      BaiduEntry(
        fsId: 1001,
        path: '/听书/书一/01.mp3',
        name: '01.mp3',
        isDirectory: false,
        size: bodyOf(1).length,
        md5: 'deadbeefdeadbeefdeadbeefdeadbeef',
      ),
    ];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final cacheDir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
    expect(await File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}').exists(), isFalse,
        reason: 'md5 对不上不能进缓存');
  });

  test('已缓存的集：播放直接读本地，不发网络', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitDownloads(2);
    // 网络路径一律炸——命中缓存就不该走到这里。
    BaiduStreamAudioSource.clientFactory = () => MockClient.streaming(
        (request, bodyStream) async => throw StateError('should serve from cache'));
    final source = BaiduStreamAudioSource(
      fsId: 1001,
      path: '/听书/书一/01.mp3',
      name: '01.mp3',
      size: bodyOf(1).length,
    );
    final res = await source.request(0, null);
    expect(res.offset, 0);
    expect(res.sourceLength, bodyOf(1).length);
    final got = <int>[];
    await for (final c in res.stream) {
      got.addAll(c);
    }
    expect(got, bodyOf(1));
  });

  test('本地伺服支持区间：从中间开始只交付后半', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitDownloads(2);
    BaiduStreamAudioSource.clientFactory = () => MockClient.streaming(
        (request, bodyStream) async => throw StateError('should serve from cache'));
    final source = BaiduStreamAudioSource(
      fsId: 1001,
      path: '/听书/书一/01.mp3',
      name: '01.mp3',
      size: bodyOf(1).length,
    );
    final from = 1000;
    final res = await source.request(from, null);
    expect(res.offset, from);
    expect(res.contentLength, bodyOf(1).length - from);
    final got = <int>[];
    await for (final c in res.stream) {
      got.addAll(c);
    }
    expect(got, bodyOf(1).sublist(from));
  });

  test('服务器端换文件(fs_id变了)：同名校验不过 → 重下', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitDownloads(2);
    // 模拟服务器换文件：同名但 fsId 变了、内容变了。
    bodies['01.mp3'] = Uint8List.fromList(List<int>.generate(256 * 1024, (n) => (n * 3) & 0xFF));
    final changed = [
      entryOf(0),
      BaiduEntry(
        fsId: 9001,
        path: '/听书/书一/01.mp3',
        name: '01.mp3',
        isDirectory: false,
        size: bodies['01.mp3']!.length,
        md5: BaiduCacheManager.md5OfBytes(bodies['01.mp3']!),
      ),
    ];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: changed, startIndex: 0);
    // 轮询到文件内容真的换成新版本（下载期间 .part 不算完成）。
    final cacheDir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
    final target = File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(changed[1])}');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    var replaced = false;
    final expectedBytes = bodies['01.mp3']!;
    while (DateTime.now().isBefore(deadline)) {
      if (await target.exists()) {
        final bytes = await target.readAsBytes();
        if (bytes.length == expectedBytes.length) {
          var same = true;
          for (var i = 0; i < bytes.length; i++) {
            if (bytes[i] != expectedBytes[i]) {
              same = false;
              break;
            }
          }
          if (same) {
            replaced = true;
            break;
          }
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(replaced, isTrue, reason: 'fsId 变了要触发重下');
    final oldTarget = File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}');
    // 新文件 rename 转正后还要进清单锁删旧版本并写清单：轮询等提交收尾，避免固定时序竞态。
    final oldDeadline = DateTime.now().add(const Duration(seconds: 5));
    while (await oldTarget.exists() && DateTime.now().isBefore(oldDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await oldTarget.exists(), isFalse, reason: '同名旧版本缓存应删除，不能留在活动目录里');
  });

  test('本地缓存内容被改坏（同 fsId/同大小但 md5 不符）：复用校验不过 → 重下修复', () async {
    final entry = entryOf(1);
    final ok = await BaiduCacheManager.instance.cacheOne('/听书/书一', entry);
    expect(ok, isTrue);
    final target = File('${cacheDirOf().path}${Platform.pathSeparator}${cacheNameOf(entry)}');
    expect(await target.exists(), isTrue);
    // 内容被改坏（大小不变、md5 变了）：只看「文件在 + 大小对」会误判成合格缓存。
    await target.writeAsBytes(Uint8List.fromList(List<int>.filled(entry.size, 0x5A)), flush: true);

    dlinkHits = 0;
    final again = await BaiduCacheManager.instance.cacheOne('/听书/书一', entry);
    expect(again, isTrue, reason: '损坏缓存应被识别并重下');
    expect(dlinkHits, greaterThan(0), reason: 'md5 不符必须真的重新下载');
    expect(await target.readAsBytes(), equals(bodyOf(1)), reason: '重下后内容应与服务器一致');
  });

  test('缓存完好（fsId/大小/md5 都对）：复用本地文件，不再发网络', () async {
    final entry = entryOf(1);
    expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
    dlinkHits = 0;
    expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
    expect(dlinkHits, 0, reason: 'md5 对得上的缓存直接复用，不该重下');
  });

  test('仅 Wi-Fi + 蜂窝：让路不预取', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{'webdav_wifi_only': true});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavNetwork.status.value = WebDavNetworkType.cellular;
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(BaiduCacheManager.instance.pendingSnapshot(), isNotEmpty,
        reason: '窗口保留（换集/回 Wi-Fi 再冲）');
    final cacheDir = Directory('${temp.path}${Platform.pathSeparator}cache');
    var fileCount = 0;
    if (await cacheDir.exists()) {
      await for (final e in cacheDir.list(recursive: true, followLinks: false)) {
        if (e is File && !e.path.endsWith('.json')) fileCount++;
      }
    }
    expect(fileCount, 0, reason: '蜂窝+仅Wi-Fi 一个字节都不下');
    // 回到 Wi-Fi：不需要等换集/重新点播，网络监听应立刻把保留的窗口冲出去。
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    await waitDownloads(2);
    final cacheDir2 = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
    expect(await File('${cacheDir2.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}').exists(), isTrue,
        reason: '回 Wi-Fi 应自动补下保留的预取窗口');
  });

  test('大小未知(0)的条目：跳过缓存，不崩溃不建文件', () async {
    const unknown = BaiduEntry(
      fsId: 9999,
      path: '/听书/书一/unknown.mp3',
      name: 'unknown.mp3',
      isDirectory: false,
      size: 0,
    );
    final entries = [entryOf(0), unknown];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitPendingEmpty();
    final cacheDir = cacheDirOf();
    expect(await File('${cacheDir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(unknown)}').exists(), isFalse,
        reason: '大小未知不能当 0 字节文件写盘');
  });

  test('服务器反复返回截断/空区间：请求上限生效，不会无限循环', () async {
    truncateResponses = true;
    final entries = [entryOf(0), entryOf(1)];
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitPendingEmpty();
    final cacheDir = cacheDirOf();
    expect(await File('${cacheDir.path}${Platform.pathSeparator}${cacheNameOf(entryOf(1))}').exists(), isFalse,
        reason: '没下完整的残片不能转正');
  });

  test('206 起点与请求 offset 不符：丢弃错位残片并从头重下，不拼坏文件', () async {
    final entries = [entryOf(0), entryOf(1)];
    final cacheDir = cacheDirOf();
    await cacheDir.create(recursive: true);
    final entry = entryOf(1);
    final name = cacheNameOf(entry);
    final part = File('${cacheDir.path}${Platform.pathSeparator}$name.part');
    await part.writeAsBytes(bodyOf(1).sublist(0, 1000));
    await File('${part.path}.meta').writeAsString('${entry.fsId}:${entry.size}', flush: true);
    expect(await part.exists(), isTrue);
    expect(await part.length(), 1000);
    forceRangeStart = 0; // 请求 offset=1000，服务器却回 0 起点
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await waitPendingEmpty();
    final target = File('${cacheDir.path}${Platform.pathSeparator}$name');
    expect(await target.exists(), isTrue, reason: '错位区间丢弃后应从头重下成功');
    expect(await target.readAsBytes(), bodyOf(1), reason: '重下内容必须逐字节正确');
    expect(await part.exists(), isFalse, reason: '起点错位的残片必须丢弃');
  });

  test('缓存管理：清本书缓存释放空间；预算淘汰最久没动过的书', () async {
    Future<Directory> makeFolder(String book) async {
      final dir = Directory(
          '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName(book)}');
      await dir.create(recursive: true);
      await File('${dir.path}${Platform.pathSeparator}x.mp3').writeAsBytes(List<int>.filled(100, 1));
      return dir;
    }

    final only = await makeFolder('/听书/清本书');
    final freed = await BaiduCacheManager.instance.clearFolder('/听书/清本书');
    expect(freed, greaterThan(0));
    expect(await only.exists(), isFalse, reason: '清除本书缓存应删掉整本目录');

    final older = await makeFolder('/听书/旧书');
    await File('${older.path}${Platform.pathSeparator}x.mp3').setLastModified(DateTime(2020, 1, 1));
    final newer = await makeFolder('/听书/新书');
    await File('${newer.path}${Platform.pathSeparator}x.mp3').setLastModified(DateTime(2021, 1, 1));
    BaiduCacheManager.budgetOverrideForTesting = 150;
    expect(await BaiduCacheManager.instance.totalSize(), 200);
    await BaiduCacheManager.instance.enforceBudget();
    expect(await older.exists(), isFalse, reason: '超预算先淘汰最久没动过的书');
    expect(await newer.exists(), isTrue, reason: '较新的书保留');
    expect(await BaiduCacheManager.instance.totalSize(), lessThanOrEqualTo(150));
  });

  test('播放器起播缓冲时缓存让路：闸门打开前不下载', () async {
    final entries = [for (var i = 0; i < 2; i++) entryOf(i)];
    PlaybackIoGate.setAwaitingPlayback(true);
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: entries, startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(BaiduCacheManager.instance.pendingSnapshot(), isNotEmpty, reason: '窗口保留等闸门');
    expect(await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一'), isEmpty,
        reason: '播放器还在缓冲，缓存不能抢带宽');
    PlaybackIoGate.setAwaitingPlayback(false);
    await waitDownloads(1);
    expect(await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一'), isNotEmpty);
  });

  test('闸门等待期间换书：旧书条目不能写进新书目录', () async {
    final old = entryOf(0);
    // 与 freshNext 同 fsId 但不同文件名/目录：能区分「旧条目误写进新书目录」。
    final oldNext = BaiduEntry(
      fsId: 1001,
      path: '/听书/书一/99.mp3',
      name: '99.mp3',
      isDirectory: false,
      size: bodyOf(1).length,
      md5: BaiduCacheManager.md5OfBytes(bodyOf(1)),
    );
    final fresh = BaiduEntry(
      fsId: 1000,
      path: '/听书/书二/00.mp3',
      name: '00.mp3',
      isDirectory: false,
      size: bodyOf(0).length,
      md5: BaiduCacheManager.md5OfBytes(bodyOf(0)),
    );
    final freshNext = BaiduEntry(
      fsId: 1001,
      path: '/听书/书二/01.mp3',
      name: '01.mp3',
      isDirectory: false,
      size: bodyOf(1).length,
      md5: BaiduCacheManager.md5OfBytes(bodyOf(1)),
    );
    PlaybackIoGate.setAwaitingPlayback(true);
    // 自动预取只下后续集：每本书两集，窗口里是第 1 集（下标 1 与旧书相同）。
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书一', entries: [old, oldNext], startIndex: 0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // 播放器还在缓冲，用户换到另一本书：窗口下标同样是 1。
    BaiduCacheManager.instance.setPlaylist(folderPath: '/听书/书二', entries: [fresh, freshNext], startIndex: 0);
    PlaybackIoGate.setAwaitingPlayback(false);
    await BaiduCacheManager.instance.debugWaitIdle();

    final dir = Directory(
        '${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书二')}');
    final stale = File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(oldNext)}');
    expect(await stale.exists(), isFalse, reason: '闸门等待前的旧条目不能落到新书目录');
    expect(await File('${dir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(freshNext)}').exists(), isTrue);
  });

  test('parentOf：文件路径归到文件夹', () {
    expect(BaiduCacheManager.parentOf('/听书/书一/01.mp3'), '/听书/书一');
    expect(BaiduCacheManager.parentOf('/01.mp3'), '/');
    expect(BaiduCacheManager.parentOf('/'), '/');
  });

  group('手动缓存（用户显式发起，不受自动下载门控）', () {
    test('蜂窝+仅 Wi-Fi 下仍可整目录缓存，进度回调完整', () async {
      WebDavNetwork.status.value = WebDavNetworkType.cellular;
      expect(WebDavNetwork.allowsAutoDownload(), isFalse);
      final entries = [for (var i = 0; i < 3; i++) entryOf(i)];
      final progress = <(int, int)>[];
      final result = await BaiduCacheManager.instance.cacheEntries(
        folderPath: '/听书/书一',
        entries: entries,
        onProgress: (done, total) => progress.add((done, total)),
      );
      expect(result, (done: 3, total: 3, failed: 0));
      expect(progress.length, 3);
      expect(progress.last, (3, 3));
      expect(await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一'), hasLength(3));
    });

    test('单集缓存 cacheOne：只下指定集并写清单', () async {
      final entry = entryOf(2);
      final ok = await BaiduCacheManager.instance.cacheOne('/听书/书一', entry);
      expect(ok, isTrue);
      final records = await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一');
      expect(records, hasLength(1));
      expect(records.first.name, entry.name);
    });

    test('cancelManualCache：取消后停在下一条前，不继续下载', () async {
      final entries = [for (var i = 0; i < 4; i++) entryOf(i)];
      final result = await BaiduCacheManager.instance.cacheEntries(
        folderPath: '/听书/书一',
        entries: entries,
        onProgress: (_, _) => BaiduCacheManager.instance.cancelManualCache(),
      );
      expect(result.done, 1);
      expect(result.total, 4);
      expect(await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一'), hasLength(1));
    });

    test('与自动预取代数隔离：换书/clearPlaylist 不打断手动缓存', () async {
      final entries = [for (var i = 0; i < 3; i++) entryOf(i)];
      var cleared = false;
      final result = await BaiduCacheManager.instance.cacheEntries(
        folderPath: '/听书/书一',
        entries: entries,
        onProgress: (_, _) {
          if (!cleared) {
            cleared = true;
            BaiduCacheManager.instance.clearPlaylist();
          }
        },
      );
      expect(result.done, 3, reason: 'clearPlaylist 只 bump _epoch，不应打断手动缓存');
      expect(await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一'), hasLength(3));
    });
  });

  group('百度缓存设计优化回归', () {
    test('dlink 整集复用：分段下载大文件只解析一次直链', () async {
      var linkCalls = 0;
      final original = BaiduPanApi.httpGetJson;
      BaiduPanApi.httpGetJson = (url) async {
        linkCalls++;
        return original(url);
      };
      // 1MB 文件，服务端每次只给 256KB → 至少 4 个 206 区间。
      bodies['00.mp3'] = Uint8List.fromList(List<int>.generate(1024 * 1024, (n) => (n * 5) & 0xFF));
      maxChunk = 256 * 1024;
      final entry = entryOf(0);
      expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
      expect(linkCalls, 1, reason: '整集复用同一 dlink，403/410 才重解析');
      final cached = await BaiduCacheManager.instance.cachedFileFor(entry.fsId, entry.path);
      expect(cached, isNotNull);
      expect(await cached!.readAsBytes(), bodies['00.mp3']);
    });

    test('fsId 索引：重复命中返回同一文件并校验大小', () async {
      final entry = entryOf(1);
      expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
      final first = await BaiduCacheManager.instance.cachedFileFor(entry.fsId, entry.path);
      final second = await BaiduCacheManager.instance.cachedFileFor(entry.fsId, entry.path);
      expect(first?.path, second?.path);
      expect(await second!.length(), entry.size);
      expect(await BaiduCacheManager.instance.cachedFileFor(99999, entry.path), isNull);
    });

    test('清单串行锁：setPlaylist 与手动下载交错不丢已下好的集', () async {
      final entries = [for (var i = 0; i < 3; i++) entryOf(i)];
      final manual = BaiduCacheManager.instance.cacheEntries(
        folderPath: '/听书/书一',
        entries: entries,
      );
      for (var i = 0; i < 10; i++) {
        BaiduCacheManager.instance.setPlaylist(
          folderPath: '/听书/书一',
          entries: entries,
          startIndex: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final result = await manual;
      expect(result.done, 3);
      final records = await BaiduCacheManager.instance.cachedRecordsFor('/听书/书一');
      expect(records, hasLength(3), reason: '并发落盘不得互相覆盖清单里的已缓存集');
    });

    test('有效缓存/残片统计拆分 + clearAll 清掉根目录散文件', () async {
      final entry = entryOf(0);
      expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
      final base = BaiduCacheManager.instance.baseDir!;
      final stray = File('${base.path}${Platform.pathSeparator}stray.part');
      await stray.writeAsBytes([1, 2, 3]);
      expect(await BaiduCacheManager.instance.validCacheSize(), entry.size);
      expect(await BaiduCacheManager.instance.fragmentSize(), 3);
      final freed = await BaiduCacheManager.instance.clearAll();
      expect(freed, entry.size + 3);
      expect(await stray.exists(), isFalse);
      expect(await BaiduCacheManager.instance.totalSize(), 0);
    });

    test('预算淘汰按 usedAt 而非文件 mtime（旧书 mtime 更新也先淘汰）', () async {
      final old = BaiduEntry(
        fsId: 1000,
        path: '/听书/旧书/00.mp3',
        name: '00.mp3',
        isDirectory: false,
        size: bodyOf(0).length,
        md5: BaiduCacheManager.md5OfBytes(bodyOf(0)),
      );
      final fresh = BaiduEntry(
        fsId: 1001,
        path: '/听书/新书/01.mp3',
        name: '01.mp3',
        isDirectory: false,
        size: bodyOf(1).length,
        md5: BaiduCacheManager.md5OfBytes(bodyOf(1)),
      );
      expect(await BaiduCacheManager.instance.cacheOne('/听书/旧书', old), isTrue);
      expect(await BaiduCacheManager.instance.cacheOne('/听书/新书', fresh), isTrue);

      final base = BaiduCacheManager.instance.baseDir!;
      Future<void> setUsedAt(String folder, String iso) async {
        final dir = Directory('${base.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName(folder)}');
        final file = File('${dir.path}${Platform.pathSeparator}manifest.json');
        final decoded = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        decoded['usedAt'] = iso;
        await file.writeAsString(jsonEncode(decoded));
      }

      await setUsedAt('/听书/旧书', '2020-01-01T00:00:00.000');
      await setUsedAt('/听书/新书', '2025-01-01T00:00:00.000');
      final oldDir = Directory('${base.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/旧书')}');
      final oldFile = File('${oldDir.path}${Platform.pathSeparator}${BaiduCacheManager.cacheFileName(old)}');
      // 故意让旧书文件 mtime 比新书还新：usedAt 必须优先。
      await oldFile.setLastModified(DateTime(2030));

      final total = await BaiduCacheManager.instance.totalSize();
      BaiduCacheManager.budgetOverrideForTesting = total ~/ 2;
      await BaiduCacheManager.instance.enforceBudget();
      expect(await oldFile.exists(), isFalse, reason: 'usedAt 更旧的书先被淘汰');
      expect(await BaiduCacheManager.instance.cachedEntriesFor('/听书/新书'), hasLength(1));
    });

    test('坏清单不污染内存缓存，下载收尾可自愈', () async {
      final entry = entryOf(0);
      final dir = Directory(
          '${BaiduCacheManager.instance.baseDir!.path}${Platform.pathSeparator}${BaiduCacheManager.folderDirName('/听书/书一')}');
      await dir.create(recursive: true);
      await File('${dir.path}${Platform.pathSeparator}manifest.json').writeAsString('{broken');
      expect(await BaiduCacheManager.instance.cachedEntriesFor('/听书/书一'), isEmpty);
      expect(await BaiduCacheManager.instance.cacheOne('/听书/书一', entry), isTrue);
      expect(await BaiduCacheManager.instance.cachedEntriesFor('/听书/书一'), hasLength(1));
    });

    test('手动整目录缓存任务持久化：进行中可查、完成后清除', () async {
      const key = 'baidu_cache_manual_queue_v1';
      final entries = [for (var i = 0; i < 3; i++) entryOf(i)];
      final pending = BaiduCacheManager.instance.cacheEntries(
        folderPath: '/听书/书一',
        entries: entries,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(SPUtils.prefs?.getString(key), isNotNull);
      await pending;
      expect(SPUtils.prefs?.getString(key), isNull);
    });
  });
}
