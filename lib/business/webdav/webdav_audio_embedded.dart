import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';

/// 音频文件里内嵌的一章：M4B 的章节轨 / Nero 章节，或 MP3 的 ID3 CHAP 帧。
/// 时间都是相对文件开头的毫秒。
class WebDavChapter {
  const WebDavChapter({
    required this.title,
    required this.startMs,
    this.endMs = 0,
    this.endEstimated = false,
  });

  /// 章节名；写章的工具没起名字时是空串。
  final String title;

  /// 这一章从文件的哪儿开始。
  final int startMs;

  /// 到哪儿结束（排他端）。0 = 文件里没写终点，连文件多长都不知道：
  /// 播起来（播放器报出时长）才说得准。
  final int endMs;

  /// 终点不是文件里写的，是按文件大小 / 码率估出来的（变码率的老 MP3 会有出入）。
  final bool endEstimated;

  double get startSeconds => startMs / 1000;

  /// 时长（秒）；终点未知返回 0。
  double get durationSeconds => endMs > startMs ? (endMs - startMs) / 1000 : 0;

  /// [seconds] 是不是落在这一章里。终点未知的一章算到文件结尾。
  bool contains(double seconds) {
    if (seconds < startMs / 1000) return false;
    return endMs <= startMs || seconds < endMs / 1000;
  }

  /// 这一章里已经过了多少秒；不在这章里返回 null。
  double? positionOf(double seconds) => contains(seconds) ? math.max(0.0, seconds - startSeconds) : null;

  List<Object> toJson() => [startMs, endMs, title, if (endEstimated) 1];

  factory WebDavChapter.fromJson(Object? json) {
    if (json is! List || json.length < 3) return const WebDavChapter(title: '', startMs: 0);
    return WebDavChapter(
      startMs: _int(json[0]),
      endMs: _int(json[1]),
      title: (json[2] ?? '').toString(),
      endEstimated: json.length > 3 && _int(json[3]) == 1,
    );
  }

  static int _int(Object? value) => value is num ? value.toInt() : int.tryParse('$value') ?? 0;
}

/// [seconds] 落在第几章（下标）；一章都不是返回 -1。
int chapterIndexAt(List<WebDavChapter> chapters, double seconds) {
  for (var i = 0; i < chapters.length; i++) {
    if (chapters[i].contains(seconds)) return i;
  }
  return -1;
}

/// 内嵌封面（MP4 的 covr / MP3 的 APIC）。
class EmbeddedCover {
  const EmbeddedCover({required this.bytes, required this.isPng});

  final Uint8List bytes;
  final bool isPng;

  String get mimeType => isPng ? 'image/png' : 'image/jpeg';
}

/// 一个音频文件里读到的内嵌内容。
class AudioEmbedded {
  const AudioEmbedded({this.chapters = const [], this.cover, this.coverChecked = false});

  final List<WebDavChapter> chapters;
  final EmbeddedCover? cover;

  /// 封面查没查过。调用方不要封面时 [cover] 为 null，不代表文件里没有。
  final bool coverChecked;

  static const AudioEmbedded none = AudioEmbedded();
}

/// 文件读不了：结构坏了、服务器不理 Range、或者读的过程中文件变了。
class AudioReadException implements Exception {
  const AudioReadException(this.message);

  final String message;

  @override
  String toString() => 'AudioReadException($message)';
}

// ------------------------------------------------------------------ 按字节区间读文件

/// 按字节区间读一个音频文件。
///
/// 解析器只认这个接口：本地缓存文件和 WebDAV 的 Range 请求各有一份实现。远端读的
/// 都是零头（文件头、目录区、几十字节的章节文本），一本几百 MB 的 M4B 不会为了
/// 章节目录被整个下载下来。
abstract class AudioByteReader {
  AudioByteReader(this.length);

  /// 文件总字节数。远端文件事先不知道时是 0，第一次读完就知道了。
  int length;

  /// 这次会话里出现过「声明的字节数没读够就到了流末尾」：多半是网关把 206
  /// 截断了。上层据此不把残表缓存进磁盘（同一次请求下次就能读全）。
  bool sawShortRead = false;

  /// 读 [offset] 起的 [count] 个字节；到文件尾了会短一些。
  Future<Uint8List> read(int offset, int count);

  /// 发了多少次网络请求（本地文件恒为 0）。
  int get requests => 0;

  Future<void> close() async {}
}

/// 本地缓存文件。
class LocalAudioByteReader extends AudioByteReader {
  LocalAudioByteReader(this.file) : super(file.lengthSync());

  final File file;
  RandomAccessFile? _handle;

  @override
  Future<Uint8List> read(int offset, int count) async {
    final handle = _handle ??= await file.open();
    await handle.setPosition(offset);
    return handle.read(count);
  }

  @override
  Future<void> close() async {
    await _handle?.close();
    _handle = null;
  }
}

/// 一段已经在内存里的字节：先整个读下来的 ID3 标签，或者测试造的假文件。
class MemoryAudioByteReader extends AudioByteReader {
  MemoryAudioByteReader(this.bytes, {this.base = 0}) : super(bytes.length + base);

  final Uint8List bytes;

  /// 这段字节在文件里的起点。
  final int base;

  @override
  Future<Uint8List> read(int offset, int count) async {
    final from = math.max(0, offset - base);
    final to = math.min(bytes.length, offset - base + count);
    if (to <= from) return Uint8List(0);
    return Uint8List.sublistView(bytes, from, to);
  }
}

/// WebDAV 上的文件：每次 [read] 是一个 Range 请求。
///
/// 带上 [validator]（ETag）做 If-Range：读到一半文件被换了，服务器会回 200 而不是 206，
/// 这时直接报错，不把两个版本的字节拼在一起。
class WebDavAudioByteReader extends AudioByteReader {
  WebDavAudioByteReader(this.api, this.hrefPath, {this.validator, int length = 0}) : super(length);

  final WebDavApi api;
  final String hrefPath;
  final String? validator;

  int _requests = 0;

  @override
  int get requests => _requests;

  static final RegExp _contentRange = RegExp(r'^bytes\s+(\d+)-(\d+)(?:/(\d+|\*))?', caseSensitive: false);

  @override
  Future<Uint8List> read(int offset, int count) async {
    final total = length;
    if (total > 0 && offset >= total) return Uint8List(0);
    final end = total > 0 ? math.min(offset + count, total) - 1 : offset + count - 1;
    _requests++;
    final response = await api.getWithRedirects(
      hrefPath,
      range: 'bytes=$offset-$end',
      ifRange: validator,
    );
    try {
      // 200 = 服务器不理 Range（或者 If-Range 对不上，文件变了）：这次读的不可信。
      if (response.statusCode != 206) throw AudioReadException('range status ${response.statusCode}');
      // 206 的 Content-Range 是定位依据；个别网关不带它，就退化为「按长度自证」。
      final match = _contentRange.firstMatch(response.headers['content-range'] ?? '');
      int? endDeclared;
      if (match == null) {
        LogUtils.logw('WEBDAV', '206 without content-range for $hrefPath');
      } else {
        final start = int.tryParse(match.group(1)!);
        endDeclared = int.tryParse(match.group(2)!);
        if (start == null || endDeclared == null || endDeclared < start) {
          throw AudioReadException('bad content-range');
        }
        if (start != offset) throw AudioReadException('range starts at $start');
        final declared = match.group(3);
        final total = declared == null || declared == '*' ? null : int.tryParse(declared);
        if (total != null) {
          // 服务器上的文件被替换（长度变了）：按新长度继续；If-Range 会拦住版本混读。
          if (length > 0 && total != length) {
            LogUtils.logw('WEBDAV', 'size changed $length -> $total for $hrefPath');
          }
          length = total;
        }
        if (endDeclared > end) {
          // 服务器给了比请求更宽的窗口：按请求长度截断即可，不算错误。
          LogUtils.logw('WEBDAV', 'range end $endDeclared > $end for $hrefPath, truncate');
        }
      }
      final expected = endDeclared != null ? math.min(endDeclared - offset + 1, count) : count;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(WebDavApi.timeout)) {
        builder.add(chunk);
        if (builder.length >= expected) break;
      }
      final bytes = builder.takeBytes();
      if (endDeclared != null) {
        // 短读交给上层按实际长度处理（解析器会判数据不足），不整条链路失败。
        if (bytes.length < expected) {
          sawShortRead = true;
          return bytes;
        }
        return bytes.length > expected ? Uint8List.sublistView(bytes, 0, expected) : bytes;
      }
      return bytes.length > count ? Uint8List.sublistView(bytes, 0, count) : bytes;

    } finally {
      WebDavApi.closeBody(response);
    }
  }
}

// ------------------------------------------------------------------ 认容器 + 读取入口

enum AudioContainer { mp4, id3, mpegAudio, other }

/// 看文件头认容器，不看扩展名：M4B / M4A / MP4 / MOV 都是 MP4 的 box 结构，
/// 扩展名叫什么、ftyp 的 brand 是什么都不影响解析。
AudioContainer sniffContainer(Uint8List head) {
  if (head.length >= 10 && head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) return AudioContainer.id3;
  if (head.length >= 8) {
    const mp4Heads = {'ftyp', 'moov', 'mdat', 'free', 'skip', 'wide', 'pnot', 'styp'};
    if (mp4Heads.contains(String.fromCharCodes(head, 4, 8))) return AudioContainer.mp4;
  }
  // 裸的 MPEG 音频帧（MP3 / AAC-ADTS）：帧头 11 位同步字，没有 ID3 标签也就没有章节。
  if (head.length >= 4 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) return AudioContainer.mpegAudio;
  return AudioContainer.other;
}

/// 读一个音频文件的内嵌章节（顺带可以取内嵌封面）。认不出容器、或者文件里没写章节，
/// 都回 [AudioEmbedded.none]，不抛。
class AudioEmbeddedReader {
  AudioEmbeddedReader(this._reader);

  final AudioByteReader _reader;

  Future<AudioEmbedded> read({bool withCover = true}) async {
    final reader = _reader;
    final known = reader.length > 0;
    if (known && reader.length < 8) return AudioEmbedded.none;
    final head = await reader.read(0, known ? math.min(16, reader.length) : 16);
    // 文件头读过了就交给下面的解析器接着用，不再为同一个位置请求第二次。
    switch (sniffContainer(head)) {
      case AudioContainer.mp4:
        return Mp4EmbeddedReader(reader, head).read(withCover: withCover);
      case AudioContainer.id3:
        return Id3EmbeddedReader(reader, head).read(withCover: withCover);
      default:
        return AudioEmbedded.none;
    }
  }
}

// ------------------------------------------------------------------ 二进制小工具

class _Box {
  const _Box(this.type, this.start, this.header, this.size);

  final String type;

  /// box 在缓冲区里的起点（含 box 头）。
  final int start;

  /// box 头多长（8，带 64 位大小的是 16）。
  final int header;
  final int size;

  int get body => start + header;
  int get end => start + size;
}

/// 依次列出 [start, end) 里的 box；遇到大小不对的就停（文件坏了，别越界）。
Iterable<_Box> _boxes(Uint8List buf, int start, int end) sync* {
  var pos = start;
  while (pos + 8 <= end && pos + 8 <= buf.length) {
    final view = ByteData.sublistView(buf, pos, math.min(math.min(end, buf.length), pos + 16));
    var size = view.getUint32(0);
    var header = 8;
    if (size == 1) {
      if (view.lengthInBytes < 16) return;
      size = view.getUint64(8);
      header = 16;
    } else if (size == 0) {
      size = end - pos;
    }
    // 64 位 box size 可能极大：用 size > end - pos 比较，避免 pos + size 溢出绕过后面的边界判断。
    if (size < header || size > end - pos) return;
    yield _Box(String.fromCharCodes(buf, pos + 4, pos + 8), pos, header, size);
    pos += size;
  }
}

/// 文件里没声明编码的字节串（Nero 章节名、老式 text 样本）：先是 UTF-8，不是再按 Latin-1。
String _utf8OrLatin1(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}

String _stripText(String text) => text.replaceAll('\x00', '').replaceAll('\uFEFF', '').trim();

/// 去掉 ID3 的「反同步」：0xFF 后面垫的 0x00 不是内容，要拿掉才是原始字节。
Uint8List _deUnsync(Uint8List bytes) {
  var padded = false;
  for (var i = 0; i + 1 < bytes.length; i++) {
    if (bytes[i] == 0xFF && bytes[i + 1] == 0x00) {
      padded = true;
      break;
    }
  }
  if (!padded) return bytes;
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < bytes.length; i++) {
    out.addByte(bytes[i]);
    if (bytes[i] == 0xFF && i + 1 < bytes.length && bytes[i + 1] == 0x00) i++;
  }
  return out.takeBytes();
}

/// 去掉一段帧正文里的反同步，最多还原 [logicalSize] 个字节，同时返回实际吃掉的原始字节数。
({Uint8List bytes, int consumed}) _deUnsyncPrefix(Uint8List raw, int from, int logicalSize) {
  final out = BytesBuilder(copy: false);
  var i = from;
  var produced = 0;
  while (i < raw.length && produced < logicalSize) {
    out.addByte(raw[i]);
    if (raw[i] == 0xFF && i + 1 < raw.length && raw[i + 1] == 0x00) {
      i += 2;
    } else {
      i++;
    }
    produced++;
  }
  return (bytes: out.takeBytes(), consumed: i - from);
}

int _syncsafe(ByteData bd, int offset) =>
    ((bd.getUint8(offset) & 0x7F) << 21) |
    ((bd.getUint8(offset + 1) & 0x7F) << 14) |
    ((bd.getUint8(offset + 2) & 0x7F) << 7) |
    (bd.getUint8(offset + 3) & 0x7F);

final RegExp _frameId = RegExp(r'^[A-Z0-9]{4}$');

// ================================================================== MP4 家族

class _Track {
  int id = 0;
  String handler = '';
  String sampleEntry = '';
  int timescale = 0;
  int durationTicks = 0;

  /// 编辑列表（elst）的 media_time：这一轨从媒体的哪个时间点开始呈现。
  int editMediaTime = 0;

  /// tref/chap：这一轨挂的章节轨 ID。
  final chapterIds = <int>[];
  final stts = <({int count, int delta})>[];
  final stsc = <({int first, int per})>[];
  int fixedSampleSize = 0;
  List<int> sampleSizes = const [];
  List<int> chunkOffsets = const [];

  bool get hasSamples => timescale > 0 && chunkOffsets.isNotEmpty && stts.isNotEmpty;
}

/// MP4 家族（M4A / M4B / MP4 / MOV）的内嵌内容。
///
/// 章节有两种写法，多数工具两种都写：
/// * Nero 章节：`moov/udta/chpl`，只有起点和名字，都在 moov 里，不用再请求；
/// * 章节轨：一条文本轨（`tref/chap` 挂在音轨上），每章一个样本，文本散在文件里，
///   要按样本表再去读几段字节。
///
/// 有 chpl 就用 chpl（省请求），没有才读章节轨。
class Mp4EmbeddedReader {
  Mp4EmbeddedReader(this._reader, [this._head]);

  final AudioByteReader _reader;

  /// 已经读过的文件头（头 16 字节）。
  final Uint8List? _head;

  /// moov 超过这个大小就不读了（正常有声书几十 KB 到几 MB）。
  static const int maxMoovBytes = 32 * 1024 * 1024;
  static const int maxChapters = 5000;

  /// 异常文件可能声明海量轨道/样本表：超限的轨直接当不可用，不把整张表装内存。
  static const int maxTracks = 32;
  static const int maxSamplesPerTrack = 200000;

  /// 相邻两段样本离得这么近就并成一次请求。
  static const int coalesceGap = 4096;
  static const int maxCoalescedRead = 256 * 1024;

  Future<AudioEmbedded> read({bool withCover = true}) async {
    final moov = await _findMoov();
    if (moov == null) return const AudioEmbedded(coverChecked: true);
    final bytes = await _reader.read(moov.offset, moov.size);
    if (bytes.length < moov.size) return const AudioEmbedded(coverChecked: true);

    final tracks = <_Track>[];
    List<WebDavChapter>? fromChpl;
    EmbeddedCover? cover;
    // 整部影片多长（mvhd）：已经去掉编码器垫的头尾，拿它当最后一章的终点。
    // 音轨自己的时长含 AAC 的 priming / padding，会比实际播放长几十毫秒。
    var movieEndMs = 0;
    var audioEndMs = 0;
    for (final child in _boxes(bytes, 0, bytes.length)) {
      switch (child.type) {
        case 'mvhd':
          // v1 的 timescale 在 body+20、duration 在 body+24（64 位）：至少要 32 字节。
          // 先验长度再读版本字节：header-only（size==8）的 mvhd 恰好收尾时，
          // 先读版本字节会 RangeError，把整个 moov 的解析中断。
          final mvhdLen = child.end - child.body;
          final mvhdV1 = mvhdLen >= 20 && bytes[child.body] == 1;
          final mvhdNeed = mvhdV1 ? 32 : 20;
          if (mvhdLen >= mvhdNeed) {
            final v1 = bytes[child.body] == 1;
            final scale = ByteData.sublistView(bytes).getUint32(child.body + (v1 ? 20 : 12));
            final rawDuration = v1 ? ByteData.sublistView(bytes).getUint64(child.body + 24) : ByteData.sublistView(bytes).getUint32(child.body + 16);
            // 64 位字段在 Dart 里回绕成负数：负值/超 32 位都按未知处理。
            final duration = (rawDuration >= 0 && rawDuration < 0xFFFFFFFF) ? rawDuration : 0;
            if (scale > 0 && duration > 0) movieEndMs = duration * 1000 ~/ scale;
          }
        case 'trak':
          if (tracks.length >= maxTracks) break;
          final track = _parseTrak(bytes, child);
          tracks.add(track);
          if (track.handler == 'soun' && track.timescale > 0 && track.durationTicks > 0) {
            audioEndMs = math.max(audioEndMs, track.durationTicks * 1000 ~/ track.timescale);
          }
        case 'udta':
          for (final inner in _boxes(bytes, child.body, child.end)) {
            if (inner.type == 'chpl') {
              fromChpl ??= _parseChpl(bytes, inner);
            } else if (inner.type == 'meta') {
              cover ??= _findCover(bytes, inner);
            }
          }
        case 'meta':
          cover ??= _findCover(bytes, child);
      }
    }
    // chpl 多半排在音轨前面：那时还不知道音频多长，这里补上最后一章的终点。
    final lastEndMs = movieEndMs > 0 ? movieEndMs : audioEndMs;
    if (fromChpl != null && fromChpl.isNotEmpty && fromChpl.last.endMs <= fromChpl.last.startMs && lastEndMs > fromChpl.last.startMs) {
      fromChpl = [
        ...fromChpl.take(fromChpl.length - 1),
        WebDavChapter(title: fromChpl.last.title, startMs: fromChpl.last.startMs, endMs: lastEndMs),
      ];
    }
    final chapters = fromChpl ?? await _readChapterTrack(tracks);
    final hasChapters = chapters != null && chapters.isNotEmpty;
    // 封面在 moov 里，读目录区时顺手就看到了：不管要不要都如实报，调用方可以存下来。
    if (!hasChapters && cover == null) return const AudioEmbedded(coverChecked: true);
    return AudioEmbedded(chapters: chapters ?? const [], cover: cover, coverChecked: true);
  }

  /// 顶层 box 一个个走过去找 moov：多数文件在开头，没做 faststart 的在末尾。
  /// 每个 box 只读 16 字节的头，不碰 mdat。
  Future<({int offset, int size})?> _findMoov() async {
    final length = _reader.length;
    var pos = 0;
    var head = _head;
    for (var guard = 0; guard < 64; guard++) {
      if (length > 0 && pos + 8 > length) return null;
      head ??= await _reader.read(pos, 16);
      if (head.length < 8) return null;
      final view = ByteData.sublistView(head);
      var size = view.getUint32(0);
      var header = 8;
      if (size == 1) {
        if (head.length < 16) return null;
        size = view.getUint64(8);
        header = 16;
      } else if (size == 0) {
        if (length <= 0) return null;
        size = length - pos;
      }
      if (size < header) return null;
      if (length > 0 && size > length - pos) return null;
      if (String.fromCharCodes(head, 4, 8) == 'moov') {
        if (size - header > maxMoovBytes) return null;
        return (offset: pos + header, size: size - header);
      }
      pos += size;
      head = null;
    }
    return null;
  }

  _Track _parseTrak(Uint8List buf, _Box trak) {
    final track = _Track();
    final bd = ByteData.sublistView(buf);
    for (final box in _boxes(buf, trak.body, trak.end)) {
      switch (box.type) {
        case 'tkhd':
          if (box.end - box.body < 24) break;
          final v1 = buf[box.body] == 1;
          // v1 的 track_ID 仍然是 32 位（后面跟 4 字节 reserved）；用 getUint64
          // 会把 reserved 也读进来，章节轨映射就对不上了。
          track.id = bd.getUint32(box.body + (v1 ? 20 : 12));
        case 'tref':
          for (final ref in _boxes(buf, box.body, box.end)) {
            if (ref.type != 'chap') continue;
            for (var p = ref.body; p + 4 <= ref.end; p += 4) {
              track.chapterIds.add(bd.getUint32(p));
            }
          }
        case 'edts':
          for (final edts in _boxes(buf, box.body, box.end)) {
            final elstV1 = edts.end - edts.body >= 8 && buf[edts.body] == 1;
            // v1 的 media_time 是 64 位（body+16..24）：至少要 24 字节。
            if (edts.type != 'elst' || edts.end - edts.body < (elstV1 ? 24 : 17)) continue;
            track.editMediaTime = elstV1 ? bd.getInt64(edts.body + 16) : bd.getInt32(edts.body + 12);
          }
        case 'mdia':
          _parseMdia(buf, box, track);
      }
    }
    return track;
  }

  void _parseMdia(Uint8List buf, _Box mdia, _Track track) {
    final bd = ByteData.sublistView(buf);
    for (final box in _boxes(buf, mdia.body, mdia.end)) {
      switch (box.type) {
        case 'mdhd':
          // v1 的 timescale 在 body+20、duration 在 body+24（64 位）：至少要 32 字节。
          final mdhdV1 = box.end - box.body >= 8 && buf[box.body] == 1;
          if (box.end - box.body < (mdhdV1 ? 32 : 20)) break;
          track.timescale = bd.getUint32(box.body + (mdhdV1 ? 20 : 12));
          final rawTicks = mdhdV1 ? bd.getUint64(box.body + 24) : bd.getUint32(box.body + 16);
          // 64 位回绕负值按未知处理（负 ticks 经 _align 会归零成全零长章节）。
          track.durationTicks = (rawTicks >= 0 && rawTicks < 0xFFFFFFFF) ? rawTicks : 0;
        case 'hdlr':
          if (box.end - box.body >= 12) track.handler = String.fromCharCodes(buf, box.body + 8, box.body + 12);
        case 'minf':
          for (final minf in _boxes(buf, box.body, box.end)) {
            if (minf.type == 'stbl') _parseStbl(buf, minf, track);
          }
      }
    }
  }

  void _parseStbl(Uint8List buf, _Box stbl, _Track track) {
    final bd = ByteData.sublistView(buf);
    for (final box in _boxes(buf, stbl.body, stbl.end)) {
      if (box.end - box.body < 8) continue;
      final count = bd.getUint32(box.body + 4);
      switch (box.type) {
        case 'stsd':
          if (box.end - box.body >= 16) track.sampleEntry = String.fromCharCodes(buf, box.body + 12, box.body + 16);
        case 'stts':
          for (var i = 0; i < count && i < maxSamplesPerTrack && box.body + 16 + i * 8 <= box.end; i++) {
            final entry = box.body + 8 + i * 8;
            track.stts.add((count: bd.getUint32(entry), delta: bd.getUint32(entry + 4)));
          }
        case 'stsc':
          for (var i = 0; i < count && i < maxSamplesPerTrack && box.body + 20 + i * 12 <= box.end; i++) {
            final entry = box.body + 8 + i * 12;
            track.stsc.add((first: bd.getUint32(entry), per: bd.getUint32(entry + 4)));
          }
        case 'stsz':
          track.fixedSampleSize = bd.getUint32(box.body + 4);
          // 样本数在 body+8..11：表体不足 12 字节就没有这个字段，别越过表尾去读
          // 下一个盒子的字节（表在 moov 末尾时直接越界）。
          if (track.fixedSampleSize == 0 && box.end - box.body >= 12) {
            // stsz：样本大小(4) 在前、样本数(4) 在后，和别的表不一样。
            final samples = bd.getUint32(box.body + 8);
            if (samples > maxSamplesPerTrack) break;
            track.sampleSizes = [
              for (var i = 0; i < samples && box.body + 16 + i * 4 <= box.end; i++) bd.getUint32(box.body + 12 + i * 4),
            ];
          }
        case 'stco':
          {
            final entries = math.min(count, maxSamplesPerTrack);
            track.chunkOffsets = [
              for (var i = 0; i < entries && box.body + 12 + i * 4 <= box.end; i++) bd.getUint32(box.body + 8 + i * 4),
            ];
          }
        case 'co64':
          {
            final entries = math.min(count, maxSamplesPerTrack);
            track.chunkOffsets = [
              for (var i = 0; i < entries && box.body + 16 + i * 8 <= box.end; i++) bd.getUint64(box.body + 8 + i * 8),
            ];
          }
      }
    }
  }

  /// Nero 章节：`版本(1) 标志(3) [v1: 保留(4)] 章数(1)`，之后每章
  /// `时间戳(8, 100 纳秒) 名字长度(1) 名字`。
  List<WebDavChapter> _parseChpl(Uint8List buf, _Box box) {
    final bd = ByteData.sublistView(buf);
    var p = box.body;
    if (p + 5 > box.end) return const [];
    final version = buf[p];
    p += 4;
    if (version == 1) {
      // v1 在版本/标志后还有 4 字节保留：连章数一起要凑足 9 字节，别越过 box 读。
      if (p + 5 > box.end) return const [];
      p += 4;
    }
    final declared = buf[p];
    p += 1;
    // 章数超过 255 时有的工具写 0xFF：那就一直读到 box 末尾。
    final limit = declared == 0xFF ? maxChapters : declared;
    final starts = <int>[];
    final titles = <String>[];
    while (starts.length < limit && p + 9 <= box.end) {
      final stamp = bd.getUint64(p);
      p += 8;
      final length = buf[p];
      p += 1;
      if (p + length > box.end) break;
      titles.add(_stripText(_utf8OrLatin1(Uint8List.sublistView(buf, p, p + length))));
      // 64 位时间戳回绕成负数时（≥2^63）按坏数据丢弃这一章——
      // 负 startMs 排序后会抢到最前，contains 对任意正秒数都误判命中。
      if (stamp >= 0 && stamp < 0x7FFFFFFFFFFFFFFF) {
        starts.add(stamp ~/ 10000);
      } else {
        titles.removeLast();
      }
      p += length;
    }
    return [
      for (var i = 0; i < starts.length; i++)
        WebDavChapter(title: titles[i], startMs: starts[i], endMs: i + 1 < starts.length ? starts[i + 1] : 0),
    ];
  }

  /// 章节轨：挂在音轨上的那条文本轨。每章一个样本：时长查 stts，位置查样本表。
  Future<List<WebDavChapter>?> _readChapterTrack(List<_Track> tracks) async {
    _Track? found;
    for (final track in tracks) {
      if (track.handler != 'soun' && track.handler != 'vide') continue;
      for (final id in track.chapterIds) {
        for (final candidate in tracks) {
          if (candidate.id == id && candidate.hasSamples) found = candidate;
        }
      }
      if (found != null) break;
    }
    final track = found;
    if (track == null) return null;

    // 每个样本的时长（tick）：把 stts 的（段数，时长）展开。
    final ticks = <int>[];
    for (final run in track.stts) {
      for (var i = 0; i < run.count && ticks.length < maxChapters; i++) {
        ticks.add(run.delta);
      }
    }
    final sizes = track.fixedSampleSize > 0 ? List<int>.filled(ticks.length, track.fixedSampleSize) : track.sampleSizes;
    final count = math.min(ticks.length, sizes.length);
    if (count == 0) return null;

    // 每个样本在文件里的位置：按 stsc 把样本分进各个 chunk，chunk 里样本是连着放的。
    final offsets = List<int>.filled(count, -1);
    final runs = track.stsc;
    var sample = 0;
    var run = 0;
    for (var chunk = 0; chunk < track.chunkOffsets.length && sample < count; chunk++) {
      final chunkNo = chunk + 1;
      while (run + 1 < runs.length && runs[run + 1].first <= chunkNo) {
        run++;
      }
      final perChunk = runs.isEmpty ? count : runs[run].per;
      var offset = track.chunkOffsets[chunk];
      for (var k = 0; k < perChunk && sample < count; k++, sample++) {
        offsets[sample] = offset;
        offset += sizes[sample];
      }
    }
    final found2 = sample;
    if (found2 == 0 || offsets.any((o) => o < 0)) return null;

    // 章节文本：按 chunk 合并成读取区间，离得近的并成一次请求。
    final texts = List<String>.filled(found2, '');
    var i = 0;
    while (i < found2) {
      var j = i;
      var rangeEnd = offsets[i] + sizes[i];
      while (j + 1 < found2 &&
          offsets[j + 1] >= rangeEnd &&
          offsets[j + 1] - rangeEnd <= coalesceGap &&
          offsets[j + 1] + sizes[j + 1] - offsets[i] <= maxCoalescedRead) {
        j++;
        rangeEnd = offsets[j] + sizes[j];
      }
      if (rangeEnd <= offsets[i]) {
        // 空样本（畸形样本表）：不发 bytes=N-(N-1) 这种非法请求——服务器回 416/200
        // 会让整条章节轨作废，为一个零长文本不值。
        i = j + 1;
        continue;
      }
      final bytes = await _reader.read(offsets[i], rangeEnd - offsets[i]);
      for (var k = i; k <= j; k++) {
        final from = offsets[k] - offsets[i];
        if (from < 0 || from >= bytes.length) continue;
        final to = math.min(bytes.length, from + sizes[k]);
        texts[k] = _chapterText(Uint8List.sublistView(bytes, from, to), track.sampleEntry);
      }
      i = j + 1;
    }

    // 起点 = 前面各样本时长之和；这一轨有编辑列表时按它对齐。
    final scale = track.timescale;
    var cumulative = 0;
    final chapters = <WebDavChapter>[];
    for (var k = 0; k < found2; k++) {
      final startMs = _align(cumulative, scale, track.editMediaTime);
      final endTicks = k + 1 < found2 ? cumulative + ticks[k] : track.durationTicks;
      chapters.add(WebDavChapter(title: texts[k], startMs: startMs, endMs: math.max(startMs, _align(endTicks, scale, track.editMediaTime))));
      cumulative += ticks[k];
    }
    chapters.sort((a, b) => a.startMs.compareTo(b.startMs));
    return chapters;
  }

  static int _align(int ticks, int scale, int editMediaTime) {
    if (scale <= 0) return 0;
    if (ticks <= 0) return 0;
    final value = (ticks - editMediaTime) * 1000 ~/ scale;
    return value < 0 ? 0 : value;
  }

  /// 章节样本：16 位文本长度 + UTF-8 文本，后面可能还跟着 encd / styl 之类的小 box（不看）。
  /// 老式的 text 样本入口在长度后面还多一个 8 位长度。
  static String _chapterText(Uint8List sample, String entry) {
    if (sample.length < 3) return '';
    final declared = (sample[0] << 8) | sample[1];
    var start = 2;
    var length = declared;
    if (entry == 'text' && sample[2] == (declared & 0xFF) - 1) {
      start = 3;
      length = sample[2];
    }
    // 长度字段不靠谱（写 0 的、或者越界的）：取到第一个 0 字节为止。
    if (length <= 0 || start + length > sample.length) {
      final zero = sample.indexOf(0, start);
      final end = zero < 0 ? sample.length : zero;
      return _stripText(_utf8OrLatin1(Uint8List.sublistView(sample, start, end)));
    }
    return _stripText(_utf8OrLatin1(Uint8List.sublistView(sample, start, start + length)));
  }

  /// `meta/ilst/covr/data`：前 4 字节是类型（13 = JPEG、14 = PNG），再 4 字节 locale，然后是图片。
  static EmbeddedCover? _findCover(Uint8List buf, _Box meta) {
    for (final ilst in _boxes(buf, meta.body + 4, meta.end)) {
      if (ilst.type != 'ilst') continue;
      for (final item in _boxes(buf, ilst.body, ilst.end)) {
        if (item.type != 'covr') continue;
        for (final data in _boxes(buf, item.body, item.end)) {
          if (data.type != 'data' || data.end - data.body < 9) continue;
          final payload = Uint8List.sublistView(buf, data.body + 8, data.end);
          // 和 ID3 的 APIC 一样设上限：没有上限的几 MB「封面」会白白占内存和磁盘。
          if (payload.length > Id3EmbeddedReader.maxCoverBytes) continue;
          final isPng = payload.length > 4 && payload[0] == 0x89 && payload[1] == 0x50 && payload[2] == 0x4E;
          final isJpeg = payload.length > 3 && payload[0] == 0xFF && payload[1] == 0xD8 && payload[2] == 0xFF;
          if (!isPng && !isJpeg) continue;
          return EmbeddedCover(bytes: Uint8List.fromList(payload), isPng: isPng);
        }
      }
    }
    return null;
  }
}

// ================================================================== MP3 的 ID3v2 标签

/// MP3 的 ID3v2 标签里的内嵌内容。
///
/// 章节是 CHAP 帧（ID3v2.3 / 2.4）：`元素ID\\0 起点 ms(4) 终点 ms(4) 起点偏移(4) 终点偏移(4)`，
/// 后面跟子帧，`TIT2` 是章节名。标签里可能夹着几百 KB 的内嵌封面：按帧头知道大小，
/// 大帧的正文直接跳过，只读 CHAP / APIC。
class Id3EmbeddedReader {
  Id3EmbeddedReader(this._reader, [this._head]);

  final AudioByteReader _reader;
  final Uint8List? _head;

  /// 一次取多少字节。
  static const int windowBytes = 64 * 1024;
  static const int maxCoverBytes = 8 * 1024 * 1024;
  static const int maxTagBytes = 16 * 1024 * 1024;

  int _major = 4;
  int _tagEnd = 0;
  AudioByteReader _source = MemoryAudioByteReader(Uint8List(0));
  Uint8List _window = Uint8List(0);
  int _windowStart = 0;

  Future<AudioEmbedded> read({bool withCover = true}) async {
    final header = _head ?? await _reader.read(0, 10);
    if (header.length < 10 || sniffContainer(header) != AudioContainer.id3) return AudioEmbedded.none;
    _major = header[3];
    // 2.2 的帧 ID 是 3 个字节，有声书里见不到。
    if (_major < 3 || _major > 4) return AudioEmbedded.none;
    final flags = header[5];
    final declared = _syncsafe(ByteData.sublistView(header), 6);
    if (declared <= 0) return AudioEmbedded.none;
    _tagEnd = _reader.length > 0 ? math.min(10 + declared, _reader.length) : 10 + declared;
    if (_tagEnd <= 10) return AudioEmbedded.none;

    // 反同步：2.3 作用于整个标签（帧长是去掉垫字节之后的），2.4 作用于单个帧。
    // 两种都只能把整个标签读下来再解析；标签里有几 MB 的封面时就不读章节了。
    final unsync = flags & 0x80 != 0;
    final rawV4 = unsync && _major == 4;
    var source = _reader;
    final firstFrame = _tagEnd;
    if (unsync) {
      if (declared > maxTagBytes) return AudioEmbedded.none;
      final raw = await _reader.read(10, _tagEnd - 10);
      source = MemoryAudioByteReader(rawV4 ? raw : _deUnsync(raw), base: 10);
      // 2.3 垫的字节拿掉以后标签变短了。
      _tagEnd = source.length;
    }
    _source = source;
    _window = Uint8List(0);
    final parsed = await _parse(flags, rawV4: rawV4, withCover: withCover);
    final last = parsed.chapters.lastOrNull;
    // 最后一章没写终点（有的工具把 CHAP 的终点写成 0）：拿文件自己的时长补上。
    if (last != null && last.endMs <= last.startMs) {
      final duration = await _audioDurationMs(firstFrame);
      if (duration.ms > last.startMs) {
        parsed.chapters[parsed.chapters.length - 1] = WebDavChapter(
          title: last.title,
          startMs: last.startMs,
          endMs: duration.ms,
          endEstimated: duration.estimated,
        );
      }
    }
    return parsed;
  }

  /// 标签后面那段音频多长。先看 Xing / Info / VBRI 头里记的帧数（精确），
  /// 没有就按第一帧的码率和文件大小估。
  Future<({int ms, bool estimated})> _audioDurationMs(int firstFrame) async {
    final window = await _reader.read(firstFrame, 4096);
    final frame = _MpegFrame.parse(window);
    if (frame == null) return (ms: 0, estimated: false);
    final bd = ByteData.sublistView(window);
    var frames = 0;
    final xingAt = frame.xingOffset;
    if (xingAt + 12 <= window.length) {
      final tag = String.fromCharCodes(window, xingAt, xingAt + 4);
      if (tag == 'Xing' || tag == 'Info') {
        final flags = bd.getUint32(xingAt + 4);
        if (flags & 1 != 0) frames = bd.getUint32(xingAt + 8);
      }
    }
    // 帧数在 36+14..36+17：窗口得够 54 字节，只判 40 的话读到标签后音频不足 54 字节的
    // 文件会越界。
    if (frames == 0 && window.length >= 54 && String.fromCharCodes(window, 36, 40) == 'VBRI') {
      frames = bd.getUint32(36 + 14);
    }
    if (frames > 0) return (ms: frames * frame.samplesPerFrame * 1000 ~/ frame.sampleRate, estimated: false);
    final audioBytes = _reader.length - firstFrame;
    if (audioBytes <= 0 || frame.bitrateKbps <= 0) return (ms: 0, estimated: false);
    // 连帧头都没写的：后面几帧码率都一样（恒定码率）才按首帧码率估。变码率的
    // 估出来能差出几倍，不如留空。
    if (!_constantBitrate(window, frame)) return (ms: 0, estimated: false);
    return (ms: audioBytes * 8 ~/ frame.bitrateKbps, estimated: true);
  }

  /// 第一帧之后连着的几帧是不是都和它同一个码率。
  static bool _constantBitrate(Uint8List window, _MpegFrame first) {
    var offset = first.byteLength(window);
    var checked = 0;
    while (offset + 4 <= window.length && checked < 8) {
      final frame = _MpegFrame.parse(Uint8List.sublistView(window, offset, offset + 4));
      // 窗口里不够四帧就不下结论。
      if (frame == null) return checked >= 4;
      if (frame.sampleRate != first.sampleRate || frame.bitrateKbps != first.bitrateKbps) return false;
      offset += frame.byteLength(window, at: offset);
      checked++;
    }
    return checked >= 4;
  }

  /// 读 [pos, pos + count)。够不着就挪窗口；窗口一次取 64KB，正文很大的帧按需再取。
  Future<Uint8List> _at(int pos, int count) async {
    if (pos >= _windowStart && pos + count <= _windowStart + _window.length) {
      return Uint8List.sublistView(_window, pos - _windowStart, pos - _windowStart + count);
    }
    final size = math.min(math.max(count, windowBytes), _tagEnd - pos);
    if (size <= 0) return Uint8List(0);
    _window = await _source.read(pos, size);
    _windowStart = pos;
    if (_window.length >= count) return Uint8List.sublistView(_window, 0, count);
    return _window;
  }

  Future<AudioEmbedded> _parse(int flags, {required bool rawV4, required bool withCover}) async {
    final chapters = <WebDavChapter>[];
    EmbeddedCover? cover;
    var pos = 10;

    // 扩展头：2.4 的大小含它自己那 4 字节，2.3 的不含。
    if (flags & 0x40 != 0) {
      final head = await _at(pos, 6);
      if (head.length < 6) return AudioEmbedded.none;
      final size = _major == 4 ? _syncsafe(ByteData.sublistView(head), 0) : ByteData.sublistView(head).getUint32(0);
      pos += _major == 4 ? size : size + 4;
    }

    // 帧大小有歧义时（2.4 该用 syncsafe，但有的工具按 2.3 的普通 4 字节写）留一个回退位置。
    var fallback = -1;
    while (pos + 10 <= _tagEnd) {
      final head = await _at(pos, 10);
      if (head.length < 10) break;
      final id = String.fromCharCodes(head, 0, 4);
      if (head[0] == 0) break; // 全 0：后面是填充
      if (!_frameId.hasMatch(id)) {
        if (fallback > pos) {
          pos = fallback;
          fallback = -1;
          continue;
        }
        break; // 结构坏了
      }
      final bd = ByteData.sublistView(head);
      final frameFlags = (head[8] << 8) | head[9];
      var size = _major == 4 ? _syncsafe(bd, 4) : bd.getUint32(4);
      if (_major == 4) {
        final plain = bd.getUint32(4);
        if (plain != size && pos + 10 + plain + 10 <= _tagEnd) fallback = pos + 10 + plain;
      }
      var bodyStart = pos + 10;
      var bodySize = size;
      var unreadable = false;
      var frameUnsync = false;
      if (_major == 4) {
        // v2.4 格式标志 %0h00kmnp：h=0x40 分组标识（1 字节）、k=0x08 压缩、
        // m=0x04 加密、n=0x02 帧级反同步、p=0x01 数据长度指示（4 字节）。
        // 旧实现把 0x02 当数据长度指示跳 4 字节：真带反同步的帧正文会读错位，
        // 真带长度指示的帧又没跳。
        if (frameFlags & 0x40 != 0) {
          bodyStart += 1; // 分组标识
          bodySize -= 1;
        }
        if (frameFlags & 0x01 != 0) {
          bodyStart += 4; // 数据长度指示
          bodySize -= 4;
        }
        frameUnsync = frameFlags & 0x02 != 0; // 帧级反同步
        unreadable = frameFlags & 0x0C != 0; // 压缩 / 加密
      } else {
        if (frameFlags & 0x20 != 0) bodyStart += 1; // 分组标识
        unreadable = frameFlags & 0xC0 != 0;
      }
      if (size <= 0 || bodySize <= 0 || unreadable || bodyStart + size > _tagEnd) {
        pos += 10 + size;
        continue;
      }
      final isChap = id == 'CHAP';
      final isApic = id == 'APIC' && withCover && cover == null && bodySize <= maxCoverBytes;
      if (isChap || isApic) {
        var body = await _at(bodyStart, bodySize);
        if (rawV4 || frameUnsync) {
          final deunsynced = _deUnsyncPrefix(body, 0, bodySize);
          body = deunsynced.bytes;
          size = deunsynced.consumed;
        }
        if (body.isNotEmpty) {
          if (isChap) {
            final chap = _parseChap(body);
            if (chap != null) chapters.add(chap);
          } else {
            cover = _parseApic(body);
          }
        }
      } else if (rawV4 || frameUnsync) {
        // 反同步流的物理长度比逻辑长度长（0xFF 后垫了 0x00）：跳过的帧也要按
        // 物理长度推进，否则下一帧头会读到正文里，后面的 CHAP 全部丢掉。
        final body = await _at(bodyStart, bodySize);
        size = _deUnsyncPrefix(body, 0, bodySize).consumed;
      }
      pos += 10 + size;
    }
    // 调用方不要封面时封面那几帧根本没看：如实报「没查」。
    if (chapters.isEmpty && cover == null) {
      return withCover ? const AudioEmbedded(coverChecked: true) : AudioEmbedded.none;
    }
    chapters.sort((a, b) => a.startMs.compareTo(b.startMs));
    return AudioEmbedded(chapters: chapters, cover: cover, coverChecked: withCover);
  }

  /// CHAP 帧：元素 ID（0 结尾）+ 起点 / 终点 / 两个偏移（各 4 字节）+ 子帧。
  /// 结构坏掉回 null，调用方直接丢弃这一章：合成 0ms/0ms 的假章节会按
  /// 「未知终点」霸住整份文件的 chapterIndexAt，还会被缓存进磁盘。
  WebDavChapter? _parseChap(Uint8List body) {
    final zero = body.indexOf(0);
    if (zero < 0 || zero > 64 || zero + 17 > body.length) return null;
    final bd = ByteData.sublistView(body);
    final startMs = bd.getUint32(zero + 1);
    final endMs = bd.getUint32(zero + 5);
    var title = '';
    var p = zero + 17;
    while (p + 10 <= body.length) {
      final id = String.fromCharCodes(body, p, p + 4);
      if (!_frameId.hasMatch(id)) break;
      final head = ByteData.sublistView(body, p, p + 10);
      final frameFlags = (body[p + 8] << 8) | body[p + 9];
      var size = _major == 4 ? _syncsafe(head, 4) : head.getUint32(4);
      var dataStart = p + 10;
      if (_major == 4) {
        // 与主循环同一套 v2.4 格式标志 %0h00kmnp：数据长度指示（0x01）才跳 4 字节，
        // 分组标识（0x40）跳 1 字节。旧实现把帧级反同步（0x02）当长度指示跳 4 字节，
        // 真带长度指示的标题帧会把长度字节当文本读，章题变成乱码/空串。
        if (frameFlags & 0x40 != 0) dataStart += 1; // 分组标识
        if (frameFlags & 0x01 != 0) {
          dataStart += 4; // 数据长度指示
          size -= 4;
        }
      }
      if (size < 0 || dataStart + size > body.length) break;
      if (id == 'TIT2') {
        title = _id3Text(body, dataStart, dataStart + size);
        if (title.isNotEmpty) break;
      }
      p = dataStart + size;
    }
    return WebDavChapter(title: title, startMs: startMs, endMs: endMs > startMs ? endMs : 0);
  }

  /// 文本帧正文：第一个字节是编码（0 Latin-1 / 1 UTF-16 带 BOM / 2 UTF-16BE / 3 UTF-8）。
  static String _id3Text(Uint8List body, int start, int end) {
    if (end <= start) return '';
    final encoding = body[start];
    final text = Uint8List.sublistView(body, start + 1, end);
    final value = switch (encoding) {
      1 when text.length >= 2 && text[0] == 0xFF && text[1] == 0xFE => _utf16(text, 2, littleEndian: true),
      1 when text.length >= 2 && text[0] == 0xFE && text[1] == 0xFF => _utf16(text, 2, littleEndian: false),
      1 => _utf16(text, 0, littleEndian: true),
      2 => _utf16(text, 0, littleEndian: false),
      3 => utf8.decode(text, allowMalformed: true),
      // 声明 Latin-1 的中文标签多半其实是 UTF-8：先按 UTF-8 试。
      _ => _utf8OrLatin1(text),
    };
    return _stripText(value);
  }

  static String _utf16(Uint8List bytes, int start, {required bool littleEndian}) {
    final buffer = StringBuffer();
    for (var i = start; i + 1 < bytes.length; i += 2) {
      final unit = littleEndian ? bytes[i] | (bytes[i + 1] << 8) : (bytes[i] << 8) | bytes[i + 1];
      buffer.writeCharCode(unit);
    }
    return buffer.toString();
  }

  /// APIC 帧：编码(1) MIME 类型\\0 图片类型(1) 描述\\0 图片数据。
  static EmbeddedCover? _parseApic(Uint8List body) {
    if (body.length < 4) return null;
    final encoding = body[0];
    final mimeEnd = body.indexOf(0, 1);
    if (mimeEnd < 0 || mimeEnd > 65) return null;
    var p = mimeEnd + 2; // 跳过图片类型
    if (encoding == 1 || encoding == 2) {
      while (p + 1 < body.length && !(body[p] == 0 && body[p + 1] == 0)) {
        p += 2;
      }
      p += 2;
    } else {
      final descriptionEnd = body.indexOf(0, p);
      if (descriptionEnd < 0) return null;
      p = descriptionEnd + 1;
    }
    if (p >= body.length) return null;
    final data = Uint8List.sublistView(body, p);
    final isPng = data.length > 8 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47;
    final isJpeg = data.length > 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF;
    if (!isPng && !isJpeg) return null;
    return EmbeddedCover(bytes: Uint8List.fromList(data), isPng: isPng);
  }
}

/// MPEG Layer III 的帧头里，算时长要用的那几个数。
class _MpegFrame {
  const _MpegFrame(this.sampleRate, this.bitrateKbps, this.samplesPerFrame, this.xingOffset);

  final int sampleRate;
  final int bitrateKbps;
  final int samplesPerFrame;

  /// 帧长（字节）：每帧采样数 / 8 × 码率 / 采样率，有填充位再 +1。
  int byteLength(Uint8List window, {int at = 0}) =>
      samplesPerFrame ~/ 8 * bitrateKbps * 1000 ~/ sampleRate + ((window[at + 2] >> 1) & 1);

  /// Xing / Info 标记相对帧头的位置：帧头(4) [+ CRC(2)] + 边信息。
  final int xingOffset;

  /// 只认 Layer III（MP3）；别的层、保留值返回 null。
  static _MpegFrame? parse(Uint8List h) {
    if (h.length < 4 || h[0] != 0xFF || (h[1] & 0xE0) != 0xE0) return null;
    final versionBits = (h[1] >> 3) & 0x03;
    if (versionBits == 1 || (h[1] >> 1) & 0x03 != 1) return null;
    final isV1 = versionBits == 3;
    final bitrateIndex = (h[2] >> 4) & 0x0F;
    final rateIndex = (h[2] >> 2) & 0x03;
    if (bitrateIndex == 0 || bitrateIndex == 15 || rateIndex == 3) return null;
    const rates = [44100, 48000, 32000, 22050, 24000, 16000, 11025, 12000, 8000];
    const v1Bitrates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320];
    const v2Bitrates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    final mono = (h[3] >> 6) == 3;
    return _MpegFrame(
      rates[(isV1 ? 0 : versionBits == 2 ? 3 : 6) + rateIndex],
      (isV1 ? v1Bitrates : v2Bitrates)[bitrateIndex],
      isV1 ? 1152 : 576,
      4 + ((h[1] & 1) == 0 ? 2 : 0) + (isV1 ? (mono ? 17 : 32) : mono ? 9 : 17),
    );
  }
}
