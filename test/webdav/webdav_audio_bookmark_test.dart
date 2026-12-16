import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_info.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书签的存取 + 音频文件头解析（mp3 帧头 / mp4 原子树）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  group('书签', () {
    test('加一条在最前；同一集多条共存；上限 50 条丢最旧', () {
      for (var i = 0; i < 55; i++) {
        WebDavBookmarks.add(WebDavBookmark(
          bookPath: '/dav/书',
          filePath: '$i.mp3',
          fileIndex: i,
          positionSeconds: 30,
          label: '$i',
          episodeTitle: '',
          createdAt: DateTime(2026, 12, 14).add(Duration(minutes: i)),
        ));
      }
      final list = WebDavBookmarks.load('/dav/书');
      expect(list, hasLength(WebDavBookmarks.maxPerBook));
      expect(list.first.filePath, '54.mp3', reason: '最新的在最前');
      expect(list.last.filePath, '5.mp3', reason: '最旧的被丢掉');
      // 删除按 filePath + createdAt 匹配，只删那一条。
      WebDavBookmarks.remove('/dav/书', list.first);
      expect(WebDavBookmarks.load('/dav/书').first.filePath, '53.mp3');
      WebDavBookmarks.clear('/dav/书');
      expect(WebDavBookmarks.load('/dav/书'), isEmpty);
    });

    test('数据坏了不炸：当没有', () async {
      await SPUtils.prefs?.setString('webdav_bookmarks_${WebDavApi.djb2Hex('/dav/书')}', '[[[');
      expect(WebDavBookmarks.load('/dav/书'), isEmpty);
    });
  });

  group('MP3 帧头解析', () {
    // MPEG1 Layer III 128kbps 44100Hz 立体声 的合法帧头（后随垃圾数据）。
    final header = [0xFF, 0xFB, 0x90, 0x00];

    test('ID3v2 标签跳过后读到帧头，参数齐全', () async {
      final dir = await Directory.systemTemp.createTemp('wdav_audio_');
      addTearDown(() => dir.delete(recursive: true));
      final id3Size = 512;
      final bytes = <int>[
        0x49, 0x44, 0x33, 0x03, 0x00, 0x00, // ID3 v2.3 无标志
        (id3Size >> 21) & 0x7F, (id3Size >> 14) & 0x7F, (id3Size >> 7) & 0x7F, id3Size & 0x7F,
        ...List<int>.filled(id3Size, 0), // 标签体
        ...header,
        0x00, 0x00, // 垃圾
      ];
      final file = File('${dir.path}/a.mp3')..writeAsBytesSync(bytes);
      final info = WebDavAudioInfo.parseFile(file.path);
      expect(info, isNotNull);
      expect(info!.codec, 'MP3');
      expect(info.bitrateKbps, 128);
      expect(info.sampleRate, 44100);
      expect(info.channels, 2);
    });

    test('ID3v2 标签大于 4KB（内嵌封面等）也能跳到帧头', () async {
      final dir = await Directory.systemTemp.createTemp('wdav_audio_');
      addTearDown(() => dir.delete(recursive: true));
      // 真实有声书的 ID3 标签常带封面图，几十 KB 起步；解析窗口只有 4KB，
      // 必须先跳到标签结束处再读，否则读到的一直是标签体。
      final id3Size = 100 * 1024;
      final bytes = <int>[
        0x49, 0x44, 0x33, 0x03, 0x00, 0x00,
        (id3Size >> 21) & 0x7F, (id3Size >> 14) & 0x7F, (id3Size >> 7) & 0x7F, id3Size & 0x7F,
        ...List<int>.filled(id3Size, 0xAB), // 标签体：非零，确保误读必失败
        ...header,
      ];
      final file = File('${dir.path}/big_id3.mp3')..writeAsBytesSync(bytes);
      final info = WebDavAudioInfo.parseFile(file.path);
      expect(info, isNotNull, reason: '大 ID3 标签后应能找到帧头');
      expect(info!.codec, 'MP3');
      expect(info.bitrateKbps, 128);
      expect(info.sampleRate, 44100);
      expect(info.channels, 2);
    });

    test('不是合法帧头：null', () async {
      final dir = await Directory.systemTemp.createTemp('wdav_audio_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/b.mp3')..writeAsBytesSync(List<int>.filled(512, 0xAB));
      expect(WebDavAudioInfo.parseFile(file.path), isNull);
    });
  });

  group('MP4/M4A 原子解析', () {
    // 手工拼一棵最小但结构真实的原子树：moov > trak > mdia > minf > stbl > stsd > mp4a(esds)。
    List<int> atom(String type, List<int> body) {
      final out = <int>[
        (8 + body.length) >> 24 & 0xFF, (8 + body.length) >> 16 & 0xFF, (8 + body.length) >> 8 & 0xFF, (8 + body.length) & 0xFF,
        ...type.codeUnits,
        ...body,
      ];
      return out;
    }

    test('mp4a 的声道/采样率/平均码率都读得出来', () async {
      // mp4a AudioSampleEntry：6 保留 + 2 dataRef + 8 version块 + 2 channels + 2 sampleSize + 2 compression + 2 packet + 4 sampleRate(16.16)
      final mp4aBody = <int>[
        ...List<int>.filled(6, 0),
        0, 1,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 2, // channels = 2
        0, 16, // sampleSize
        0, 0,
        0, 0,
        0xAC, 0x44, 0, 0, // samplerate 16.16 定点：整数部分在前 = 44100
      ];
      // esds: 0x03 描述符（2字节头+1长度）里嵌 0x04 DecoderConfig：
      //  0x04 长度13: objectTypeIndication(0x40=AAC) streamType(1) bufferSize(3) maxBitrate(4) avgBitrate(4)=96000
      final decoderConfig = [0x04, 13, 0x40, 0x11, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0x77, 0, 0];
      final esds = atom('esds', [0, 0, 0, 0x03, 30, ...decoderConfig]);
      // esds 挂在 mp4a 盒子的末尾（真实文件的结构），sampleRate 是 16.16 定点要 4 字节。
      final stsd = atom('stsd', [
        ...List<int>.filled(4, 0),
        ...atom('mp4a', [...mp4aBody, ...esds]),
      ]);
      final stbl = atom('stbl', stsd);
      final minf = atom('minf', stbl);
      final mdia = atom('mdia', minf);
      final trak = atom('trak', mdia);
      final moov = atom('moov', trak);
      final fileBytes = [...atom('ftyp', [0, 0, 0, 0]), ...atom('free', List<int>.filled(3000, 0xAA)), ...moov];

      final dir = await Directory.systemTemp.createTemp('wdav_audio_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/c.m4a')..writeAsBytesSync(fileBytes);
      final info = WebDavAudioInfo.parseFile(file.path);
      expect(info!.codec, 'AAC');
      expect(info.channels, 2);
      expect(info.sampleRate, 44100);
      expect(info.bitrateKbps, 96);
    });

    test('没有 moov 的文件：null 不炸', () async {
      final dir = await Directory.systemTemp.createTemp('wdav_audio_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/d.m4a')..writeAsBytesSync(List<int>.filled(64, 0x11));
      expect(WebDavAudioInfo.parseFile(file.path), isNull);
    });
  });
}

