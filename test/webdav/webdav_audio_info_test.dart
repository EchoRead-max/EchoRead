import 'dart:io';
import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_audio_info.dart';
import 'package:flutter_test/flutter_test.dart';

/// WebDavAudioInfo 头部解析：MP3 / MP4 之外扩展 FLAC / WAV / Ogg Vorbis/Opus。
/// 解析失败一律返回 null，绝不影响播放。
void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('wdav_audio_info_');
  });
  tearDown(() => dir.delete(recursive: true));

  File write(String name, List<int> bytes) =>
      File('${dir.path}/$name')..writeAsBytesSync(bytes);

  int le32(int v) => v & 0xFF | ((v >> 8) & 0xFF) << 8 | ((v >> 16) & 0xFF) << 16 | ((v >> 24) & 0xFF) << 24;

  group('FLAC STREAMINFO', () {
    test('采样率/声道/总采样数/码率都读得出来', () {
      // 20bit sampleRate=44100, 3bit(channels-1)=1, 5bit(bps-1)=15, 36bit totalSamples
      final packed = ByteData(8)
        ..setUint64(0, (44100 << 44) | (1 << 41) | (15 << 36) | (44100 * 10), Endian.big);
      final streaminfo = <int>[
        0, 0, 0, 0, // min/max block size
        0, 0, 0, 0, 0, 0, // min/max frame size
        ...packed.buffer.asUint8List(),
        ...List<int>.filled(16, 0), // md5
      ];
      // 文件总长约 10 秒的 FLAC：给 1MB 数据 -> 码率约 800 kbps
      final bytes = <int>[0x66, 0x4C, 0x61, 0x43, 0x80, 0, 0, 34, ...streaminfo];
      bytes.addAll(List<int>.filled(1024 * 1024, 0));
      final info = WebDavAudioInfo.parseFile(write('a.flac', bytes).path);
      expect(info, isNotNull);
      expect(info!.codec, 'FLAC');
      expect(info.sampleRate, 44100);
      expect(info.channels, 2);
      expect(info.bitrateKbps, greaterThan(0));
    });

    test('缺 fLaC 魔数返回 null', () {
      expect(WebDavAudioInfo.parseFile(write('bad.flac', List<int>.filled(64, 0x11)).path), isNull);
    });
  });

  group('WAV fmt chunk', () {
    test('PCM 采样率/声道/码率读得出来', () {
      final fmt = <int>[
        1, 0, // PCM
        2, 0, // 2 channels
        ...le32(44100).toBytes(),
        ...le32(176400).toBytes(), // byteRate = 44100*2*2
        4, 0, // blockAlign
        16, 0, // bits
      ];
      final bytes = <int>[
        0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
        0x66, 0x6D, 0x74, 0x20, ...le32(fmt.length).toBytes(), ...fmt,
      ];
      final info = WebDavAudioInfo.parseFile(write('a.wav', bytes).path);
      expect(info, isNotNull);
      expect(info!.codec, 'PCM');
      expect(info.sampleRate, 44100);
      expect(info.channels, 2);
      expect(info.bitrateKbps, 1411); // 176400 / 125
    });

    test('缺 RIFF/WAVE 返回 null', () {
      expect(WebDavAudioInfo.parseFile(write('bad.wav', List<int>.filled(64, 0x22)).path), isNull);
    });
  });

  group('Ogg Vorbis / Opus', () {
    test('Vorbis identification header 读得出来', () {
      final id = <int>[
        0x01, ...'vorbis'.codeUnits,
        0, 0, 0, 0, // version
        2, // channels
        ...le32(48000).toBytes(), // sampleRate
        ...le32(0).toBytes(), // bitrate max
        ...le32(128000).toBytes(), // bitrate nominal
        ...le32(0).toBytes(), // bitrate min
      ];
      final bytes = <int>[0x4F, 0x67, 0x67, 0x53, ...List<int>.filled(20, 0), ...id];
      final info = WebDavAudioInfo.parseFile(write('a.ogg', bytes).path);
      expect(info, isNotNull);
      expect(info!.codec, 'Vorbis');
      expect(info.sampleRate, 48000);
      expect(info.channels, 2);
      expect(info.bitrateKbps, 128);
    });

    test('OpusHead 读得出来', () {
      final head = <int>[
        ...'OpusHead'.codeUnits,
        1, // version
        1, // channels
        0, 0, // preSkip
        ...le32(48000).toBytes(), // input sample rate
      ];
      final bytes = <int>[0x4F, 0x67, 0x67, 0x53, ...List<int>.filled(20, 0), ...head];
      final info = WebDavAudioInfo.parseFile(write('a.opus', bytes).path);
      expect(info, isNotNull);
      expect(info!.codec, 'Opus');
      expect(info.sampleRate, 48000);
      expect(info.channels, 1);
    });

    test('非 Ogg 头返回 null', () {
      expect(WebDavAudioInfo.parseFile(write('bad.ogg', List<int>.filled(64, 0x33)).path), isNull);
    });

    test('Vorbis bitrate_nominal = -1（未指定/VBR）按 0 处理，不出 429 万 kbps', () {
      final id = <int>[
        0x01, ...'vorbis'.codeUnits,
        0, 0, 0, 0, // version
        2, // channels
        ...le32(44100).toBytes(), // sampleRate
        ...le32(0).toBytes(), // bitrate max
        ...le32(-1).toBytes(), // bitrate nominal = -1
        ...le32(0).toBytes(), // bitrate min
      ];
      final bytes = <int>[0x4F, 0x67, 0x67, 0x53, ...List<int>.filled(20, 0), ...id];
      final info = WebDavAudioInfo.parseFile(write('vneg.ogg', bytes).path);
      expect(info, isNotNull);
      expect(info!.bitrateKbps, 0);
    });

    test('Opus 版本不是 1 / 声道非法：返回 null', () {
      List<int> opus({int version = 1, int channels = 1}) => <int>[
            0x4F, 0x67, 0x67, 0x53, ...List<int>.filled(20, 0),
            ...'OpusHead'.codeUnits,
            version, channels, 0, 0,
            ...le32(48000).toBytes(),
          ];
      expect(WebDavAudioInfo.parseFile(write('v2.opus', opus(version: 2)).path), isNull);
      expect(WebDavAudioInfo.parseFile(write('ch0.opus', opus(channels: 0)).path), isNull);
    });
  });

  group('ADTS AAC', () {
    test('裸 .aac 帧头能读出采样率与声道', () {
      // syncword 0xFFF；byte2=0x50 → sampleRateIndex=4(44100)；byte3=0x80 → channelConfig=2
      final bytes = <int>[
        0xFF, 0xF1, 0x50, 0x80, 0x00, 0x1F, 0xFC,
        ...List<int>.filled(64, 0),
      ];
      final info = WebDavAudioInfo.parseFile(write('a.aac', bytes).path);
      expect(info, isNotNull);
      expect(info!.codec, 'AAC');
      expect(info.sampleRate, 44100);
      expect(info.channels, 2);
    });

    test('非 ADTS 的 .aac 返回 null', () {
      expect(WebDavAudioInfo.parseFile(write('bad.aac', List<int>.filled(16, 0x11)).path), isNull);
    });
  });
}

extension on int {
  List<int> toBytes() => [this & 0xFF, (this >> 8) & 0xFF, (this >> 16) & 0xFF, (this >> 24) & 0xFF];
}
