import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_store.dart';

/// 一条字幕（毫秒精度，左闭右开区间 `[startMs, endMs)`）。
class SubtitleCue {
  const SubtitleCue({
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  final int startMs;
  final int endMs;
  final String text;

  @override
  String toString() => 'SubtitleCue($startMs-$endMs: $text)';
}

/// 纯 Dart LRC / SRT 解析与当前行定位，不依赖 Flutter / 播放器，可直接单测。
class SubtitleParser {
  SubtitleParser._();

  static final RegExp _lrcTag = RegExp(
    r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]',
  );
  static final RegExp _lrcOffsetTag = RegExp(
    r'^\[offset\s*:\s*([+-]?\d+)\]$',
    caseSensitive: false,
  );
  static final RegExp _enhancedWordTag = RegExp(
    r'<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>',
  );
  static final RegExp _srtTiming = RegExp(
    r'(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})\s*-->\s*(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{1,3})',
  );
  static final RegExp _srtStyleTag = RegExp(
    r'</?(?:i|b|u|s|font(?:\s+[^>]*)?)>',
    caseSensitive: false,
  );
  static final RegExp _assOverrideTag = RegExp(r'\{\\[^}]*\}');

  /// 自动按内容识别格式：含 `-->` 走 SRT，否则走 LRC。
  static List<SubtitleCue> parse(String raw) {
    final clean = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    if (clean.contains('-->')) return parseSrt(clean);
    return parseLrc(clean);
  }

  static int _fractionMs(String? frac) {
    if (frac == null || frac.isEmpty) return 0;
    if (frac.length == 1) return int.parse(frac) * 100;
    if (frac.length == 2) return int.parse(frac) * 10;
    return int.parse(frac.substring(0, 3));
  }

  /// LRC 解析：支持一行多个时间标签、冒号/点小数分隔、`[offset:±ms]` 全局偏移、
  /// 增强型 `<mm:ss.xx>` 词标签剥离；按时间排序、同毫秒歌词合并为多行，段尾默认 8 秒。
  static List<SubtitleCue> parseLrc(String raw, {int tailMs = 8000}) {
    final source = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    var globalOffset = 0;
    final tagged = <({int startMs, int seq, String text})>[];
    var seq = 0;
    for (final line in source.split('\n')) {
      final trimmed = line.trim();
      final offMatch = _lrcOffsetTag.firstMatch(trimmed);
      if (offMatch != null) {
        globalOffset = int.tryParse(offMatch.group(1)!) ?? 0;
        continue;
      }
      final matches = _lrcTag.allMatches(trimmed).toList();
      if (matches.isEmpty) continue;
      // 去掉时间标签与增强词级标签，只留纯歌词文本。
      var text = trimmed
          .replaceAll(_lrcTag, '')
          .replaceAll(_enhancedWordTag, '')
          .trim();
      if (text.isEmpty) continue;
      for (final m in matches) {
        final minutes = int.parse(m.group(1)!);
        final seconds = int.parse(m.group(2)!);
        final start =
            minutes * 60000 +
            seconds * 1000 +
            _fractionMs(m.group(3)) +
            globalOffset;
        tagged.add((startMs: start < 0 ? 0 : start, seq: seq++, text: text));
      }
    }
    tagged.sort((a, b) {
      final byStart = a.startMs.compareTo(b.startMs);
      return byStart != 0 ? byStart : a.seq.compareTo(b.seq);
    });

    final merged = <({int startMs, String text})>[];
    for (final item in tagged) {
      if (merged.isNotEmpty && merged.last.startMs == item.startMs) {
        merged[merged.length - 1] = (
          startMs: item.startMs,
          text: '${merged.last.text}\n${item.text}',
        );
      } else {
        merged.add((startMs: item.startMs, text: item.text));
      }
    }
    final cues = <SubtitleCue>[];
    for (var i = 0; i < merged.length; i++) {
      final start = merged[i].startMs;
      final end = i + 1 < merged.length && merged[i + 1].startMs > start
          ? merged[i + 1].startMs
          : start + tailMs;
      cues.add(SubtitleCue(startMs: start, endMs: end, text: merged[i].text));
    }
    return cues;
  }

  static int _srtMs(String? h, String? m, String? s, String? frac) {
    final hours = h == null || h.isEmpty ? 0 : int.parse(h);
    final minutes = m == null || m.isEmpty ? 0 : int.parse(m);
    final seconds = s == null || s.isEmpty ? 0 : int.parse(s);
    return hours * 3600000 +
        minutes * 60000 +
        seconds * 1000 +
        _fractionMs(frac);
  }

  /// SRT 解析：兼容 CRLF/BOM、可选序号行、逗号或点毫秒、省略小时、时间行后坐标参数、
  /// 多行文本与常见样式标签；丢弃非法或空文本块并按开始时间稳定排序。
  static List<SubtitleCue> parseSrt(String raw) {
    final source = (raw.startsWith('\uFEFF') ? raw.substring(1) : raw)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final blocks = source.split(RegExp(r'\n[ \t]*\n'));
    final indexed = <({int startMs, int endMs, int seq, String text})>[];
    var seq = 0;
    for (final block in blocks) {
      final lines = block.split('\n');
      final timingLineIdx = lines.indexWhere((line) => line.contains('-->'));
      if (timingLineIdx < 0) continue;
      final m = _srtTiming.firstMatch(lines[timingLineIdx]);
      if (m == null) continue;
      final start = _srtMs(m.group(1), m.group(2), m.group(3), m.group(4));
      final end = _srtMs(m.group(5), m.group(6), m.group(7), m.group(8));
      if (end <= start) continue;
      final textLines = [
        for (var i = timingLineIdx + 1; i < lines.length; i++)
          lines[i]
              .replaceAll(_srtStyleTag, '')
              .replaceAll(_assOverrideTag, '')
              .trim(),
      ].where((line) => line.isNotEmpty).toList();
      if (textLines.isEmpty) continue;
      indexed.add((
        startMs: start,
        endMs: end,
        seq: seq++,
        text: textLines.join('\n'),
      ));
    }
    indexed.sort((a, b) {
      final byStart = a.startMs.compareTo(b.startMs);
      return byStart != 0 ? byStart : a.seq.compareTo(b.seq);
    });
    return [
      for (final item in indexed)
        SubtitleCue(startMs: item.startMs, endMs: item.endMs, text: item.text),
    ];
  }

  /// 二分找「当前播放位置落在哪条字幕」；不在任何一条时间范围内返回 -1。
  /// [offsetMs] 为用户手动微调的偏移（字幕偏慢需正偏移 / 偏快负偏移，内部按 `positionMs - offsetMs` 对齐）。
  static int indexAt(
    List<SubtitleCue> cues,
    int positionMs, {
    int offsetMs = 0,
  }) {
    if (cues.isEmpty) return -1;
    final t = positionMs - offsetMs;
    var lo = 0;
    var hi = cues.length - 1;
    var found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (cues[mid].startMs <= t) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    if (found < 0) return -1;
    // 重叠字幕往后最多回看 20 条兜底；普通无重叠情况第一轮即命中。
    final floor = found - 20 < 0 ? 0 : found - 20;
    for (var i = found; i >= floor; i--) {
      if (t >= cues[i].startMs && t < cues[i].endMs) return i;
    }
    return -1;
  }
}

/// 从本地缓存目录或 WebDAV 书目录拉取同名 `.lrc` / `.srt` 侧车字幕。
class SubtitleLoader {
  SubtitleLoader._();

  static const int maxSubtitleBytes = 4 * 1024 * 1024;
  static const Duration _negativeCacheTtl = Duration(seconds: 60);

  /// 解析结果与负缓存的条目上限：超了整表清空（听书的访问是局部的，做 LRU
  /// 收益不大）。避免长时间听书后内存里堆着上千集的字幕解析结果。
  static const int maxCachedSubtitles = 60;

  /// 写入解析结果缓存：条目过多时整表清空（换书/换集的访问是局部的）。
  static void _putCache(String key, List<SubtitleCue> cues) {
    if (_cache.length >= maxCachedSubtitles) {
      _cache.clear();
      _missAtMs.clear();
    }
    _cache[key] = cues;
  }

  /// 本地侧车读取注入口（测试替换，避免依赖缓存目录路径）：返回文件正文或 null。
  static Future<String?> Function(
    String bookPath,
    String scopeKey,
    String relPath,
    String ext,
  )?
  localReaderOverride;

  /// 远端侧车拉取注入口（测试替换）：返回文本或 null。
  static Future<String?> Function(
    String scopeKey,
    String bookPath,
    String relPath,
    String ext,
  )?
  remoteLoaderOverride;

  static final Map<String, List<SubtitleCue>> _cache =
      <String, List<SubtitleCue>>{};
  static final Map<String, int> _missAtMs = <String, int>{};

  static void resetForTesting() {
    _cache.clear();
    _missAtMs.clear();
    localReaderOverride = null;
    remoteLoaderOverride = null;
  }

  /// 把文件名最后一个扩展名替换为 [ext]（如 `.lrc`）；没有扩展名则直接追加。
  static String sidecarPath(String filePath, String ext) {
    final slash = filePath.lastIndexOf(RegExp(r'[/\\]'));
    final dot = filePath.lastIndexOf('.');
    final base = dot > slash ? filePath.substring(0, dot) : filePath;
    return '$base$ext';
  }

  /// WebDAV 远端同名侧车路径：bookPath 与相对路径规范化拼接，防双斜杠。
  static String remoteSidecarHref(String bookPath, String relPath, String ext) {
    final baseBook = bookPath.endsWith('/')
        ? bookPath.substring(0, bookPath.length - 1)
        : bookPath;
    final cleanRel = relPath.startsWith('/') ? relPath.substring(1) : relPath;
    return '$baseBook/${sidecarPath(cleanRel, ext)}';
  }

  static bool isApplicable(MediaItem? item) {
    final extras = item?.extras;
    if (extras == null) return false;
    final bookPath = extras['webdavBookPath'];
    final filePath = (extras['webdavFilePath'] as String?)?.isNotEmpty == true
        ? extras['webdavFilePath'] as String
        : (extras['webdavFileName'] as String? ?? '');
    return bookPath is String && bookPath.isNotEmpty && filePath.isNotEmpty;
  }

  /// 读取该 MediaItem 对应的字幕：本地 `.lrc` → 本地 `.srt` → 远端 `.lrc` → 远端 `.srt`。
  /// 结果按 `(书库, 书, 集)` 缓存；找不到的结果缓存 60 秒（用户刚上传字幕一分钟内重试可见）。
  static Future<List<SubtitleCue>> loadForMediaItem(
    MediaItem? item, {
    bool forceRefresh = false,
  }) async {
    if (!isApplicable(item)) return const [];
    final extras = item!.extras!;
    final bookPath = extras['webdavBookPath'] as String;
    final scopeKey = (extras['webdavScopeKey'] as String?)?.isNotEmpty == true
        ? extras['webdavScopeKey'] as String
        : WebDavStore.currentScopeKey;
    final relPath = (extras['webdavFilePath'] as String?)?.isNotEmpty == true
        ? extras['webdavFilePath'] as String
        : extras['webdavFileName'] as String;
    final key = '$scopeKey|$bookPath|$relPath';
    if (!forceRefresh) {
      final hit = _cache[key];
      if (hit != null) return hit;
      final missAt = _missAtMs[key];
      if (missAt != null &&
          DateTime.now().millisecondsSinceEpoch - missAt <
              _negativeCacheTtl.inMilliseconds) {
        return const [];
      }
    } else {
      _cache.remove(key);
      _missAtMs.remove(key);
    }

    for (final ext in const ['.lrc', '.srt']) {
      final raw = await _readLocal(bookPath, scopeKey, relPath, ext);
      final cues = raw != null
          ? SubtitleParser.parse(raw)
          : const <SubtitleCue>[];
      if (cues.isNotEmpty) {
        _putCache(key, cues);
        return cues;
      }
    }
    for (final ext in const ['.lrc', '.srt']) {
      final raw = await _readRemote(scopeKey, bookPath, relPath, ext);
      final cues = raw != null
          ? SubtitleParser.parse(raw)
          : const <SubtitleCue>[];
      if (cues.isNotEmpty) {
        _putCache(key, cues);
        return cues;
      }
    }
    if (_missAtMs.length > maxCachedSubtitles) _missAtMs.clear();
    _missAtMs[key] = DateTime.now().millisecondsSinceEpoch;
    return const [];
  }

  static Future<String?> _readLocal(
    String bookPath,
    String scopeKey,
    String relPath,
    String ext,
  ) async {
    final override = localReaderOverride;
    if (override != null) return override(bookPath, scopeKey, relPath, ext);
    try {
      final dir = await WebDavCacheManager.existingBookDir(
        bookPath,
        scopeKey: scopeKey,
      );
      if (dir == null) return null;
      final audioPath = WebDavCacheManager.localFilePath(dir, relPath);
      final file = File(sidecarPath(audioPath, ext));
      if (!await file.exists()) return null;
      if (await file.length() > maxSubtitleBytes) return null;
      return utf8.decode(await file.readAsBytes(), allowMalformed: true);
    } catch (e) {
      LogUtils.loge('SUBTITLE', 'local sidecar read failed: $e');
      return null;
    }
  }

  static Future<String?> _readRemote(
    String scopeKey,
    String bookPath,
    String relPath,
    String ext,
  ) async {
    final override = remoteLoaderOverride;
    if (override != null) return override(scopeKey, bookPath, relPath, ext);
    // 只拉当前书库（scope 一致）的同服务器字幕：避免切服务器后把当前凭据发给另一台书库路径。
    final config = WebDavStore.loadConfig();
    if (config == null || WebDavApi.scopeKeyOf(config) != scopeKey) return null;
    final href = remoteSidecarHref(bookPath, relPath, ext);
    final api = WebDavApi(config);
    httpStreamFor() => api.getWithRedirects(href).timeout(WebDavApi.timeout);
    try {
      final response = await httpStreamFor();
      final ct = (response.headers['content-type'] ?? '').toLowerCase();
      if (response.statusCode != 200 ||
          ct.contains('text/html') ||
          ct.contains('application/xhtml')) {
        WebDavApi.closeBody(response);
        return null;
      }
      try {
        final bytes = <int>[];
        await for (final chunk in response.stream.timeout(WebDavApi.timeout)) {
          bytes.addAll(chunk);
          if (bytes.length > maxSubtitleBytes) return null;
        }
        return utf8.decode(bytes, allowMalformed: true);
      } finally {
        WebDavApi.closeBody(response);
      }
    } catch (e) {
      LogUtils.loge('SUBTITLE', 'remote sidecar fetch failed: $e');
      return null;
    }
  }
}
