import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_audio_health.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 音频损坏检测：0 字节从清单上直接看出来；别的读开头几百字节认一认
/// （ID3 / MP4 / MPEG 帧 / fLaC / RIFF），认不出问题的不下结论。
/// 用注入的假读取，不联网。
void main() {
  const book = '/books/书';

  WebDavEntry file(String name, {int? size}) => WebDavEntry.under(book, name, size: size ?? 1024 * 1024);

  Uint8List bytes(List<int> data) => Uint8List.fromList(data);

  group('认文件头', () {
    test('MP3 / M4B / AAC 认识的三种开头都算对', () {
      final id3 = bytes([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0, 0, 0, 0, ...List.filled(8, 1)]);
      final mp4 = bytes([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x42, 0x20, ...List.filled(8, 2)]);
      final mpeg = bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(8, 3)]);
      expect(WebDavAudioHealth.verdictOf(id3, '01.mp3'), isNull);
      expect(WebDavAudioHealth.verdictOf(mp4, '全本.m4b'), isNull);
      expect(WebDavAudioHealth.verdictOf(mpeg, '01.mp3'), isNull);
      expect(WebDavAudioHealth.verdictOf(mpeg, '01.aac'), isNull);
    });

    test('开头不是音频：HTML 报错页、截断的、空的', () {
      final html = bytes('<html><body>404 Not Found</body></html>'.codeUnits);
      expect(WebDavAudioHealth.verdictOf(html, '01.mp3'), WebDavAudioHealthVerdict.notAudio);
      expect(WebDavAudioHealth.verdictOf(bytes([1, 2, 3, 4]), '01.m4b'), WebDavAudioHealthVerdict.notAudio);
      // 太短连文件头都放不下的，也算不是音频（0 字节的走空文件那一条）。
      expect(WebDavAudioHealth.verdictOf(bytes([0, 0]), '01.mp3'), WebDavAudioHealthVerdict.notAudio);
    });

    test('FLAC / WAV 按各自的文件头认', () {
      final flac = bytes([0x66, 0x4C, 0x61, 0x43, ...List.filled(12, 0)]);
      final wav = bytes([0x52, 0x49, 0x46, 0x46, 0x24, 0, 0, 0, 0x57, 0x41, 0x56, 0x45, ...List.filled(8, 0)]);
      expect(WebDavAudioHealth.verdictOf(flac, '01.flac'), isNull);
      expect(WebDavAudioHealth.verdictOf(wav, '01.wav'), isNull);
      expect(WebDavAudioHealth.verdictOf(bytes([0x66, 0x4C, 0x61, 0x00]), '01.flac'), WebDavAudioHealthVerdict.notAudio);
    });

    test('不认识的格式不下结论', () {
      expect(WebDavAudioHealth.verdictOf(bytes([1, 2, 3, 4]), '01.ogg'), isNull);
      expect(WebDavAudioHealth.verdictOf(bytes([1, 2, 3, 4]), '01.wma'), isNull);
      expect(WebDavAudioHealth.verdictOf(bytes([1, 2, 3, 4]), '01'), isNull);
    });
  });

  group('查一个文件', () {
    test('0 字节的不发请求直接给结论', () async {
      var reads = 0;
      final issue = await WebDavAudioHealth.probe(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        file('空.mp3', size: 0),
        readForTesting: (_, _) async {
          reads++;
          return Uint8List(0);
        },
      );
      expect(reads, 0, reason: '0 字节从清单上就知道');
      expect(issue, isNotNull);
      expect(issue!.verdict, WebDavAudioHealthVerdict.empty);
      expect(issue.reasonKey, 'webdav.health_empty');
    });

    test('读不出来说明链接或网络有问题', () async {
      final issue = await WebDavAudioHealth.probe(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        file('断链.mp3'),
        readForTesting: (_, _) => throw const AudioReadException('range status 500'),
      );
      expect(issue?.verdict, WebDavAudioHealthVerdict.unreadable);
    });

    test('好的文件没问题，坏的给原因', () async {
      final good = await WebDavAudioHealth.probe(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        file('好的.mp3'),
        readForTesting: (_, _) async => bytes([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 0, ...List.filled(16, 7)]),
      );
      expect(good, isNull);

      final bad = await WebDavAudioHealth.probe(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        file('下错了.mp3'),
        readForTesting: (_, _) async => bytes('<html>502</html>'.codeUnits),
      );
      expect(bad?.verdict, WebDavAudioHealthVerdict.notAudio);
    });
  });

  group('查一遍', () {
    test('逐个查，进度和结果都对；零字节的混在里面', () async {
      final files = [
        file('01.mp3'),
        file('02.mp3', size: 0),
        file('03.mp3'),
        file('04.mp3'),
      ];
      final progress = <(int, int)>[];
      final report = await WebDavAudioHealth.scan(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        files,
        onProgress: (done, total) => progress.add((done, total)),
        readForTesting: (offset, count) async {
          expect(offset, 0);
          expect(count, WebDavAudioHealth.headBytes);
          return bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]);
        },
      );
      expect(progress.last, (4, 4));
      expect(progress.first, (1, 4));
      expect(report.checked, 4);
      expect(report.truncated, isFalse);
      expect(report.issues.single.name, '02.mp3');
      expect(report.issues.single.verdict, WebDavAudioHealthVerdict.empty);
    });

    test('文件太多只查前 100 个，标上 truncated', () async {
      final files = [for (var i = 0; i < 105; i++) file('${i + 1}.mp3')];
      final report = await WebDavAudioHealth.scan(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        files,
        readForTesting: (_, _) async => bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]),
      );
      expect(report.checked, WebDavAudioHealth.maxFilesPerScan);
      expect(report.truncated, isTrue);
      expect(report.isEmpty, isTrue);
    });

    test('深查：超过 1MB 的文件在 25/50/75% 各抽一点，好的不打扰', () async {
      final big = file('大部头.m4b', size: 10 * 1024 * 1024);
      final offsets = <int>[];
      final report = await WebDavAudioHealth.scan(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        [big],
        deep: true,
        readForTesting: (offset, count) async {
          offsets.add(offset);
          if (offset == 0) return bytes([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x42, 0x20, ...List.filled(8, 1)]);
          // 健康的中段读取：服务器按请求长度给满（短读现在会被判 midBroken）。
          return bytes(List<int>.generate(count, (i) => (i * 13 + 7) & 0xFF));
        },
      );
      expect(offsets, [
        0,
        (10 * 1024 * 1024 * 0.25).floor(),
        (10 * 1024 * 1024 * 0.5).floor(),
        (10 * 1024 * 1024 * 0.75).floor(),
      ]);
      expect(report.isEmpty, isTrue);
      expect(report.serverIgnoredRange, isFalse);
    });

    test('深查：中段断掉 → midBroken；中段是错误页 → midBroken；Range 被无视 → 标记', () async {
      final api = WebDavConfig(
        scheme: 'http',
        host: '127.0.0.1',
        port: 1,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );
      final big = file('没传完.mp3', size: 10 * 1024 * 1024);

      // 中段抛错：文件可能没传完。
      final broken = await WebDavAudioHealth.scan(
        WebDavApi(api),
        [big],
        deep: true,
        readForTesting: (offset, count) async {
          if (offset == 0) return bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]);
          throw const AudioReadException('boom');
        },
      );
      expect(broken.issues.single.verdict, WebDavAudioHealthVerdict.midBroken);
      expect(broken.issues.single.reasonKey, 'webdav.health_mid_broken');

      // 中段是 HTML 报错页。
      final html = await WebDavAudioHealth.scan(
        WebDavApi(api),
        [big],
        deep: true,
        readForTesting: (offset, count) async {
          if (offset == 0) return bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]);
          return bytes('<html>error</html>'.codeUnits);
        },
      );
      expect(html.issues.single.verdict, WebDavAudioHealthVerdict.midBroken);

      // Range 被无视（回 200 整文件）：读出来的不是那个位置，标记仅供参考。
      final ignored = await WebDavAudioHealth.scan(
        WebDavApi(api),
        [big],
        deep: true,
        readForTesting: (offset, count) async {
          if (offset == 0) return bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]);
          throw const AudioReadException('range status 200');
        },
      );
      expect(ignored.issues.single.verdict, WebDavAudioHealthVerdict.midBroken);
      expect(ignored.serverIgnoredRange, isTrue);
    });

    test('深查：小文件（≤1MB）不抽中段，不花那点流量', () async {
      final small = file('小文件.mp3', size: 512 * 1024);
      final midCalls = <int>[];
      final report = await WebDavAudioHealth.scan(
        WebDavApi(const WebDavConfig(
          scheme: 'http',
          host: '127.0.0.1',
          port: 1,
          rootPath: '/dav',
          username: 'u',
          password: '',
          rememberPassword: false,
        )),
        [small],
        deep: true,
        readForTesting: (offset, count) async {
          if (offset != 0) midCalls.add(offset);
          return bytes([0xFF, 0xFB, 0x90, 0x00, ...List.filled(16, 9)]);
        },
      );
      expect(midCalls, isEmpty);
      expect(report.isEmpty, isTrue);
    });

    test('清单上直接能看出来的：0 字节，不联网', () {
      final issues = WebDavAudioHealth.zeroByteOf([
        file('01.mp3'),
        file('空.mp3', size: 0),
        file('02.mp3'),
        file('另一个空.m4b', size: 0),
      ]);
      expect(issues.map((issue) => issue.name), ['空.mp3', '另一个空.m4b']);
    });
  });
}
