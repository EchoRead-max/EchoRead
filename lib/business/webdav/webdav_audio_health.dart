import 'dart:math' as math;
import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';

/// 音频文件「看着不对劲」的几种情况。
enum WebDavAudioHealthVerdict {
  /// 0 字节：服务器上是空文件。
  empty,

  /// 开头不是音频：多半是下错了东西（HTML 报错页、截断的文件）改了个音频名。
  notAudio,

  /// 读不出来：Range 请求失败（网关挂载闪断、链接失效、网络问题）。
  unreadable,

  /// 中段读不出来：开头是好的，抽查文件中段时断掉——多半是没传完的文件。
  midBroken,
}

/// 一个有问题的文件。
class WebDavAudioIssue {
  const WebDavAudioIssue(this.entry, this.verdict);

  final WebDavEntry entry;
  final WebDavAudioHealthVerdict verdict;

  String get hrefPath => entry.hrefPath;
  String get name => entry.name;

  /// 原因的一句话（i18n key）。
  String get reasonKey => switch (verdict) {
        WebDavAudioHealthVerdict.empty => 'webdav.health_empty',
        WebDavAudioHealthVerdict.notAudio => 'webdav.health_not_audio',
        WebDavAudioHealthVerdict.unreadable => 'webdav.health_unreadable',
        WebDavAudioHealthVerdict.midBroken => 'webdav.health_mid_broken',
      };
}

/// 一轮体检的结果。
class WebDavAudioHealthReport {
  const WebDavAudioHealthReport({
    required this.issues,
    required this.checked,
    required this.truncated,
    this.serverIgnoredRange = false,
  });

  final List<WebDavAudioIssue> issues;
  final int checked;

  /// 文件比 [WebDavAudioHealth.scan] 的一次上限还多时为 true：这次只查了前几个。
  final bool truncated;

  /// 深查时有请求没按断点返回（服务器/代理不理 Range）：结果仅供参考。
  final bool serverIgnoredRange;

  bool get isEmpty => issues.isEmpty;
}

/// 音频损坏检测：从清单上免费能看出来的（0 字节），和读每个文件开头几百字节
/// 才看得出来的（开头不是音频、读不了）。
///
/// 只看开头，不解析整本书——一个文件最多读 16 KB，几十集的书一轮也就几 MB。
/// FLAC / WAV 这类章节解析器不认识的格式，按各自的文件头认；iOS 播不了的
/// 格式（ogg 等）根本进不了播放列表，这里用不着管。
class WebDavAudioHealth {
  WebDavAudioHealth._();

  /// 一次最多查几个文件。
  static const int maxFilesPerScan = 100;

  /// 每个文件读多少开头。
  static const int headBytes = 16 * 1024;

  /// 清单上直接能看出来的问题：0 字节。不用联网。
  static List<WebDavAudioIssue> zeroByteOf(List<WebDavEntry> files) => [
        for (final file in files)
          if (!file.isCollection && (file.contentLength ?? 1) == 0) WebDavAudioIssue(file, WebDavAudioHealthVerdict.empty),
      ];

  /// 从文件开头认出「这不是音频」。认不出问题返回 null（格式不认识的不下结论）。
  static WebDavAudioHealthVerdict? verdictOf(Uint8List head, String fileName) {
    final ext = extensionOf(fileName);
    switch (ext) {
      case 'mp3':
      case 'm4a':
      case 'm4b':
      case 'aac':
        // 有 ID3 标签、MP4 封装、裸 MPEG 帧（MP3 / ADTS）都算对。
        if (_startsWith(head, const [0x49, 0x44, 0x33])) return null; // ID3
        if (sniffContainer(head) != AudioContainer.other) return null;
        return WebDavAudioHealthVerdict.notAudio;
      case 'flac':
        return _startsWith(head, const [0x66, 0x4C, 0x61, 0x43]) // fLaC
            ? null
            : WebDavAudioHealthVerdict.notAudio;
      case 'wav':
        return _startsWith(head, const [0x52, 0x49, 0x46, 0x46]) && _hasAscii(head, 8, 'WAVE') // RIFF....WAVE
            ? null
            : WebDavAudioHealthVerdict.notAudio;
      default:
        // ogg / wma / ape 这类不认识的，不下结论。
        return null;
    }
  }

  /// 查一个文件。0 字节的直接给结论（不发请求）；其它的读开头比对。
  ///
  /// 没问题返回 null。[readForTesting] 换掉真实的 Range 读取（测试用）。
  static Future<WebDavAudioIssue?> probe(
    WebDavApi api,
    WebDavEntry entry, {
    Future<Uint8List> Function(int offset, int count)? readForTesting,
  }) async {
    if (!entry.isCollection && (entry.contentLength ?? 1) == 0) {
      return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.empty);
    }
    final Uint8List head;
    try {
      if (readForTesting != null) {
        head = await readForTesting(0, headBytes);
      } else {
        final reader = WebDavAudioByteReader(api, entry.hrefPath, length: entry.contentLength ?? 0);
        head = await reader.read(0, headBytes);
      }
    } catch (_) {
      return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.unreadable);
    }
    // 一个字节都没读到：不管扩展名认不认识，这份文件都读不出内容，按空文件报，
    // 不能因为「格式不认识」就放过去（服务器对 Range 回了空正文也会走到这）。
    if (head.isEmpty) return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.empty);
    final verdict = verdictOf(head, entry.name);
    if (verdict == null) return null;
    return WebDavAudioIssue(entry, verdict);
  }

  /// 中段抽查点：超过 1MB 的文件在 25% / 50% / 75% 各读一小段。
  static const List<double> midProbeRatios = [0.25, 0.5, 0.75];
  static const int midProbeBytes = 4 * 1024;

  /// 抽查文件中段：开头是好的、中段断掉 = 没传完的文件。
  /// [onIgnoredRange]：有请求没按断点返回（服务器不理 Range）时回调。
  static Future<WebDavAudioIssue?> probeMid(
    WebDavApi api,
    WebDavEntry entry, {
    Future<Uint8List> Function(int offset, int count)? readForTesting,
    void Function()? onIgnoredRange,
  }) async {
    final total = entry.contentLength ?? 0;
    if (total <= 1024 * 1024) return null;
    for (final ratio in midProbeRatios) {
      final offset = (total * ratio).floor();
      final Uint8List chunk;
      try {
        if (readForTesting != null) {
          chunk = await readForTesting(offset, midProbeBytes);
        } else {
          final reader = WebDavAudioByteReader(api, entry.hrefPath, length: total);
          chunk = await reader.read(offset, midProbeBytes);
        }
      } catch (e) {
        // Range 被无视（回 200 整文件）：读到的不是那个位置的内容，结果不可信。
        if ('$e'.contains('range status 200')) onIgnoredRange?.call();
        return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.midBroken);
      }
      // 请求了多少字节（文件末尾按剩余长度算）就应该收到多少：短读 = 断流。
      final expected = math.min(midProbeBytes, total - offset);
      if (chunk.length < expected) return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.midBroken);
      // 中段混进了 HTML 报错页/文本：多半是代理把错误页垫进来了。
      if (chunk.first == 0x3C) return WebDavAudioIssue(entry, WebDavAudioHealthVerdict.midBroken);
    }
    return null;
  }

  /// 顺序查一遍 [files]（播放顺序）。逐个发请求，不并发打服务器；
  /// 每 [onProgress] 一个回调（查完的个数、总数）。
  /// [deep] 为 true 时，头部没问题的文件再抽查中段（多花一点流量换「没传完」
  /// 的检出率）。
  static Future<WebDavAudioHealthReport> scan(
    WebDavApi api,
    List<WebDavEntry> files, {
    void Function(int done, int total)? onProgress,
    Future<Uint8List> Function(int offset, int count)? readForTesting,
    bool deep = false,
  }) async {
    final issues = <WebDavAudioIssue>[];
    var ignoredRange = false;
    final total = files.length;
    var done = 0;
    for (final file in files) {
      if (done >= maxFilesPerScan) break;
      var issue = await probe(api, file, readForTesting: readForTesting);
      if (issue == null && deep) {
        issue = await probeMid(
          api,
          file,
          readForTesting: readForTesting,
          onIgnoredRange: () => ignoredRange = true,
        );
      }
      if (issue != null) issues.add(issue);
      done++;
      onProgress?.call(done, total);
    }
    return WebDavAudioHealthReport(
      issues: issues,
      checked: done,
      truncated: done < total,
      serverIgnoredRange: ignoredRange,
    );
  }

  static bool _startsWith(Uint8List bytes, List<int> magic) {
    if (bytes.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) return false;
    }
    return true;
  }

  static bool _hasAscii(Uint8List bytes, int offset, String text) {
    if (bytes.length < offset + text.length) return false;
    for (var i = 0; i < text.length; i++) {
      if (bytes[offset + i] != text.codeUnitAt(i)) return false;
    }
    return true;
  }
}
