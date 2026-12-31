import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/player_subtitle_sheet.dart';
import 'package:echoread/business/player/subtitle_sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SubtitleParser', () {
    test('LRC：多时间标签、offset、增强词标签剥离、冒号厘秒与段尾', () {
      const raw = '\uFEFF[offset:+500]\n'
          '[ti:标题]\n'
          '[00:01.00][00:05.5] 副歌 \n'
          '[00:02.00]<00:02:10>早<00:02:20>安\n';
      final cues = SubtitleParser.parseLrc(raw, tailMs: 3000);
      expect(cues, hasLength(3));
      expect(cues[0].startMs, 1500);
      expect(cues[0].endMs, 2500);
      expect(cues[0].text, '副歌');
      expect(cues[1].startMs, 2500);
      expect(cues[1].endMs, 6000);
      expect(cues[1].text, '早安', reason: '增强型词标签应剥离');
      expect(cues[2].startMs, 6000);
      expect(cues[2].endMs, 9000, reason: '最后一条用 tailMs 收尾');
      expect(SubtitleParser.parseLrc('[00:01:50]厘秒')[0].startMs, 1500);
    });

    test('LRC：负 offset 截断到 0，同一毫秒多条合并为多行文本', () {
      final cues = SubtitleParser.parseLrc('[offset:-500]\n[00:00.10]A\n[00:01.00]B\n[00:01.00]C');
      expect(cues, hasLength(2));
      expect(cues[0].startMs, 0, reason: '100-500=-400 截断为 0');
      expect(cues[0].endMs, 500);
      expect(cues[1].startMs, 500);
      expect(cues[1].text, 'B\nC');
    });

    test('SRT：CRLF/BOM、序号、省略小时、点/逗号毫秒、HTML 与 ASS 标签、乱序排序', () {
      const raw = '\uFEFF5\r\n'
          '01:02:03.500 --> 01:02:05,000 X1:100 Y1:200\r\n'
          '{\\pos(10,20)}<i>世界</i>\r\n'
          '第二行\r\n\r\n'
          '00:01.250 --> 00:02.0\n'
          '<font color="#fff">你好</font>\n\r\n'
          '99\n'
          '00:10.00 --> 00:09.00\n'
          'end<=start 丢弃\n\r\n'
          'bad --> timing\n'
          '没有时间格式\n';
      final cues = SubtitleParser.parse(raw);
      expect(cues, hasLength(2));
      expect(cues[0].startMs, 1250);
      expect(cues[0].endMs, 2000);
      expect(cues[0].text, '你好');
      expect(cues[1].startMs, 3723500);
      expect(cues[1].endMs, 3725000);
      expect(cues[1].text, '世界\n第二行');
    });

    test('indexAt：边界左闭右开、间隙 -1、offsetMs 对齐', () {
      const cues = [
        SubtitleCue(startMs: 1000, endMs: 2000, text: 'a'),
        SubtitleCue(startMs: 3000, endMs: 4000, text: 'b'),
      ];
      expect(SubtitleParser.indexAt(cues, 999), -1);
      expect(SubtitleParser.indexAt(cues, 1000), 0);
      expect(SubtitleParser.indexAt(cues, 1999), 0);
      expect(SubtitleParser.indexAt(cues, 2000), -1);
      expect(SubtitleParser.indexAt(cues, 3500), 1);
      // offsetMs=+500：字幕整体延后 0.5s，播放到 2600 时按 2100 对齐仍落在间隙；
      // 播放到 3600 时按 3100 对齐命中第二条。
      expect(SubtitleParser.indexAt(cues, 3600, offsetMs: 500), 1);
      expect(SubtitleParser.indexAt(cues, 1550, offsetMs: 500), 0);
      expect(SubtitleParser.indexAt(const [], 1000), -1);
    });
  });

  group('SubtitleLoader', () {
    final item = MediaItem(
      id: 'ep1',
      title: '第一集',
      extras: const {
        'webdavBookPath': '/books/novel',
        'webdavFilePath': 'sub/dir/01.mp3',
        'webdavScopeKey': 'scopeA',
      },
    );

    tearDown(SubtitleLoader.resetForTesting);

    test('sidecarPath / remoteSidecarHref / isApplicable 边界', () {
      expect(SubtitleLoader.sidecarPath('a/b.mp3', '.lrc'), 'a/b.lrc');
      expect(SubtitleLoader.sidecarPath('a.win/final.tar.mp3', '.srt'), 'a.win/final.tar.srt');
      expect(SubtitleLoader.sidecarPath('dir.noext/file', '.lrc'), 'dir.noext/file.lrc');
      expect(SubtitleLoader.sidecarPath('C:\\music\\x.mp3', '.lrc'), 'C:\\music\\x.lrc');
      expect(SubtitleLoader.remoteSidecarHref('/books/novel/', '/sub/01.mp3', '.lrc'), '/books/novel/sub/01.lrc');
      expect(SubtitleLoader.isApplicable(item), isTrue);
      expect(SubtitleLoader.isApplicable(const MediaItem(id: 'x', title: 'x')), isFalse);
    });

    test('优先级：本地 lrc > 本地 srt > 远端 lrc；命中后缓存、负缓存与 forceRefresh', () async {
      final localCalls = <String>[];
      final remoteCalls = <String>[];
      SubtitleLoader.localReaderOverride = (bookPath, scopeKey, relPath, ext) async {
        localCalls.add(ext);
        if (relPath.endsWith('02.mp3')) return null;
        return ext == '.srt' ? '[00:01.00]本地SRT' : null; // 本地 lrc 不存在
      };
      SubtitleLoader.remoteLoaderOverride = (scopeKey, bookPath, relPath, ext) async {
        remoteCalls.add(ext);
        if (relPath.endsWith('02.mp3')) return null;
        return '[00:00:02]远端LRC';
      };

      final first = await SubtitleLoader.loadForMediaItem(item);
      expect(first.single.text, '本地SRT');
      expect(localCalls, ['.lrc', '.srt']);
      expect(remoteCalls, isEmpty, reason: '本地已命中不应请求远端');

      final cached = await SubtitleLoader.loadForMediaItem(item);
      expect(identical(first, cached), isTrue);
      expect(localCalls, hasLength(2), reason: '缓存命中不再读盘');

      // 另一集全部找不到 → 负缓存 60s 内不重复请求
      final missItem = item.copyWith(extras: {...item.extras!, 'webdavFilePath': 'sub/02.mp3'});
      localCalls.clear();
      expect(await SubtitleLoader.loadForMediaItem(missItem), isEmpty);
      final callsAfterMiss = localCalls.length + remoteCalls.length;
      expect(await SubtitleLoader.loadForMediaItem(missItem), isEmpty);
      expect(localCalls.length + remoteCalls.length, callsAfterMiss);

      // forceRefresh 清缓存重新拉，此时本地 lrc 出现
      SubtitleLoader.localReaderOverride = (bookPath, scopeKey, relPath, ext) async {
        localCalls.add(ext);
        return ext == '.lrc' ? '[00:01.00]新LRC' : null;
      };
      final refreshed = await SubtitleLoader.loadForMediaItem(item, forceRefresh: true);
      expect(refreshed.single.text, '新LRC');
    });

    test('本地与远端都没有 lrc 时才退到远端 srt；不适用 item 直接返回空', () async {
      final remoteExts = <String>[];
      SubtitleLoader.localReaderOverride = (_, _, _, _) async => null;
      SubtitleLoader.remoteLoaderOverride = (_, _, _, ext) async {
        remoteExts.add(ext);
        return ext == '.srt' ? '1\n00:00:01,000 --> 00:00:02,000\n远端SRT' : null;
      };
      final cues = await SubtitleLoader.loadForMediaItem(item);
      expect(cues.single.text, '远端SRT');
      expect(remoteExts, ['.lrc', '.srt']);

      expect(await SubtitleLoader.loadForMediaItem(const MediaItem(id: 'local', title: 'local')), isEmpty);
    });
  });

  group('PlayerSubtitleSheet', () {
    const cues = [
      SubtitleCue(startMs: 0, endMs: 5000, text: '第一句歌词'),
      SubtitleCue(startMs: 5000, endMs: 10000, text: '第二句歌词'),
      SubtitleCue(startMs: 10000, endMs: 15000, text: '第三句歌词'),
    ];

    testWidgets('高亮当前句、流更新切句、±偏移补偿跳转与刷新', (tester) async {
      final controller = StreamController<Duration>.broadcast();
      addTearDown(controller.close);
      final seeks = <Duration>[];
      final forceFlags = <bool>[];
      var call = 0;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PlayerSubtitleSheet(
            mediaItem: const MediaItem(id: 'm1', title: 'm1'),
            positionStream: controller.stream,
            initialPosition: const Duration(seconds: 6),
            onSeek: seeks.add,
            cuesLoader: (item, {bool forceRefresh = false}) async {
              call++;
              forceFlags.add(forceRefresh);
              return cues;
            },
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();

      TextStyle? styleOf(String s) => tester.widget<Text>(find.text(s)).style;
      expect(styleOf('第二句歌词')?.fontWeight, FontWeight.w700);
      expect(styleOf('第一句歌词')?.fontWeight, FontWeight.w400);

      controller.add(const Duration(seconds: 11));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(styleOf('第三句歌词')?.fontWeight, FontWeight.w700);
      expect(styleOf('第二句歌词')?.fontWeight, FontWeight.w400);

      // 点击第二句（startMs=5000）默认跳到 5s
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_cue_1')));
      expect(seeks.last, const Duration(seconds: 5));

      // +0.5s 偏移后点击第二句跳到 5.5s；label 显示 +0.5s
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_offset_plus')));
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey<String>('subtitle_offset_label'))).data, '+0.5s');
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_cue_1')));
      expect(seeks.last, const Duration(milliseconds: 5500));

      // -0.5s 两次回到 -0.5s 净额（先减一次回到 0，再减一次到 -0.5）
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_offset_minus')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_offset_minus')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_cue_0')));
      expect(seeks.last, Duration.zero, reason: 'cue.startMs=0 与负偏移相加后 clamp 到 0');

      final callsBeforeRefresh = call;
      await tester.tap(find.byKey(const ValueKey<String>('subtitle_refresh')));
      await tester.pump();
      await tester.pump();
      expect(call, callsBeforeRefresh + 1);
      expect(forceFlags.last, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无字幕时展示空态提示且无异常', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PlayerSubtitleSheet(
            mediaItem: null,
            positionStream: const Stream<Duration>.empty(),
            initialPosition: Duration.zero,
            cuesLoader: (item, {bool forceRefresh = false}) async => const [],
          ),
        ),
      ));
      await tester.pump();
      await tester.pump();
      expect(find.text('player.subtitle_empty'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
