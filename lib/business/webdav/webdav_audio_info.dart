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
/// * MP4/M4A/AAC —— 走原子树找 stsd 里的 mp4a（采样率/声道）和 esds（平均码率）；
/// * FLAC —— STREAMINFO 元数据块（20bit 采样率 / 3bit 声道 / 36bit 总采样数，码率由文件大小与时长推算）；
/// * WAV —— RIFF/WAVE 的 fmt chunk（采样率 / 声道 / byteRate）；
/// * Ogg Vorbis / Opus —— identification header（按魔数定位，不依赖 Ogg 页边界）。
/// 解析不出来返回 null（调用方显示「缓存后可查看」之类），绝不影响播放。
class WebDavAudioInfo {
  WebDavAudioInfo._();

  /// 只从头部读这么多字节用于格式嗅探（Ogg 的 identification header 一定在
  /// 第一个 page 内，通常 <4KB；64KB 足够宽裕且不会整读大文件）。
  static const int _maxHeaderBytes = 64 * 1024;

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
      if (lower.endsWith('.aac')) {
        // 裸 AAC 是 ADTS 流，没有 MP4 原子树；有些 .aac 其实是封装过的，
        // 所以先按 MP4 试，失败再退回 ADTS 帧头。
        return _parseMp4(file) ?? _parseAdts(file);
      }
      if (lower.endsWith('.m4a') || lower.endsWith('.m4b') || lower.endsWith('.mp4') || lower.endsWith('.m4r')) {
        return _parseMp4(file);
      }
      if (lower.endsWith('.flac')) {
        return _parseFlac(file);
      }
      if (lower.endsWith('.wav')) {
        return _parseWav(file);
      }
      if (lower.endsWith('.ogg') || lower.endsWith('.oga') || lower.endsWith('.opus')) {
        return _parseOgg(file);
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
        // 只有 6~9 字节的「ID3」残片：读不满 4 字节就不是合法标签。
        if (sizeBytes.length < 4) return null;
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

  /// 裸 ADTS AAC：7 字节帧头里有采样率索引与声道配置，码率不定（VBR）就不报。
  static AudioTrackInfo? _parseAdts(File file) {
    final raf = file.openSync();
    final List<int> head;
    try {
      head = raf.readSync(8);
    } finally {
      raf.closeSync();
    }
    if (head.length < 7) return null;
    // syncword 12 bit = 0xFFF
    if (head[0] != 0xFF || (head[1] & 0xF0) != 0xF0) return null;
    const sampleRates = [
      96000, 88200, 64000, 48000, 44100, 32000,
      24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ];
    final index = (head[2] >> 2) & 0x0F;
    if (index >= sampleRates.length) return null;
    final channels = ((head[2] & 0x01) << 2) | ((head[3] >> 6) & 0x03);
    if (channels < 1 || channels > 8) return null;
    return AudioTrackInfo(
      codec: 'AAC',
      sampleRate: sampleRates[index],
      bitrateKbps: 0,
      channels: channels,
    );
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
        var size = header[0] << 24 | header[1] << 16 | header[2] << 8 | header[3];
        var headerLen = 8;
        if (size == 1) {
          // 64 位 largesize（非 faststart 的 m4b 常给 mdat 用）：真大小在随后 8 字节。
          if (pos + 16 > length) return null;
          raf.setPositionSync(pos + 8);
          final ext = raf.readSync(8);
          // 高 32 位非 0（>4GB 的 box）超出本解析器的假设：如实放弃。
          if (ext[0] != 0 || ext[1] != 0 || ext[2] != 0 || ext[3] != 0) return null;
          size = ext[4] << 24 | ext[5] << 16 | ext[6] << 8 | ext[7];
          if (size < 16) return null;
          headerLen = 16;
        } else if (size < 8) {
          return null;
        }
        final type = String.fromCharCodes(header.sublist(4, 8));
        if (type == 'moov') {
          moovStart = pos + headerLen;
          moovSize = size - headerLen;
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

  // ---------------------------------------------------------------- FLAC

  /// FLAC：`fLaC` + 元数据块链；STREAMINFO（type 0，34 字节）里按位打包
  /// 采样率(20) / 声道-1(3) / 位深-1(5) / 总采样数(36)。码率由文件总长与
  /// 时长推算（FLAC 无码率字段；粗略值足够展示）。
  static AudioTrackInfo? _parseFlac(File file) {
    final raf = file.openSync();
    try {
      final head = raf.readSync(_maxHeaderBytes);
      if (head.length < 4 || head[0] != 0x66 || head[1] != 0x4C || head[2] != 0x61 || head[3] != 0x43) {
        return null;
      }
      var pos = 4;
      while (pos + 4 <= head.length) {
        final type = head[pos] & 0x7F;
        final len = (head[pos + 1] << 16) | (head[pos + 2] << 8) | head[pos + 3];
        pos += 4;
        if (type == 0 && len >= 18 && pos + 18 <= head.length) {
          final b = pos;
          final sampleRate = (head[b + 10] << 12) | (head[b + 11] << 4) | (head[b + 12] >> 4);
          final channels = (((head[b + 12] >> 1) & 0x07) + 1);
          final totalSamples = ((head[b + 13] & 0x0F) << 32) |
              (head[b + 14] << 24) | (head[b + 15] << 16) | (head[b + 16] << 8) | head[b + 17];
          if (sampleRate < 8000 || sampleRate > 192000) return null;
          final duration = totalSamples > 0 ? totalSamples / sampleRate : 0.0;
          final bitrate = duration > 0 ? (file.lengthSync() * 8 / duration / 1000).round() : 0;
          return AudioTrackInfo(
            codec: 'FLAC',
            sampleRate: sampleRate,
            bitrateKbps: bitrate,
            channels: channels,
          );
        }
        pos += len; // 未解析的块直接跳过（含 PADDING / PICTURE 等大块）。
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  // ---------------------------------------------------------------- WAV

  /// WAV：`RIFF....WAVE` + chunk 链；`fmt ` chunk 给音频格式 / 声道 / 采样率 /
  /// byteRate（字节/秒 → 码率）。
  static AudioTrackInfo? _parseWav(File file) {
    final raf = file.openSync();
    try {
      final head = raf.readSync(_maxHeaderBytes);
      if (head.length < 12 ||
          head[0] != 0x52 || head[1] != 0x49 || head[2] != 0x46 || head[3] != 0x46 ||
          head[8] != 0x57 || head[9] != 0x41 || head[10] != 0x56 || head[11] != 0x45) {
        return null;
      }
      var pos = 12;
      while (pos + 8 <= head.length) {
        final id = String.fromCharCodes(head.sublist(pos, pos + 4));
        final size = head[pos + 4] | (head[pos + 5] << 8) | (head[pos + 6] << 16) | (head[pos + 7] << 24);
        final body = pos + 8;
        if (id == 'fmt ' && size >= 16 && body + 16 <= head.length) {
          final format = head[body] | (head[body + 1] << 8);
          final channels = head[body + 2] | (head[body + 3] << 8);
          final sampleRate = head[body + 4] | (head[body + 5] << 8) |
              (head[body + 6] << 16) | (head[body + 7] << 24);
          final byteRate = head[body + 8] | (head[body + 9] << 8) |
              (head[body + 10] << 16) | (head[body + 11] << 24);
          if (sampleRate < 8000 || sampleRate > 192000) return null;
          final codec = switch (format) {
            1 => 'PCM',
            3 => 'IEEE Float',
            6 => 'A-law',
            7 => 'μ-law',
            _ => 'WAV',
          };
          return AudioTrackInfo(
            codec: codec,
            sampleRate: sampleRate,
            bitrateKbps: byteRate ~/ 125,
            channels: channels == 0 ? 2 : channels,
          );
        }
        // chunk 按偶数字节对齐；size 异常时停下避免死循环。
        final step = size + (size.isOdd ? 1 : 0);
        if (step <= 0) break;
        pos = body + step;
      }
      return null;
    } finally {
      raf.closeSync();
    }
  }

  // ------------------------------------------------------------ Ogg Vorbis/Opus

  /// Ogg：identification header 一定在第一个 page 内，直接在头部字节里找
  /// `\x01vorbis` / `OpusHead` 魔数，避开 Ogg 页分段（lacing value）解析。
  static AudioTrackInfo? _parseOgg(File file) {
    final raf = file.openSync();
    final List<int> head;
    try {
      head = raf.readSync(_maxHeaderBytes);
    } finally {
      raf.closeSync();
    }
    if (head.length < 4 || head[0] != 0x4F || head[1] != 0x67 || head[2] != 0x67 || head[3] != 0x53) {
      return null;
    }
    // Vorbis identification: 0x01 'vorbis' + version(4) + channels(1) +
    // sampleRate(4 LE) + bitrateMax(4) + bitrateNominal(4) + bitrateMin(4)
    final vorbis = _indexOfBytes(head, [0x01, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73]);
    if (vorbis >= 0 && vorbis + 28 <= head.length) {
      final p = vorbis + 7;
      final channels = head[p + 4];
      final sampleRate = head[p + 5] | (head[p + 6] << 8) | (head[p + 7] << 16) | (head[p + 8] << 24);
      // bitrate_nominal 是有符号 32 位：-1（0xFFFFFFFF）表示未指定/VBR，
      // 按无符号读会变成 4294967295，显示出约 429 万 kbps。
      final nominal = _signed32(
          head[p + 13] | (head[p + 14] << 8) | (head[p + 15] << 16) | (head[p + 16] << 24));
      if (sampleRate < 8000 || sampleRate > 192000 || channels < 1 || channels > 8) {
        return null;
      }
      return AudioTrackInfo(
        codec: 'Vorbis',
        sampleRate: sampleRate,
        bitrateKbps: nominal > 0 ? nominal ~/ 1000 : 0,
        channels: channels,
      );
    }
    // OpusHead: 'OpusHead' + version(1) + channels(1) + preSkip(2 LE) +
    // inputSampleRate(4 LE)（Opus 输出固定 48kHz，这里展示输入采样率）。
    // 只读到 inputSampleRate 为止（后面是 outputGain/mappingFamily，用不到）。
    final opus = _indexOfBytes(head, [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64]);
    if (opus >= 0 && opus + 16 <= head.length) {
      final p = opus + 8;
      final version = head[p];
      final channels = head[p + 1];
      final sampleRate = head[p + 4] | (head[p + 5] << 8) | (head[p + 6] << 16) | (head[p + 7] << 24);
      // 只认 v1；声道 1..8；输入采样率允许 0（表示由解码器按 48k 输出）。
      if (version != 1) return null;
      if (channels < 1 || channels > 8) return null;
      if (sampleRate > 192000) return null;
      return AudioTrackInfo(
        codec: 'Opus',
        sampleRate: sampleRate > 0 ? sampleRate : 48000,
        bitrateKbps: 0,
        channels: channels,
      );
    }
    return null;
  }

  /// 32 位小端有符号重解释（Dart int 是任意精度，需要手动做符号扩展）。
  static int _signed32(int value) => value >= 0x80000000 ? value - 0x100000000 : value;
}
