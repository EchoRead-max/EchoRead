import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_cover_sync.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/foundation.dart';

/// 一个音频文件里读到的东西：章节目录，和（要了才给的）内嵌封面。
class WebDavEmbeddedFile {
  const WebDavEmbeddedFile({required this.chapters, this.cover});

  final List<WebDavChapter> chapters;
  final EmbeddedCover? cover;
}

/// 音频文件的内嵌章节目录和内嵌封面：读取 + 缓存。
///
/// 读章节要碰音频文件本身（文件头、目录区、几段章节文本）：远端的书每个文件
/// 2~6 次 Range 请求，加起来几十 KB，一本几百 MB 的 M4B 不会为了章节目录被
/// 整个下载下来。本地已经缓存了整份文件的直接读本地，离线也行。
///
/// 结果按「文件 + 版本」落在本地，文件被换过（强 ETag / 修改时间变了）才重读；
/// 「这个文件没有章节」也记下来，不为同一个文件白读第二次。读不了（离线、
/// 服务器不理 Range、结构坏了）不缓存，下次再试。
class WebDavChapters {
  WebDavChapters._();

  static const String _dirName = 'webdav_chapters';

  /// 每个书库最多留这么多文件的目录，超了按最后写入时间淘汰旧的。
  static const int _maxFilesPerScope = 400;

  /// 内嵌封面在封面缓存里的地址前缀。它不是 WebDAV 上的路径，只为认出
  /// 「这本书的封面是从音频标签里取的」——这种地址不能拿去服务器上下载。
  static const String embeddedCoverPrefix = 'embedded:';

  /// 测试用：章节缓存的根目录（不传就放在应用缓存目录下）。
  @visibleForTesting
  static String? dirOverride;

  /// 测试用：换掉「按字节读文件」的实现（不碰磁盘和网络）。
  @visibleForTesting
  static AudioByteReader Function(WebDavConfig config, WebDavEntry entry)? readerOverrideForTesting;

  /// 测试用：清掉本次运行的内存状态。
  @visibleForTesting
  static void resetForTesting() {
    _memory.clear();
    _inflight.clear();
  }

  /// 清空全部章节目录缓存（「清空全部缓存」时跟音频一起清）。
  static Future<void> clearAll() async {
    _memory.clear();
    _inflight.clear();
    try {
      final root = dirOverride ?? (await WebDavCacheManager.cacheRoot()).parent.path;
      final dir = Directory('$root${Platform.pathSeparator}$_dirName');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'clear embedded chapters failed: $e');
    }
  }

  /// 本次运行读过的：`scope|href` → 结果。
  static final Map<String, _Cached> _memory = {};

  /// 正在读的文件：详情页、睡眠定时同时来，只读一次。
  static final Map<String, Future<WebDavEmbeddedFile?>> _inflight = {};

  /// 读文件一个一个来：多文件的书别同时对服务器发起一堆 Range 请求。
  static Future<void> _gate = Future<void>.value();

  /// 已缓存的章节目录（同步，不打网络）。null = 这个文件还没读过；
  /// 空表 = 读过，文件里没有章节。睡眠定时这类不能等网络的地方用它。
  static List<WebDavChapter>? cached({required String scopeKey, required String hrefPath}) =>
      _memory['$scopeKey|$hrefPath']?.chapters;

  /// 文件的版本标识：强 ETag > 最后修改时间 > 大小。和缓存清单认「本地那份
  /// 还是服务器上那份」是同一套规矩。
  static String validatorOf(WebDavEntry entry) {
    final etag = entry.etag.trim();
    if (etag.isNotEmpty && !etag.startsWith('W/')) return etag;
    final modified = entry.lastModified.trim();
    if (modified.isNotEmpty) return modified;
    return entry.contentLength == null ? '' : '${entry.contentLength}';
  }

  /// If-Range 只认强 ETag 和 HTTP 日期。
  static String? _ifRangeOf(WebDavEntry entry) {
    final etag = entry.etag.trim();
    if (etag.isNotEmpty && !etag.startsWith('W/')) return etag;
    final modified = entry.lastModified.trim();
    return modified.isEmpty ? null : modified;
  }

  /// 内嵌封面在封面缓存里的地址。
  static String embeddedCoverHref(String scopeKey, String audioHref) =>
      '$embeddedCoverPrefix$scopeKey/${WebDavApi.djb2Hex(audioHref)}';

  static String _fileName(String hrefPath) => '${WebDavApi.djb2Hex(hrefPath)}.json';

  // ---------------------------------------------------------------- 读

  /// 读一个文件的内嵌章节。
  ///
  /// 返回 null = 读不了（离线又没缓存、服务器不理 Range、文件结构坏了），这种
  /// 不缓存，下次再试。空表 = 文件里没有章节。[withCover] 时顺带把内嵌封面
  /// 读出来（MP3 要多读一段封面帧，M4B 的封面本来就在目录区里）。
  static Future<WebDavEmbeddedFile?> loadFile({
    required WebDavConfig config,
    required String bookPath,
    required WebDavEntry entry,
    bool allowNetwork = true,
    bool withCover = false,
  }) {
    final scopeKey = WebDavApi(config).scopeKey;
    final key = '$scopeKey|${entry.hrefPath}';
    final validator = validatorOf(entry);
    final hit = _memory[key];
    if (hit != null && hit.validator == validator && (!withCover || hit.coverState == 0)) {
      return Future.value(WebDavEmbeddedFile(chapters: hit.chapters));
    }
    // 在途合并只在「要的东西一样」时成立：不取封面的读取在飞时，取封面的请求
    // 搭同一个 Future 会拿到没有封面的结果、误判成「没有内嵌封面」；不允许联网
    // 的读取同理，不能替允许联网的请求下「读不了」的结论。版本也一样：文件刚被
    // 服务器换过时，新旧两个版本的读取不能共用同一个 Future。
    final flightKey = '$key|$validator|$withCover|$allowNetwork';
    return _inflight[flightKey] ??= _serialized(() async {
      try {
        return await _load(config, scopeKey, bookPath, entry, validator, allowNetwork, withCover);
      } finally {
        // 读完就摘：后面再来的要么命中内存，要么（上次读不了的那种）重新读。
        _inflight.remove(flightKey);
      }
    });
  }

  static Future<WebDavEmbeddedFile?> _load(
    WebDavConfig config,
    String scopeKey,
    String bookPath,
    WebDavEntry entry,
    String validator,
    bool allowNetwork,
    bool withCover,
  ) async {
    final key = '$scopeKey|${entry.hrefPath}';
    var hit = _memory[key];
    hit ??= await _readDisk(scopeKey, entry, validator);
    if (hit != null && hit.validator != validator) hit = null; // 防御：版本对不上的不用
    if (hit != null) {
      _memory[key] = hit;
      if (!withCover) return WebDavEmbeddedFile(chapters: hit.chapters);
      if (hit.coverState == 0) return WebDavEmbeddedFile(chapters: hit.chapters);
      if (hit.coverState > 0) {
        final stored = await _readCover(scopeKey, entry);
        if (stored != null) return WebDavEmbeddedFile(chapters: hit.chapters, cover: stored);
        // 存的封面被清掉了：重读一遍文件。
      }
      // 封面没看过（上次只读了章节）：接着往下读，顺带看封面。
    }

    final AudioByteReader? reader;
    try {
      reader = await _readerFor(config, bookPath, entry, allowNetwork);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'embedded chapters ${entry.name}: cannot read: $e');
      return null;
    }
    if (reader == null) return hit == null ? null : WebDavEmbeddedFile(chapters: hit.chapters);
    try {
      final parsed = await AudioEmbeddedReader(reader).read(withCover: withCover);
      final cover = parsed.cover;
      final coverState = !parsed.coverChecked ? -1 : (cover != null ? 1 : 0);
      // 网关把 206 截断了：这次读到的是残表，不能当有效章节写进缓存——同一次
      // 请求下次就能读全，缓存了反而永远错下去。照常返回（有啥给啥），只是不存。
      if (!reader.sawShortRead) {
        final cached = _Cached(List<WebDavChapter>.unmodifiable(parsed.chapters), coverState, validator);
        _memory[key] = cached;
        await _writeDisk(scopeKey, entry, validator, cached, cover);
      }
      // 没要封面就不给（M4B 读目录区时封面顺手就有了，存下来备着）。
      return WebDavEmbeddedFile(chapters: parsed.chapters, cover: withCover ? cover : null);
    } catch (e) {
      // 读到一半文件被换了、服务器回了整份文件、结构坏了：不缓存，下次再试。
      LogUtils.loge('WEBDAV', 'embedded chapters ${entry.name} failed: $e');
      return hit == null ? null : WebDavEmbeddedFile(chapters: hit.chapters);
    } finally {
      await reader.close();
    }
  }

  /// 读文件的方式：本地有整份缓存就读本地（离线也行），否则按字节区间向服务器要。
  static Future<AudioByteReader?> _readerFor(
    WebDavConfig config,
    String bookPath,
    WebDavEntry entry,
    bool allowNetwork,
  ) async {
    final scopeKey = WebDavApi(config).scopeKey;
    final relPath = entry.relPathUnder(bookPath);
    final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
    if (dir != null) {
      final cached = await WebDavCacheManager.cachedFilesIn(dir);
      final size = cached[relPath];
      if (size != null && (entry.contentLength == null || entry.contentLength == size)) {
        // 服务器原地换过内容（ETag / 修改时间对不上）的本地文件不能当它读。
        final stale = await WebDavCacheManager.stalePathsFor(bookPath, [entry], scopeKey: scopeKey);
        if (!stale.contains(relPath)) {
          final file = File(WebDavCacheManager.localFilePath(dir, relPath));
          if (await file.exists()) return LocalAudioByteReader(file);
        }
      }
    }
    if (!allowNetwork || WebDavNetwork.isOffline) return null;
    final override = readerOverrideForTesting;
    if (override != null) return override(config, entry);
    return WebDavAudioByteReader(
      WebDavApi(config),
      entry.hrefPath,
      validator: _ifRangeOf(entry),
      length: entry.contentLength ?? 0,
    );
  }

  /// 只有路径、没有目录条目时用（睡眠定时）：从目录缓存里找出这个文件的条目，
  /// 要它的 ETag / 大小；找不到就按路径现拼一个（没有版本信息）。
  static WebDavEntry entryOf(WebDavConfig config, String bookPath, String relPath) {
    final api = WebDavApi(config);
    final listed = WebDavDirCache.get(api, bookPath);
    for (final candidate in listed ?? const <WebDavEntry>[]) {
      if (!candidate.isCollection && candidate.relPathUnder(bookPath) == relPath) return candidate;
    }
    return WebDavEntry.under(bookPath, relPath);
  }

  /// 把读到的内嵌封面登记成这本书的封面：存进封面缓存、记到书的封面地址上。
  /// 书目录里没有封面图时才该这么做；目录里以后有了图，详情页会把地址改回去。
  static Future<File?> registerEmbeddedCover({
    required WebDavConfig config,
    required String bookPath,
    required WebDavEntry entry,
    required EmbeddedCover cover,
  }) async {
    final scopeKey = WebDavApi(config).scopeKey;
    final href = embeddedCoverHref(scopeKey, entry.hrefPath);
    final file = await WebDavCacheManager.saveCoverBytes(href, cover.bytes, scopeKey: scopeKey);
    if (file != null) {
      WebDavStore.saveCoverHref(bookPath, href, scopeKey: scopeKey);
      // 顺手上传一份到书目录：默认只在目录里没有封面时写 cover.jpg。
      unawaited(WebDavCoverSync.syncBytes(config: config, bookPath: bookPath, bytes: cover.bytes));
    }
    return file;
  }

  /// 同上，但封面还没读：先把文件的内嵌封面读出来（缓存里有就不碰文件）。
  static Future<File?> adoptEmbeddedCover({
    required WebDavConfig config,
    required String bookPath,
    required WebDavEntry entry,
  }) async {
    final result = await loadFile(config: config, bookPath: bookPath, entry: entry, withCover: true);
    final cover = result?.cover;
    if (cover == null) return null;
    return registerEmbeddedCover(config: config, bookPath: bookPath, entry: entry, cover: cover);
  }

  /// 排队执行：一次只读一个文件；调用方各拿各的 Future。
  static Future<T> _serialized<T>(Future<T> Function() task) {
    final completer = Completer<T>();
    _gate = _gate
        .then((_) async {
          try {
            completer.complete(await task());
          } catch (e, stack) {
            completer.completeError(e, stack);
          }
        })
        .catchError((Object _) {});
    return completer.future;
  }

  // ---------------------------------------------------------------- 缓存

  static Future<Directory?> _dir(String scopeKey) async {
    try {
      final root = dirOverride ?? (await WebDavCacheManager.cacheRoot()).parent.path;
      return Directory('$root${Platform.pathSeparator}$_dirName${Platform.pathSeparator}$scopeKey');
    } catch (e) {
      // 应用缓存目录都拿不到（测试环境没 mock path_provider）：只用内存缓存。
      return null;
    }
  }

  static Future<File?> _cacheFile(String scopeKey, String hrefPath) async {
    final dir = await _dir(scopeKey);
    return dir == null ? null : File('${dir.path}${Platform.pathSeparator}${_fileName(hrefPath)}');
  }

  static Future<_Cached?> _readDisk(String scopeKey, WebDavEntry entry, String validator) async {
    final file = await _cacheFile(scopeKey, entry.hrefPath);
    if (file == null) return null;
    try {
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString());
      if (json is! Map || json['v'] != validator) return null;
      final raw = json['c'];
      return _Cached(
        List<WebDavChapter>.unmodifiable([
          for (final item in raw is List ? raw : const []) WebDavChapter.fromJson(item),
        ]),
        switch (json['cover']) {
          -1 => -1,
          1 => 1,
          _ => 0,
        },
        validator,
      );
    } catch (e) {
      return null;
    }
  }

  static Future<void> _writeDisk(
    String scopeKey,
    WebDavEntry entry,
    String validator,
    _Cached cached,
    EmbeddedCover? cover,
  ) async {
    final file = await _cacheFile(scopeKey, entry.hrefPath);
    if (file == null) return;
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'v': validator,
          'c': [for (final chapter in cached.chapters) chapter.toJson()],
          'cover': cached.coverState,
        }),
        flush: true,
      );
      if (cover != null) {
        await File('${file.path.substring(0, file.path.length - 5)}.img').writeAsBytes(cover.bytes, flush: true);
      }
      await _prune(file.parent);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'embedded chapters cache write failed: $e');
    }
  }

  static Future<EmbeddedCover?> _readCover(String scopeKey, WebDavEntry entry) async {
    final file = await _cacheFile(scopeKey, entry.hrefPath);
    if (file == null) return null;
    try {
      final bytes = await File('${file.path.substring(0, file.path.length - 5)}.img').readAsBytes();
      final isPng = bytes.length > 4 && bytes[0] == 0x89 && bytes[1] == 0x50;
      final isJpeg = bytes.length > 3 && bytes[0] == 0xFF && bytes[1] == 0xD8;
      return isPng || isJpeg ? EmbeddedCover(bytes: bytes, isPng: isPng) : null;
    } catch (e) {
      return null;
    }
  }

  /// 这个书库的目录文件太多了：按最后写入时间淘汰到上限以内（同名的封面跟着走）。
  static Future<void> _prune(Directory dir) async {
    final files = <File>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.json')) files.add(entity);
    }
    if (files.length <= _maxFilesPerScope) return;
    final stamped = <(DateTime, File)>[];
    for (final file in files) {
      try {
        stamped.add((await file.lastModified(), file));
      } catch (_) {}
    }
    stamped.sort((a, b) => a.$1.compareTo(b.$1));
    for (final (_, file) in stamped.take(stamped.length - _maxFilesPerScope)) {
      try {
        await file.delete();
        final image = File('${file.path.substring(0, file.path.length - 5)}.img');
        if (await image.exists()) await image.delete();
      } catch (_) {}
    }
  }
}

class _Cached {
  const _Cached(this.chapters, this.coverState, this.validator);

  final List<WebDavChapter> chapters;

  /// 读它的时候文件是什么版本；对不上就得重读。
  final String validator;

  /// 内嵌封面：-1 没看过，0 没有，1 有。
  final int coverState;
}

