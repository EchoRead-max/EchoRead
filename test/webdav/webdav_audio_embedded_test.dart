import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:flutter_test/flutter_test.dart';

/// 内嵌章节 / 内嵌封面的解析：真实样本（ffmpeg 9 生成）+ 合成的边界情况。
/// 远端读文件靠 Range 请求，所以每次读了几次、读了多少都有断言。
void main() {
  Uint8List fixture(String name) => File('test/fixtures/chapters/$name').readAsBytesSync();

  /// 记下每次读的区间：解析器不许把整个文件读下来。
  List<String> ranges = [];
  AudioByteReader of(Uint8List bytes) {
    final inner = MemoryAudioByteReader(bytes);
    ranges = [];
    return _Probe(inner, ranges);
  }

  const titles = ['第一章 雪中悍刀行', 'Chapter Two', '第三节 Chapter & <Special> "Chars"'];
  const starts = [0, 3250, 7000];

  /// ID3v2.4 标签（一章 CHAP，终点写 0）+ 某个样本里的音频帧。
  Uint8List chapMp3(String audioName, {bool breakInfo = false}) {
    final source = fixture(audioName);
    final audio = source[0] == 0x49 // 'I'：去掉样本自己的 ID3 标签
        ? Uint8List.sublistView(source, 10 + _syncsafe(source, 6))
        : source;
    final tit2 = [3, ...utf8.encode('尾声')];
    final chapBody = [
      ...'ch0'.codeUnits, 0,
      0, 0, 0x03, 0xE8, // 起点 1000ms
      0, 0, 0, 0, // 终点没写
      0, 0, 0, 0, 0, 0, 0, 0,
      ...'TIT2'.codeUnits, 0, 0, 0, tit2.length, 0, 0, // 帧长 + 帧标志
      ...tit2,
    ];
    final body = [
      ...'CHAP'.codeUnits, 0, 0, 0, chapBody.length, 0, 0,
      ...chapBody,
    ];
    final size = body.length + 4;
    final out = BytesBuilder(copy: true)
      ..add('ID3'.codeUnits)
      // 主版本 4、修订 0、标志 0，然后是 syncsafe 的标签大小。
      ..add([4, 0, 0, (size >> 21) & 0x7F, (size >> 14) & 0x7F, (size >> 7) & 0x7F, size & 0x7F])
      ..add(body)
      ..add([0, 0, 0, 0])
      ..add(audio);
    final bytes = out.toBytes();
    if (breakInfo) {
      // 把帧头里的 Info 标记抹掉，逼它走按码率估的那条路。
      final at = _indexOf(bytes, 'Info'.codeUnits);
      expect(at, greaterThan(0));
      bytes.setAll(at, [0, 0, 0, 0]);
    }
    return bytes;
  }

  group('真实样本：M4B（MP4 box 结构）', () {
    test('有 Nero 章节的：moov 里就有全部信息，不碰章节轨', () async {
      final result = await AudioEmbeddedReader(of(fixture('chpl.m4b'))).read();
      expect(result.chapters.map((c) => c.title), titles);
      expect(result.chapters.map((c) => c.startMs), starts);
      // Nero 章节只有起点：中间的章以下一章的起点为终点，最后一章取整部影片的时长（9000ms，
      // 不含编码器在音轨头尾垫的那几十毫秒）。
      expect(result.chapters.map((c) => c.endMs), [3250, 7000, 9000]);
      expect(result.cover?.isPng, isTrue, reason: 'moov/udta/meta/ilst/covr 里带着 PNG 封面');
      // 文件头 + moov，两次读完。
      expect(ranges.length, lessThanOrEqualTo(3));
      expect(ranges.any((r) => r.startsWith('0-') && int.parse(r.split('-')[1]) > 4096), isFalse,
          reason: '没有一次性读文件开头一大块');
    });

    test('只有章节轨的：按样本表去读章节文本', () async {
      final result = await AudioEmbeddedReader(of(fixture('track.m4b'))).read();
      expect(result.chapters.map((c) => c.title), titles);
      expect(result.chapters.map((c) => c.startMs), starts);
      expect(result.chapters.last.endMs, 9000);
      expect(result.cover, isNull);
      // 文件头 + moov + 样本文本（几章连在一起，一次读完）。
      expect(ranges.length, lessThanOrEqualTo(4));
    });

    test('moov 在文件末尾的（没做 faststart）：先跳过 mdat 再读 moov', () async {
      final result = await AudioEmbeddedReader(of(fixture('tail.m4b'))).read();
      expect(result.chapters.map((c) => c.title), titles);
      expect(result.chapters.map((c) => c.startMs), starts);
      expect(result.chapters.last.endMs, 9000);
      // 每个顶层 box 只读 16 字节的头，mdat 的正文一个字节都不读。
      expect(ranges.length, lessThanOrEqualTo(6));
      int size(String r) => int.parse(r.split('-')[1]) - int.parse(r.split('-')[0]) + 1;
      expect(ranges.where((r) => size(r) == 16).length, greaterThanOrEqualTo(4), reason: '四个顶层 box 各读一次头');
      expect(ranges.any((r) => size(r) > 4096), isFalse, reason: 'mdat 的正文一个字节都不读');
    });

    test('没写章节的 M4A：空结果，不是报错', () async {
      final result = await AudioEmbeddedReader(of(fixture('plain.m4a'))).read();
      expect(result.chapters, isEmpty);
      expect(result.cover, isNull);
    });
  });

  group('真实样本：MP3（ID3v2 标签）', () {
    test('ID3v2.4：CHAP 帧 + 内嵌封面；大封面帧不整个读', () async {
      final result = await AudioEmbeddedReader(of(fixture('v4.mp3'))).read();
      expect(result.chapters.map((c) => c.title), titles);
      expect(result.chapters.map((c) => c.startMs), starts);
      expect(result.chapters.map((c) => c.endMs), [3250, 7000, 9000]);
      expect(result.cover?.isPng, isTrue);
      expect(ranges.length, lessThanOrEqualTo(4));
    });

    test('ID3v2.3：帧长是普通 4 字节，章节名是 UTF-16（带 BOM）', () async {
      final result = await AudioEmbeddedReader(of(fixture('v23.mp3'))).read();
      expect(result.chapters.map((c) => c.title), titles);
      expect(result.chapters.map((c) => c.startMs), starts);
      expect(result.cover, isNull);
    });

    test('没有章节的 MP3：只有封面就只给封面', () async {
      final result = await AudioEmbeddedReader(of(fixture('plain.mp3'))).read();
      expect(result.chapters, isEmpty);
      expect(result.cover?.isPng, isTrue);
    });

    test('最后一章没写终点：按 Info 帧头的帧数算出文件时长', () async {
      // 自己拼的标签：一章 CHAP，终点写成 0；后面接真实样本里的音频帧（变码率）。
      final result = await AudioEmbeddedReader(MemoryAudioByteReader(chapMp3('plain.mp3'))).read();
      expect(result.chapters, hasLength(1));
      expect(result.chapters.single.title, '尾声');
      expect(result.chapters.single.startMs, 1000);
      // Info 头记了 347 帧，每帧 576 采样，22050 Hz。
      expect(result.chapters.single.endMs, 9064);
      expect(result.chapters.single.endEstimated, isFalse);
      expect(result.chapters.single.durationSeconds, closeTo(8.064, 0.001));
    });

    test('没有帧头信息、恒定码率：按首帧码率和文件大小估，标成估的', () async {
      final bytes = chapMp3('cbr.mp3');
      final result = await AudioEmbeddedReader(MemoryAudioByteReader(bytes)).read();
      final last = result.chapters.single;
      // 16 kbps、117 帧：估出来和帧数算的一样。
      expect(last.endMs, 3056);
      expect(last.endEstimated, isTrue);
    });

    test('没有帧头信息、又是变码率：估不准就留空', () async {
      final result = await AudioEmbeddedReader(MemoryAudioByteReader(chapMp3('plain.mp3', breakInfo: true))).read();
      final last = result.chapters.single;
      expect(last.title, '尾声');
      expect(last.endMs, 0);
      expect(last.endEstimated, isFalse);
    });
  });

  group('认容器不看扩展名', () {
    test('按文件头认：ID3 / MP4 的 box / 裸 MPEG 帧 / 别的', () {
      Uint8List head(List<int> bytes) => Uint8List.fromList(bytes);
      expect(sniffContainer(head('ID3\x04\x00\x00\x00\x00\x10\x00'.codeUnits)), AudioContainer.id3);
      expect(sniffContainer(head([0, 0, 0, 0x18, ...'ftyp'.codeUnits, ...'M4B '.codeUnits])), AudioContainer.mp4);
      expect(sniffContainer(head([0, 0, 0, 0x14, ...'moov'.codeUnits])), AudioContainer.mp4);
      expect(sniffContainer(head([0, 0, 0x01, 0, ...'mdat'.codeUnits])), AudioContainer.mp4);
      expect(sniffContainer(head([0xFF, 0xFB, 0x90, 0x00])), AudioContainer.mpegAudio);
      expect(sniffContainer(head('fLaC'.codeUnits)), AudioContainer.other);
      expect(sniffContainer(head('OggS'.codeUnits)), AudioContainer.other);
      expect(sniffContainer(Uint8List(3)), AudioContainer.other);
    });

    test('扩展名叫 .mp3 的其实是 M4B，照样按 MP4 解析', () async {
      // 文件名不参与判断：样本内容决定走哪条解析路径。
      final bytes = fixture('track.m4b');
      final result = await AudioEmbeddedReader(MemoryAudioByteReader(bytes)).read();
      expect(result.chapters, hasLength(3));
    });

    test('太短的、认不出的文件：空结果', () async {
      expect((await AudioEmbeddedReader(MemoryAudioByteReader(Uint8List(4))).read()).chapters, isEmpty);
      expect((await AudioEmbeddedReader(MemoryAudioByteReader(Uint8List.fromList('RIFF....WAVEfmt '.codeUnits))).read()).chapters, isEmpty);
    });

    test('截断 / 谎报大小的 MP4、ID3：不抛异常，返回空结果', () async {
      // ftyp 后跟一个声称 0x1000 字节的 moov，实际文件只有 16 字节。
      final truncatedMp4 = Uint8List.fromList([
        0, 0, 0, 8, ...'ftyp'.codeUnits, 0, 0, 0x10, 0, ...'moov'.codeUnits,
      ]);
      final mp4 = await AudioEmbeddedReader(MemoryAudioByteReader(truncatedMp4)).read();
      expect(mp4.chapters, isEmpty);
      expect(mp4.cover, isNull);

      // ID3v2.4 头声称标签很大，文件只有头部：不能越界读。
      final truncatedId3 = Uint8List.fromList([0x49, 0x44, 0x33, 4, 0, 0, 0x7f, 0x7f, 0x7f, 0x7f]);
      final id3 = await AudioEmbeddedReader(MemoryAudioByteReader(truncatedId3)).read();
      expect(id3.chapters, isEmpty);
      expect(id3.cover, isNull);
    });
  });

  group('章节模型', () {
    const chapters = [
      WebDavChapter(title: '一', startMs: 0, endMs: 10000),
      WebDavChapter(title: '二', startMs: 10000),
    ];

    test('按位置找章；终点未知的最后一章算到文件结尾', () {
      expect(chapterIndexAt(chapters, 0), 0);
      expect(chapterIndexAt(chapters, 9.999), 0);
      expect(chapterIndexAt(chapters, 10), 1);
      expect(chapterIndexAt(chapters, 99999), 1);
      expect(chapterIndexAt(const [], 1), -1);
    });

    test('时长 / 章内位置；存取往返不丢字段', () {
      expect(chapters[0].durationSeconds, 10);
      expect(chapters[1].durationSeconds, 0, reason: '终点未知');
      expect(chapters[1].positionOf(12.5), 2.5);
      expect(chapters[0].positionOf(20), isNull);
      final back = WebDavChapter.fromJson(chapters[0].toJson());
      expect(back.title, '一');
      expect(back.startMs, 0);
      expect(back.endMs, 10000);
      expect(back.endEstimated, isFalse);
      const estimated = WebDavChapter(title: '估', startMs: 5, endMs: 9000, endEstimated: true);
      expect(WebDavChapter.fromJson(estimated.toJson()).endEstimated, isTrue);
      // 旧格式（三项）照样读得回来。
      expect(WebDavChapter.fromJson([1, 2, '旧']).title, '旧');
      expect(WebDavChapter.fromJson('坏数据').startMs, 0);
    });
  });
}

int _syncsafe(Uint8List bytes, int offset) =>
    ((bytes[offset] & 0x7F) << 21) |
    ((bytes[offset + 1] & 0x7F) << 14) |
    ((bytes[offset + 2] & 0x7F) << 7) |
    (bytes[offset + 3] & 0x7F);

int _indexOf(Uint8List bytes, List<int> needle) {
  for (var i = 0; i + needle.length <= bytes.length; i++) {
    var matched = true;
    for (var j = 0; j < needle.length; j++) {
      if (bytes[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return i;
  }
  return -1;
}

class _Probe extends AudioByteReader {
  _Probe(this.inner, this.ranges) : super(inner.length);

  final AudioByteReader inner;
  final List<String> ranges;

  @override
  Future<Uint8List> read(int offset, int count) async {
    ranges.add('$offset-${offset + count - 1}');
    return inner.read(offset, count);
  }
}
