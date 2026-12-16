import 'dart:io';

import 'package:echoread/business/utils/log_utils.dart';

/// 一份音频文件的技术信息：编码、采样率、码率、声道。
class AudioTrackInfo {
  const AudioTrackInfo({
    required this.codec,
    required this.sampleRate,
    required this.bitrateKbps,
    required this.channels,
  });

  final String codec;
  final int sampleRate;
  final int bitrateKbps;
  final int channels;
}

/// 从本地音频文件的头部解析技术信息（只读文件开头/末尾的必要字节）。
///
/// 支持：
/// * MP3 —— 跳过 ID3v2 标签，读第一帧头；
/// * MP4/M4A/AAC —— 走原子树找 stsd 里的 mp4a（采样率/声道）和 esds（平均码率）。
/// 解析不出来返回 null（调用方显示「缓存后可查看」之类）。
class WebDavAudioInfo {
  WebDavAudioInfo._();

  static AudioTrackInfo? parseFile(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) {
        return null;
      }
      final lower = path.toLowerCase();
      if (lower.endsWith('.mp3')) {
        return _parseMp3(file);
      }
      if (lower.endsWith('.m4a') || lower.endsWith('.m4b') || lower.endsWith('.mp4') || lower.endsWith('.aac')) {
        return _parseMp4(file);
      }
      return null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'audio info parse failed: $e');
      return null;
    }
  }

  // ---------------------------------------------------------------- MP3

  static AudioTrackInfo? _parseMp3(File file) {
    final raf = file.openSync();
    try {
      var start = 0;
      final head = raf.readSync(3);
      if (head.length >= 3 && head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        // ID3v2：大小是 syncsafe（每字节只算 7 位）。
        raf.setPositionSync(6);
        final sizeBytes = raf.readSync(4);
        start = 10 + ((sizeBytes[0] & 0x7F) << 21 | (sizeBytes[1] & 0x7F) << 14 | (sizeBytes[2] & 0x7F) << 7 | (sizeBytes[3] & 0x7F));
      }
      // 标签后才开始是帧数据：先跳到 start，否则读到的是标签体（大标签必挂）。
      raf.setPositionSync(start);
      final window = raf.readSync(4096); // 从标签后开始读 4KB 找帧头足够
      for (var i = 0; i + 4 <= window.length; i++) {
        if (window[i] != 0xFF || (window[i + 1] & 0xE0) != 0xE0) continue;
        final info = _parseMp3Header(window, i);
        if (info != null) return info;
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  /// MPEG 帧头：AAAAAAA AAABBCCD EEEEFFGH IIJJJKKL M…
  static AudioTrackInfo? _parseMp3Header(List<int> b, int i) {
    const bitratesV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
    const bitratesV2L3 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
    const sampleRatesV1 = [44100, 48000, 32000];
    const sampleRatesV2 = [22050, 24000, 16000];
    const sampleRatesV25 = [11025, 12000, 8000];
    const channelsOf = [2, 2, 2, 1]; // 3 = 单声道

    final versionBits = (b[i + 1] >> 3) & 0x03;
    final layerBits = (b[i + 1] >> 1) & 0x03;
    if (versionBits == 1 || layerBits != 1) return null; // 保留值 / 只支持 Layer III
    final isV1 = versionBits == 3;
    final bitrateIndex = (b[i + 2] >> 4) & 0x0F;
    final sampleIndex = (b[i + 2] >> 2) & 0x03;
    if (bitrateIndex == 0 || bitrateIndex == 15 || sampleIndex == 3) return null;
    final sampleRate = isV1
        ? sampleRatesV1[sampleIndex]
        : versionBits == 2
            ? sampleRatesV2[sampleIndex]
            : sampleRatesV25[sampleIndex];
    final bitrate = isV1 ? bitratesV1L3[bitrateIndex] : bitratesV2L3[bitrateIndex];
    if (bitrate == 0 || sampleRate == 0) return null;
    final mode = (b[i + 3] >> 6) & 0x03;
    return AudioTrackInfo(codec: 'MP3', sampleRate: sampleRate, bitrateKbps: bitrate, channels: channelsOf[mode]);
  }

  // ---------------------------------------------------------------- MP4/M4A

  /// moov 读进来的上限（这些有声书实测 moov 都在 300KB 上下，4MB 是宽裕的保险）。
  static const int _maxMoovBytes = 4 * 1024 * 1024;

  static AudioTrackInfo? _parseMp4(File file) {
    final raf = file.openSync();
    try {
      final length = file.lengthSync();
      // 顶层原子：找到 moov（可能在文件尾——之前实测就是）。
      var moovStart = -1;
      var moovSize = 0;
      var pos = 0;
      while (pos + 8 <= length) {
        raf.setPositionSync(pos);
        final header = raf.readSync(8);
        final size = header[0] << 24 | header[1] << 16 | header[2] << 8 | header[3];
        if (size < 8) return null;
        final type = String.fromCharCodes(header.sublist(4, 8));
        if (type == 'moov') {
          moovStart = pos + 8;
          moovSize = size - 8;
          break;
        }
        pos += size;
      }
      if (moovStart < 0) {
        return null;
      }
      final readLen = moovSize.clamp(0, _maxMoovBytes);
      raf.setPositionSync(moovStart);
      final moov = raf.readSync(readLen);

      // 音轨入口 mp4a（AudioSampleEntry）：类型串位置 P（= 盒子起始+4）。字段偏移按
      // ISO 14496-12：基类 SampleEntry 占 16 字节（含 6 保留 + 2 dataRef），再 8 字节
      // 保留/版本区，然后 P+20..21 声道数、P+28..31 采样率（16.16 定点，取高 16 位）。
      // 码率在 mp4a 的子原子 esds 里（DecoderConfigDescriptor 的 avgBitrate）。
      const pattern = [0x6D, 0x70, 0x34, 0x61]; // 'mp4a'
      var p = _indexOfBytes(moov, pattern);
      for (; p >= 4 && p + 36 <= moov.length; p = _indexOfBytes(moov, pattern, p + 1)) {
        // 防误匹配：前面 4 字节应是它自己的 size（合法范围）
        final declared = moov[p - 4] << 24 | moov[p - 3] << 16 | moov[p - 2] << 8 | moov[p - 1];
        if (declared < 28 || declared > _maxMoovBytes) continue;
        final channels = moov[p + 20] << 8 | moov[p + 21];
        final sampleRate = moov[p + 28] << 8 | moov[p + 29];
        if (sampleRate < 8000 || sampleRate > 192000) continue;
        final boxEnd = (p - 4 + declared).clamp(p, moov.length);
        final codecAndBitrate = _codecAndBitrate(moov, p + 4, boxEnd);
        return AudioTrackInfo(
          codec: codecAndBitrate.$1,
          sampleRate: sampleRate,
          bitrateKbps: codecAndBitrate.$2,
          channels: channels == 0 ? 2 : channels,
        );
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  static int _indexOfBytes(List<int> hay, List<int> needle, [int start = 0]) {
    for (var i = start; i + needle.length <= hay.length; i++) {
      var matched = true;
      for (var j = 0; j < needle.length; j++) {
        if (hay[i + j] != needle[j]) {
          matched = false;
          break;
        }
      }
      if (matched) return i;
    }
    return -1;
  }

  /// esds 里的 objectTypeIndication（编码）和 avgBitrate。找 0x03(ES_Descr) →
  /// 长度 → 0x04(DecoderConfig) → 跳过 1+1+3+4 字节取 avgBitrate(4 字节大端)。
  static (String, int) _codecAndBitrate(List<int> buf, int start, int end) {
    var codec = 'MP4 音频';
    var bitrate = 0;
    for (var i = start; i + 14 <= end; i++) {
      if (buf[i] != 0x03 || buf[i + 2] != 0x04) continue;
      // ES 描述符长度字段可能是多字节（0x8X 续位），跳到 0x04 的内容。
      var p = i + 2;
      var extLen = 0;
      var guard = 0;
      while (p + 1 < end && (buf[p + 1] & 0x80) != 0 && guard < 4) {
        extLen = (extLen << 7) | (buf[p + 1] & 0x7F);
        p++;
        guard++;
      }
      p += 2 + extLen;
      if (p + 13 > end) break;
      final objectType = buf[p];
      if (objectType == 0x40) {
        codec = 'AAC';
      } else if (objectType == 0x6B || objectType == 0x69) {
        codec = 'MP3';
      } else if (objectType == 0xA9) {
        codec = 'MP3 (MP4)';
      }
      bitrate = buf[p + 9] << 24 | buf[p + 10] << 16 | buf[p + 11] << 8 | buf[p + 12];
      break;
    }
    return (codec, bitrate > 0 ? bitrate ~/ 1000 : 0);
  }
}
