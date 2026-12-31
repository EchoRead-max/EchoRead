import 'dart:convert';

import 'package:echoread/business/player/player_queue_coordinator.dart';
import 'package:echoread/business/player/player_subtitle_sheet.dart';
import 'package:echoread/business/player/subtitle_sync.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_detail_page.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_progress_backup.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 耐久与环境矩阵测试（用确定性的状态机/持久化模拟替代长跑，真机 8h 连播等见 docs/REAL_DEVICE_CHECKLIST.md）。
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
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavEnergySaver.overrideForTesting = null;
    WebDavPrefs.setWifiOnly(true);
  });

  tearDown(() {
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
    WebDavEnergySaver.overrideForTesting = null;
    PlayerQueueCoordinator.resetForTesting();
  });

  test('500 次连续切集：队列写严格串行不重叠、最新意图胜出且锁最终释放', () async {
    PlayerQueueCoordinator.resetForTesting();
    var activeInside = 0;
    var maxActiveInside = 0;
    var installedEpisode = -1;
    var bodyExecutions = 0;
    final futures = <Future<void>>[];

    for (var i = 0; i < 500; i++) {
      // 每次点「下一集」都会递增 epoch；旧 body 进锁时若发现 epoch 已过时只记账不装队列。
      final epochAtRequest = PlayerQueueCoordinator.epoch + 1;
      futures.add(PlayerQueueCoordinator.runWrite('switch_episode_$i', () async {
        activeInside++;
        if (activeInside > maxActiveInside) maxActiveInside = activeInside;
        bodyExecutions++;
        await Future<void>.delayed(Duration.zero);
        if (PlayerQueueCoordinator.epoch == epochAtRequest) {
          installedEpisode = i;
        }
        activeInside--;
      }));
    }
    await Future.wait(futures);

    expect(maxActiveInside, 1, reason: '任何时刻只允许一个队列写 body 执行，防并发 setAudioSources');
    expect(bodyExecutions, 500, reason: 'FIFO 锁不丢任务');
    expect(installedEpisode, 499, reason: '最终生效的必须是最后一次切集意图');
    expect(PlayerQueueCoordinator.busy, isFalse);
    expect(PlayerQueueCoordinator.queueWriteInFlight, isFalse);

    // 队列写之后再插普通控制命令仍可用，不死锁
    var controlRan = false;
    await PlayerQueueCoordinator.runCommand('pause', () async {
      controlRan = true;
      return true;
    });
    expect(controlRan, isTrue);
  });

  test('100 次断网/蜂窝/低电/恢复循环：门控矩阵准确且进度写盘零丢失', () async {
    final scope = WebDavApi(config).scopeKey;
    for (var cycle = 0; cycle < 100; cycle++) {
      // 离线
      WebDavNetwork.status.value = WebDavNetworkType.offline;
      expect(WebDavNetwork.isOffline, isTrue);
      expect(WebDavNetwork.allowsAutoDownload(), isFalse, reason: 'cycle $cycle offline 禁止自动缓存');

      // 蜂窝 + 仅 Wi-Fi 开关
      WebDavNetwork.status.value = WebDavNetworkType.cellular;
      WebDavPrefs.setWifiOnly(true);
      expect(WebDavNetwork.allowsAutoDownload(), isFalse, reason: '仅 Wi-Fi 开启时蜂窝不自动下');
      WebDavPrefs.setWifiOnly(false);
      WebDavEnergySaver.overrideForTesting = () => false;
      expect(WebDavNetwork.allowsAutoDownload(), isTrue, reason: '关闭仅 Wi-Fi 且非低电时蜂窝允许');
      WebDavEnergySaver.overrideForTesting = () => true;
      expect(WebDavNetwork.allowsAutoDownload(), isFalse, reason: '低电量让路优先级高于蜂窝放行');

      // 恢复 Wi-Fi 并写进度（模拟断网恢复后补存进度）
      WebDavNetwork.status.value = WebDavNetworkType.wifi;
      WebDavEnergySaver.overrideForTesting = () => false;
      expect(WebDavNetwork.allowsAutoDownload(), isTrue);

      final bookIndex = cycle % 5;
      WebDavStore.saveProgress(
        WebDavProgress(
          bookPath: '/dav/书$bookIndex',
          fileIndex: cycle,
          fileName: 'ep$cycle.mp3',
          filePath: 'ep$cycle.mp3',
          positionInFile: (cycle * 17).toDouble(),
          fileDuration: 3600,
          fileCount: 120,
          updatedAt: '2026-12-31T12:00:00.000',
        ),
        scopeKey: scope,
      );
    }
    await WebDavStore.flushWrites();
    for (var b = 0; b < 5; b++) {
      final p = WebDavStore.loadProgress('/dav/书$b', scopeKey: scope);
      expect(p, isNotNull);
      // 最后一个写到书 b 的 cycle 是 95+b（cycle%5==b 最大者）
      expect(p!.fileIndex, 95 + b);
      expect(p.positionInFile, (95 + b) * 17);
    }
  });

  test('30 次进程强杀冷启模拟：从持久化快照重建 SP，进度/书签/删除墓碑保持一致', () async {
    final scope = WebDavApi(config).scopeKey;
    var currentSp = SPUtils.prefs!;

    Map<String, Object> snapshotDisk() {
      final snap = <String, Object>{};
      for (final key in currentSp.getKeys()) {
        final v = currentSp.get(key);
        if (v != null) snap[key] = v;
      }
      return snap;
    }

    for (var restart = 0; restart < 30; restart++) {
      WebDavStore.saveProgress(
        WebDavProgress(
          bookPath: '/dav/耐久书',
          fileIndex: restart,
          fileName: '$restart.mp3',
          filePath: '$restart.mp3',
          positionInFile: restart * 10.0,
          fileDuration: 600,
          fileCount: 60,
          updatedAt: '2026-12-31T12:00:00.000',
        ),
        scopeKey: scope,
      );
      final bm = WebDavBookmark(
        bookPath: '/dav/耐久书',
        filePath: '5.mp3',
        fileIndex: 5,
        positionSeconds: 50,
        label: '第$restart 轮书签',
        episodeTitle: '5',
        createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000 + restart * 1000),
      );
      WebDavBookmarks.add(bm, scopeKey: scope);
      // 偶数轮把刚加的书签删掉，留下墓碑；奇数轮再验证没复活
      if (restart.isEven) {
        WebDavBookmarks.remove('/dav/耐久书', bm, scopeKey: scope);
      }
      await WebDavStore.flushWrites();
      await WebDavBookmarks.flushWrites();

      // 模拟进程被杀：磁盘 SP 快照不变，换掉内存里的 SharedPreferences 实例
      final disk = snapshotDisk();
      SharedPreferences.setMockInitialValues(disk);
      currentSp = await SharedPreferences.getInstance();
      SPUtils.prefs = currentSp;

      final p = WebDavStore.loadProgress('/dav/耐久书', scopeKey: scope);
      expect(p?.fileIndex, restart);
      final bookmarks = WebDavBookmarks.loadAll(
        scopeKey: scope,
        knownBookPaths: const ['/dav/耐久书'],
      );
      if (restart.isEven) {
        expect(bookmarks.where((b) => b.label == '第$restart 轮书签'), isEmpty, reason: '已删书签冷启后不得复活');
      } else {
        expect(bookmarks.where((b) => b.label == '第$restart 轮书签'), hasLength(1));
      }
    }

    // 旧备份含已被本机删除的书签 → merge 后依然被墓碑拦截
    final deletedBm = WebDavBookmark(
      bookPath: '/dav/耐久书',
      filePath: '5.mp3',
      fileIndex: 5,
      positionSeconds: 50,
      label: '第28轮书签',
      episodeTitle: '5',
      createdAt: DateTime.fromMillisecondsSinceEpoch(1700000000000 + 28 * 1000),
    );
    WebDavProgressBackup.merge(WebDavBackupData(
      at: '2026-12-31T12:00:00Z',
      progress: const [],
      favorites: const [],
      books: const [],
      bookmarks: [deletedBm],
      bookmarkTombstones: WebDavBookmarks.loadTombstones(scopeKey: scope),
      skipSettings: const {},
    ));
    final afterMerge = WebDavBookmarks.loadAll(
      scopeKey: scope,
      knownBookPaths: const ['/dav/耐久书'],
    );
    expect(afterMerge.any((b) => b.label == '第28轮书签'), isFalse);
  });

  test('环境矩阵：5 种网络 × wifiOnly × 低电量让路的自动下载许可真值表', () {
    WebDavNetwork.serverReachable.value = true;
    final expected = <(WebDavNetworkType, bool, bool, bool)>[
      (WebDavNetworkType.wifi, true, false, true),
      (WebDavNetworkType.wifi, false, true, false), // 低电让路
      (WebDavNetworkType.cellular, true, false, false),
      (WebDavNetworkType.cellular, false, false, true),
      (WebDavNetworkType.other, true, false, false),
      (WebDavNetworkType.other, false, false, true),
      (WebDavNetworkType.offline, false, false, false),
      (WebDavNetworkType.unknown, false, false, false),
    ];
    for (final (type, wifiOnly, energyBlocking, allow) in expected) {
      WebDavNetwork.status.value = type;
      WebDavPrefs.setWifiOnly(wifiOnly);
      WebDavEnergySaver.overrideForTesting = () => energyBlocking;
      expect(WebDavNetwork.allowsAutoDownload(), allow, reason: '$type wifiOnly=$wifiOnly lowPower=$energyBlocking');
    }
    // 服务器不可达标记
    WebDavNetwork.serverReachable.value = false;
    expect(WebDavNetwork.canReachServer, isFalse);
    WebDavNetwork.serverReachable.value = true;
  });

  test('旧版 v1 备份（无书签/墓碑/跳过设置字段，混脏数据）解析合并容错', () {
    final legacy = jsonEncode({
      'version': 1,
      'exportedAt': '2025-05-01T00:00:00Z',
      'progress': [
        {
          'bookPath': '/dav/老书',
          'fileIndex': 2,
          'fileName': '03.mp3',
          'filePath': '03.mp3',
          'positionInFile': 45.5,
          'fileDuration': 300,
          'fileCount': 10,
          'updatedAt': '2025-05-01T00:00:00.000',
        },
        {'broken': true}, // 脏条目跳过不抛异常
      ],
      'favorites': ['《老书》'],
    });
    final parsed = WebDavProgressBackup.parse(legacy);
    expect(parsed, isNotNull);
    expect(parsed!.bookmarks, isEmpty);
    expect(parsed.bookmarkTombstones, isEmpty);
    expect(parsed.skipSettings, isEmpty);
    expect(WebDavProgressBackup.parse('not json at all'), isNull);
  });

  testWidgets('小屏 320×568 + 1.6 倍大字体：详情页（含搜索/缓存按钮/定位）与字幕面板无溢出', (tester) async {
    tester.view.physicalSize = const Size(640, 1136);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    const book = '/dav/小屏书';
    WebDavMetadata.save(book, const WebDavMeta(title: '小屏书', author: '', description: '', coverUrl: ''));
    final entries = <WebDavEntry>[
      for (var i = 1; i <= 30; i++)
        WebDavEntry(
          hrefPath: '$book/第$i集很正式的章节名称.mp3',
          name: '第$i集很正式的章节名称.mp3',
          isCollection: false,
          contentLength: 1048576,
        ),
    ];
    WebDavDirCache.put(WebDavApi(config), book, entries);
    WebDavStore.saveProgress(
      WebDavProgress(
        bookPath: book,
        fileIndex: 1,
        fileName: entries[1].name,
        filePath: entries[1].name,
        positionInFile: 30,
        fileDuration: 300,
        fileCount: 30,
        updatedAt: '2026-12-30T10:00:00.000',
      ),
    );

    await tester.pumpWidget(GetMaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
        child: const WebDavBookDetailPage(config: config, bookPath: book, bookName: '小屏书'),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 800));
    expect(tester.takeException(), isNull, reason: '详情页在 320dp 宽 + 1.6 倍字体下不应 RenderFlex overflow');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
        child: Scaffold(
          body: PlayerSubtitleSheet(
            mediaItem: null,
            positionStream: const Stream<Duration>.empty(),
            initialPosition: Duration.zero,
            cuesLoader: (item, {bool forceRefresh = false}) async => const [
              SubtitleCue(startMs: 0, endMs: 60000, text: '长字幕第一句用于验证小屏大字体排版不会溢出屏幕边界'),
            ],
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull, reason: '字幕面板在小屏 + 1.6 倍字体下不应 RenderFlex overflow');
  });
}

