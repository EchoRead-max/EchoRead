import 'dart:io';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_scan.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 音频扫描：段表缓存的读写与版本失效（etag/size 换了就重扫）、原生通道不在
/// 时的自动关闭；以及静音跳过/响度均衡的纯函数。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;

  final pathChannel = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = Directory.systemTemp.createTempSync('audio_scan_');
    WebDavAudioScan.setRootForTesting(Directory('${temp.path}${Platform.pathSeparator}webdav_silence'));
    WebDavAudioScan.nativeScanForTesting = null;
    // 缓存根指向临时目录；path_provider 通道返回它（existingBookDir 需要真实路径）。
    WebDavCacheManager.cacheRootOverride = '${temp.path}${Platform.pathSeparator}cache';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        pathChannel, (call) async => '${temp.path}${Platform.pathSeparator}cache');
  });

  tearDown(() async {
    WebDavAudioScan.setRootForTesting(null);
    WebDavAudioScan.nativeScanForTesting = null;
    WebDavCacheManager.cacheRootOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(pathChannel, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  const entry = WebDavEntry(hrefPath: '/书/01.m4b', name: '01.m4b', isCollection: false);

  test('扫描结果落盘、读缓存命中；etag/size 换了 → 缓存失效', () async {
    var calls = 0;
    WebDavAudioScan.nativeScanForTesting = (file) async {
      calls++;
      return const WebDavAudioScanTable(segments: [[0, 800]], meanDbfs: -18.0);
    };

    // 造出缓存书目录 + 本地音频文件（existingBookDir 按 scope/djb2 找）。
    final cacheRoot = Directory('${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}webdav_cache');
    // 目录名与 WebDavCacheManager.bookDirName 同构：<djb2>_<书名截 24>
    final bookDir = Directory('${cacheRoot.path}${Platform.pathSeparator}scope1${Platform.pathSeparator}${WebDavApi.djb2Hex('/书')}_书')..createSync(recursive: true);
    File('${bookDir.path}${Platform.pathSeparator}01.m4b').writeAsBytesSync(List<int>.filled(64, 7));

    // 首次扫描：通道注入、走通、写表。
    final first = await WebDavAudioScan.scanFile(
      const WebDavConfig(
        scheme: 'https',
        host: 'audio.dganmai.com',
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      ),
      '/书',
      entry,
      scopeKey: 'scope1',
    );
    expect(first, isNotNull);
    expect(first!.segments, [[0, 800]]);
    expect(first.meanDbfs, -18.0);
    expect(calls, 1);

    // 第二次：缓存命中，不再调通道。
    final second = await WebDavAudioScan.scanFile(
      const WebDavConfig(
        scheme: 'https',
        host: 'audio.dganmai.com',
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      ),
      '/书',
      entry,
      scopeKey: 'scope1',
    );
    expect(calls, 1, reason: '缓存命中不重扫');
    expect(second!.segments, [[0, 800]]);

    // 服务器文件换了（etag 变了）→ 缓存失效 → 重扫。
    final moved = WebDavEntry(hrefPath: entry.hrefPath, name: entry.name, isCollection: false, etag: '"new"', contentLength: 5);
    final third = await WebDavAudioScan.scanFile(
      const WebDavConfig(
        scheme: 'https',
        host: 'audio.dganmai.com',
        port: 8443,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      ),
      '/书',
      moved,
      scopeKey: 'scope1',
    );
    expect(calls, 2, reason: '版本失效重扫');
    expect(third, isNotNull);
    // 旧表存了 ETag、当前清单条目没有版本：不能把旧表当成命中。
    expect(
      WebDavAudioScan.loadCached('scope1', entry),
      isNull,
      reason: '一侧有版本、另一侧没有，无法证明是同一份文件，必须重扫',
    );

    // 没有 ETag 的服务器：用 Last-Modified 兜底。
    const lmConfig = WebDavConfig(
      scheme: 'https',
      host: 'audio.dganmai.com',
      port: 8443,
      rootPath: '/dav',
      username: 'u',
      password: '',
      rememberPassword: false,
    );
    const lmEntry = WebDavEntry(
      hrefPath: '/书/01.m4b',
      name: '01.m4b',
      isCollection: false,
      lastModified: 'Mon, 01 Jan 2024 00:00:00 GMT',
    );
    await WebDavAudioScan.scanFile(lmConfig, '/书', lmEntry, scopeKey: 'scope1');
    expect(WebDavAudioScan.loadCached('scope1', lmEntry), isNotNull, reason: 'LM 相同可命中');
    // 大小也是版本信息：一侧有 size、另一侧没有，同样不能证明是同一份文件。
    const lmSized = WebDavEntry(
      hrefPath: '/书/01.m4b',
      name: '01.m4b',
      isCollection: false,
      lastModified: 'Mon, 01 Jan 2024 00:00:00 GMT',
      contentLength: 10,
    );
    expect(WebDavAudioScan.loadCached('scope1', lmSized), isNull, reason: '缓存没记 size、当前有 size：必须重扫');
    await WebDavAudioScan.scanFile(lmConfig, '/书', lmSized, scopeKey: 'scope2');
    expect(WebDavAudioScan.loadCached('scope2', lmEntry), isNull, reason: '缓存记了 size、当前没 size：必须重扫');
    expect(
      WebDavAudioScan.loadCached('scope1', entry),
      isNull,
      reason: '旧表带 LM、当前条目没有版本：必须重扫',
    );
    const lmMoved = WebDavEntry(
      hrefPath: '/书/01.m4b',
      name: '01.m4b',
      isCollection: false,
      lastModified: 'Tue, 02 Jan 2024 00:00:00 GMT',
    );
    expect(WebDavAudioScan.loadCached('scope1', lmMoved), isNull, reason: 'LM 变了必须重扫');
  });

  test('init() 生产路径：段表目录从 cacheRoot 建好，扫描结果能落盘并被读回', () async {
    // 不走测试注入：模拟 main() 里的真实初始化。
    WebDavAudioScan.setRootForTesting(null);
    await WebDavAudioScan.init();
    var calls = 0;
    WebDavAudioScan.nativeScanForTesting = (file) async {
      calls++;
      return const WebDavAudioScanTable(segments: [[100, 900]], meanDbfs: -20.0);
    };
    final cacheRoot = Directory('${temp.path}${Platform.pathSeparator}cache${Platform.pathSeparator}webdav_cache');
    final bookDir = Directory(
      '${cacheRoot.path}${Platform.pathSeparator}scope1${Platform.pathSeparator}${WebDavCacheManager.bookDirName('/书')}',
    )..createSync(recursive: true);
    File('${bookDir.path}${Platform.pathSeparator}01.m4b').writeAsBytesSync(List<int>.filled(64, 7));

    const config = WebDavConfig(
      scheme: 'https',
      host: 'audio.dganmai.com',
      port: 8443,
      rootPath: '/dav',
      username: 'u',
      password: '',
      rememberPassword: false,
    );
    final table = await WebDavAudioScan.scanFile(config, '/书', entry, scopeKey: 'scope1');
    expect(table, isNotNull);
    expect(calls, 1);

    // init 没被调用时 _root 恒为 null、这里永远读不到：现在必须命中磁盘缓存。
    final cached = WebDavAudioScan.loadCached('scope1', entry);
    expect(cached, isNotNull);
    expect(cached!.segments, [[100, 900]]);
  });

  test('原生通道不在（测试环境无 mock）：返回 null，不抛', () async {
    // 关闭段表缓存目录（_root null 时 loadCached null；scan 走通道会抛 MissingPlugin → null）
    WebDavAudioScan.setRootForTesting(null);
    final table = await WebDavAudioScan.scanFile(
      const WebDavConfig(
        scheme: 'https',
        host: '127.0.0.1',
        port: 1,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      ),
      '/书',
      const WebDavEntry(hrefPath: '/书/01.m4b', name: '01.m4b', isCollection: false),
    );
    expect(table, isNull, reason: '通道不在 → 功能自动关闭');
  });

  test('静音跳过判定：落段跳到段尾 +80ms；段尾附近/段外不动；刚跳过的不重复', () {
    const segments = [[0, 800], [2000, 3000]];
    // 落在第 1 段 → 跳到段尾 +80
    expect(
      silenceSeekTargetMs(segmentsMs: segments, positionMs: 300),
      880,
    );
    // 落在第 2 段
    expect(
      silenceSeekTargetMs(segmentsMs: segments, positionMs: 2500),
      3080,
    );
    // 段尾附近（≥ end-80）不动：快出段了，别折腾
    expect(silenceSeekTargetMs(segmentsMs: segments, positionMs: 790), isNull);
    // 段外不动
    expect(silenceSeekTargetMs(segmentsMs: segments, positionMs: 1500), isNull);
    // 刚 seek 过到 880（±1 秒内同段）→ 不重复
    expect(
      silenceSeekTargetMs(segmentsMs: segments, positionMs: 400, lastSeekTargetMs: 880),
      isNull,
    );
    // 空表/无表
    expect(silenceSeekTargetMs(segmentsMs: null, positionMs: 100), isNull);
    expect(silenceSeekTargetMs(segmentsMs: [], positionMs: 100), isNull);
  });

  test('响度均衡系数：只压不抬；测量值缺失 → 1.0', () {
    expect(loudnessVolumeFactor(null), 1.0);
    expect(loudnessVolumeFactor(-30), 1.0, reason: '比目标安静：不动');
    expect(loudnessVolumeFactor(-16), 1.0, reason: '正好在目标：不动');
    final f = loudnessVolumeFactor(-10);
    expect(f, lessThan(1.0));
    expect(f, greaterThan(0.05));
    // 响 6dB → 系数 = 10^(-6/20) ≈ 0.501
    expect(f, closeTo(0.501, 0.01));
    expect(loudnessVolumeFactor(0), closeTo(0.158, 0.01), reason: '0dBFS 比 -16 目标响 16dB');
  });

  test('skip 设置序列化：新字段（静音/响度）round trip；全关视为空', () {
    const settings = WebDavSkipSettings(skipSilence: true, loudnessNormalize: true);
    expect(settings.isEmpty, isFalse);
    final round = WebDavSkipSettings.fromJson(settings.toJson())!;
    expect(round.skipSilence, isTrue);
    expect(round.loudnessNormalize, isTrue);
    expect(round.introEnabled, isFalse);

    const legacy = WebDavSkipSettings(introEnabled: true, introSeconds: 30);
    final legacyRound = WebDavSkipSettings.fromJson(legacy.toJson())!;
    expect(legacyRound.introEnabled, isTrue);
    expect(legacyRound.skipSilence, isFalse, reason: '旧数据没有新字段：按关处理');
    expect(legacyRound.isEmpty, isFalse);

    expect(const WebDavSkipSettings().isEmpty, isTrue, reason: '四个开关全关 → 空设置');
  });
}
