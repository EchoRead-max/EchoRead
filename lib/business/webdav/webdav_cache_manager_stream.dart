part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheStream {
  _WebDavCacheStream._();


  /// 停掉某本书（所有集）的旁路写盘器（删除该书缓存时用）。
  /// [scopeKey] 为 null 表示各书库下同路径书的写盘器都停。
  static Future<void> discardStreamWriter(String bookPath, String? scopeKey) async {
    final keys = WebDavCacheManager._streamWriters.keys
        .where((key) => key.book == bookPath && (scopeKey == null || key.scope == scopeKey))
        .toList();
    final discarding = <Future<void>>[];
    for (final key in keys) {
      final writer = WebDavCacheManager._streamWriters.remove(key);
      if (writer != null) discarding.add(writer._discardQuiesced());
    }
    // 必须等 close()/删残片真正完成再删目录：否则 Windows 上句柄未释放会删失败，
    // 异步收尾晚到还可能把刚删掉的目录重建回来。
    for (final f in discarding) {
      try {
        await f;
      } catch (_) {}
    }
  }

  /// 停掉全部在册写盘器并等它们收尾（清空缓存/换代/测试复位共用）。
  static Future<void> _discardAllStreamWriters() async {
    final writers = WebDavCacheManager._streamWriters.values.toList();
    WebDavCacheManager._streamWriters.clear();
    for (final writer in writers) {
      try {
        await writer._discardQuiesced();
      } catch (_) {}
    }
  }

  static WebDavStreamCacheWriter? streamWriter({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
  }) {
    final size = entry.contentLength;
    if (size == null || size <= 0) return null;
    final scopeKey = WebDavApi(config).scopeKey;
    final key = (scope: scopeKey, book: bookPath, rel: entry.relPathUnder(bookPath));
    // 同一集旧写盘器先停：换队列/换集重建 source 时旧的可能还挂着句柄。
    final previous = WebDavCacheManager._streamWriters.remove(key);
    if (previous != null) unawaited(previous._discard());
    final writer = WebDavStreamCacheWriter._(
      config,
      bookPath,
      bookName,
      entry,
      scopeKey,
    );
    WebDavCacheManager._streamWriters[key] = writer;
    return writer;
  }

  /// 这一集是不是已经有手动任务会下它：有的话不要两边同时写同一份文件。
  /// 自动窗口永远从当前集之后开始，不会和「当前集」撞上。
  static bool _streamCacheAllowed(String bookPath, String scopeKey, String relPath) {
    bool covers(_DownloadJob job) {
      if (job.scopeKey != scopeKey || job.bookPath != bookPath) return false;
      final index = job.files.indexWhere((entry) => entry.relPathUnder(bookPath) == relPath);
      if (index < 0) return false;
      if (!job.manual) {
        // 自动窗口不会包含当前集；只有「当前集被服务器原地换过内容」时
        // （refreshPaths）它才会重下这一集，这时也不能两边同时写。
        return job.refreshPaths.contains(relPath);
      }
      if (job.manualSelection != null) return job.manualSelection!.contains(relPath);
      final start = WebDavCacheManager._clampIndex(job.priorityStartIndex, job.files.length);
      final limit = job.manualLimit;
      final end = limit == null || limit <= 0 ? job.files.length : math.min(start + limit, job.files.length);
      return index >= start && index < end;
    }

    final active = WebDavCacheManager._active;
    if (active != null && covers(active)) return false;
    return !WebDavCacheManager._queue.any(covers);
  }

  /// 同一本书目录里遗留的旁路残片（换书/中断留下的）清掉，只留当前这一份。
  ///
  /// 仍在册、还没停摆的写盘器手里的残片不能动：整本书的每一集都可能同时在播/预载
  /// （见 [_streamWriters]），预载下一集时下一集首窗会把当前集正在写的残片删掉；
  /// POSIX 上删除已打开的文件后写入会继续进已 unlink 的 inode，转正时残片已不在，
  /// 整集边播边缓存白写。只清没人认领的。
  ///
  /// 已停摆（写盘器的 `_dead`）的不会再写一个字节，它留下的残片照常清。刚收满、
  /// 正在转正的（`_finished`）还要护着：转正和下一集首窗清扫恰好同时发生。
  static Future<void> _cleanupStaleStreamParts(
    Directory dir, {
    required String keepPath,
    required String scopeKey,
    required String bookPath,
  }) async {
    final live = <String>{
      for (final entry in WebDavCacheManager._streamWriters.entries)
        if (!entry.value._dead && entry.key.scope == scopeKey && entry.key.book == bookPath)
          '${WebDavCacheManager.localFilePath(dir, entry.key.rel)}${WebDavCacheManager._streamPartSuffix}',
    };
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File || entity.path == keepPath) continue;
        if (!entity.path.endsWith(WebDavCacheManager._streamPartSuffix)) continue;
        if (live.contains(entity.path)) continue;
        try {
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 旁路写满一整集：临时文件转正，并把这一集的版本记进清单。
  ///
  /// 清单里已有的 expected/total 原样保留：一集流式缓存不能把整本清单改小。
  static Future<void> _adoptStreamedFile({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required WebDavEntry entry,
    required String scopeKey,
  }) async {
    try {
      final dir = await WebDavCacheManager._bookDir(bookPath, scopeKey: scopeKey);
      final relPath = entry.relPathUnder(bookPath);
      final target = File(WebDavCacheManager.localFilePath(dir, relPath));
      final part = File('${target.path}${WebDavCacheManager._streamPartSuffix}');
    if (!await part.exists()) return;
    if (await target.exists()) {
      // 已有非空目标＝并发下载先转正了：这份 streampart 作废。但 0 字节残档是
      // 旧 bug/磁盘异常留下的（_scan 不算它缓存）：删掉它，让这份完整流转正。
      if (await target.length() > 0) {
        await part.delete();
        return;
      }
      try {
        await target.delete();
      } catch (_) {
        await part.delete();
        return;
      }
    }
      await WebDavCacheManager._promote(part, target);
      // 清单读改写全程持锁：与下载任务的整份覆盖、指纹登记互斥。
      await WebDavCacheManager._withManifestLock(dir.path, () async {
        final manifest = await WebDavCacheManager._readManifest(dir);
        final recorded = <String, Map<String, dynamic>>{
          for (final item in WebDavCacheManager._filesOf(manifest).entries)
            item.key: item.value is Map ? Map<String, dynamic>.from(item.value as Map) : <String, dynamic>{},
        };
        recorded[relPath] = {
          'size': await target.length(),
          'at': DateTime.now().toIso8601String(),
          'listed': entry.contentLength,
          'etag': entry.etag,
          'lm': entry.lastModified,
          'session': WebDavCacheManager._sessionId,
          'edge_fp': await WebDavCacheManager.edgeFingerprint(target),
        };
        final total = manifest?['total'];
        final rawExpected = manifest?['expected'];
        final expected = rawExpected is List
            ? <String>[
                for (final path in rawExpected)
                  if (path is String && path.isNotEmpty) path,
              ]
            : null;
        // 流式缓存的这一集可能不在旧清单的 expected 里（服务器刚新增的一集）：
        // 补进期望集合，否则磁盘上有文件、离线播放列表和完整性却看不到它。
        if (expected != null && !expected.contains(relPath)) expected.add(relPath);
        final manifestName = manifest?['bookName'];
        final name = bookName.isNotEmpty ? bookName : (manifestName is String ? manifestName : '');
        await WebDavCacheManager._writeManifest(dir, bookPath, name, recorded, total is int ? total : null, expected: expected);
        final done = expected == null ? recorded.length : expected.where(recorded.containsKey).length;
        final expectedCount = expected?.length ?? recorded.length;
        WebDavCacheManager._fire(WebDavCacheEvent(
          bookPath: bookPath,
          done: done,
          total: math.max(total is int ? total : 0, expectedCount),
          finished: true,
          scopeKey: scopeKey,
        ));
      });
      // 边播边缓存也占缓存上限：按正常规则淘汰旧书（当前这本受保护）。
      unawaited(WebDavCacheManager._enforceCacheLimit(keepPath: bookPath, keepScope: scopeKey));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'adopt streamed file failed: $e');
    }
  }
}
