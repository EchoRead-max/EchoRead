part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheStats {
  _WebDavCacheStats._();


  // ---------------------------------------------------------------- 统计

  /// 所有排队中和正在下载的任务。
  static List<WebDavDownloadProgress> activeDownloads() {
    final result = <WebDavDownloadProgress>[];
    for (final job in WebDavCacheManager._queue) {
      final progress = WebDavCacheManager._progress[job.key];
      result.add(WebDavDownloadProgress(
        bookPath: job.bookPath,
        bookName: job.bookName,
        done: progress?[0] ?? 0,
        total: job.files.length,
        waiting: _waitOf(job),
      ));
    }
    final active = WebDavCacheManager._active;
    if (active != null) {
      final progress = WebDavCacheManager._progress[active.key];
      result.add(WebDavDownloadProgress(
        bookPath: active.bookPath,
        bookName: active.bookName,
        done: progress?[0] ?? 0,
        total: active.files.length,
      ));
    }
    return result;
  }

  static WebDavDownloadWait _waitOf(_DownloadJob job) {
    // 连接状态正常不代表服务器能访问：Wi-Fi 已连但服务器不可达时同样按等待网络展示。
    if (WebDavNetwork.isOffline || !WebDavNetwork.serverReachable.value) return WebDavDownloadWait.network;
    if (!job.manual && WebDavPrefs.wifiOnly && WebDavNetwork.isCellular) {
      return WebDavDownloadWait.wifi;
    }
    return WebDavDownloadWait.turn;
  }

  /// 这本书有没有任务在排/在传。给了 [scopeKey] 只看这本书库的。
  static bool isDownloading(String bookPath, {String? scopeKey}) {
    bool matches(_DownloadJob job) =>
        job.bookPath == bookPath && (scopeKey == null || job.scopeKey == scopeKey);
    final active = WebDavCacheManager._active;
    return (active != null && matches(active)) || WebDavCacheManager._queue.any(matches);
  }

  static bool _hasJobForDir(String dirName, {String? scopeKey}) {
    bool matches(_DownloadJob job) =>
        WebDavCacheManager.bookDirName(job.bookPath) == dirName && (scopeKey == null || job.scopeKey == scopeKey);
    return (WebDavCacheManager._active != null && matches(WebDavCacheManager._active!)) || WebDavCacheManager._queue.any(matches);
  }

  static Future<List<WebDavCachedBook>> listCachedBooks() async {
    final result = <WebDavCachedBook>[];
    // 磁盘视角：各 scope 子目录里的书目录 + 还没迁移走的旧版平铺书目录，全列。
    final dirs = <Directory>[];
    try {
      final root = await WebDavCacheManager.cacheRoot();
      if (!await root.exists()) return result;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = WebDavCacheManager._baseName(entity.path);
        // 封面目录和书目录都平铺在缓存根下：它不是一本书，不能列出、不能算音频缓存。
        if (name == WebDavCacheManager._coversDirName) continue;
        if (WebDavCacheManager._isScopeDirName(name)) {
          await for (final child in entity.list(followLinks: false)) {
            if (child is Directory) dirs.add(child);
          }
        } else {
          dirs.add(entity);
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'listCachedBooks failed: $e');
      return result;
    }
    for (final dir in dirs) {
      // 一本坏了不影响其它的：错误记下来，接着看下一本。
      try {
        final dirName = WebDavCacheManager._baseName(dir.path);
        final parentName = WebDavCacheManager._baseName(dir.parent.path);
        final inScope = WebDavCacheManager._isScopeDirName(parentName);
        final scan = await WebDavCacheManager._scan(dir);
        if (scan.files.isEmpty && scan.partialBytes == 0) {
          // 空目录（清单坏了、或者文件被系统回收了）：没东西可留，收掉。
          if (_hasJobForDir(dirName, scopeKey: inScope ? parentName : null)) continue;
          await dir.delete();
          continue;
        }
        final manifest = await WebDavCacheManager._readManifest(dir);
        final pathInManifest = manifest?['bookPath'];
        final nameInManifest = manifest?['bookName'];
        final total = manifest?['total'];
        final expected = manifest?['expected'];
        final expectedList = expected is List
            ? [for (final path in expected) if (path is String && path.isNotEmpty) path]
            : null;
        final complete = expectedList == null
            ? null
            : evaluateCacheCompleteness(expectedList, total is int ? total : null, scan.files).complete;
        // 目录在某个书库的 scope 子目录下时记录 scopeKey（旧版平铺的没有）。
        result.add(WebDavCachedBook(
          bookPath: pathInManifest is String ? pathInManifest : '',
          bookName: nameInManifest is String && nameInManifest.isNotEmpty
              ? nameInManifest
              : dirName.substring(dirName.indexOf('_') + 1),
          dirPath: dir.path,
          scopeKey: inScope ? parentName : null,
          fileCount: scan.files.length,
          totalBytes: scan.files.values.fold(0, (sum, size) => sum + size),
          partialBytes: scan.partialBytes,
          total: total is int ? total : null,
          complete: complete,
        ));
      } catch (e) {
        LogUtils.loge('WEBDAV', 'listCachedBooks: ${dir.path}: $e');
      }
    }
    result.sort((a, b) {
      final byName = compareNames(a.bookName, b.bookName);
      return byName != 0 ? byName : a.bookPath.compareTo(b.bookPath);
    });
    return result;
  }

  static Future<int> _directoryBytes(Directory dir) async {
    var total = 0;
    try {
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        try {
          total += await entity.length();
        } catch (_) {}
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'directoryBytes failed: $e');
    }
    return total;
  }

  /// 一遍遍历同时算出音频/系统/总占用，供缓存页与百度预算共用。
  /// 旧实现 totalCacheBytes 与 audioCacheBytes/systemCacheBytes 各自整树扫盘，
  /// 缓存页/预算一次取数会扫 3-4 遍；合并后只扫一遍缓存树。
  static Future<({int audio, int system, int total})> cacheBytesBreakdown() async {
    var audio = 0;
    var system = 0;
    try {
      final root = await WebDavCacheManager.cacheRoot();
      if (await root.exists()) {
        await for (final entity in root.list(followLinks: false)) {
          if (entity is Directory) {
            final bytes = await _directoryBytes(entity);
            // 旧版可能把封面目录放在缓存根下；与 audioCacheBytes 同口径排除。
            if (entity.path.endsWith(WebDavCacheManager._coversDirName)) {
              system += bytes;
            } else {
              audio += bytes;
            }
          } else if (entity is File) {
            try {
              system += await entity.length();
            } catch (_) {}
          }
        }
      }
      system += await _directoryBytes(await WebDavCacheManager._coversRoot());
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cacheBytesBreakdown failed: $e');
    }
    return (audio: audio, system: system, total: audio + system);
  }

  static Future<int> totalCacheBytes() async {
    try {
      return (await cacheBytesBreakdown()).total;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'totalCacheBytes failed: $e');
      return 0;
    }
  }

  /// 音频文件缓存（各书目录，含音频和它们的清单）占多少字节。
  static Future<int> audioCacheBytes() async {
    try {
      return (await cacheBytesBreakdown()).audio;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'audioCacheBytes failed: $e');
      return 0;
    }
  }

  /// 系统缓存（封面目录 + 根目录下的零散文件）= 总量 - 音频。
  static Future<int> systemCacheBytes() async {
    try {
      return (await cacheBytesBreakdown()).system;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'systemCacheBytes failed: $e');
      return 0;
    }
  }

  /// 只清系统缓存（封面等），音频文件和书单一个都不动。
  static Future<bool> deleteSystemCache() async {
    var ok = true;
    try {
      ok = await WebDavCacheManager._removeDir(await WebDavCacheManager._coversRoot()) && ok;
      final root = await WebDavCacheManager.cacheRoot();
      if (await root.exists()) {
        // 根目录下凡是带清单的目录都是书，不动；其余的（残留目录/散文件）清掉。
        await for (final entity in root.list(followLinks: false)) {
          if (entity is Directory) {
            if (entity.path.endsWith(WebDavCacheManager._coversDirName)) continue;
            // scope 目录是新布局的书库层：里面的书目录另有判断，不整个当残留删。
            if (WebDavCacheManager._isScopeDirName(WebDavCacheManager._baseName(entity.path))) continue;
            if (await File(WebDavCacheManager._join(entity.path, WebDavCacheManager._manifestName)).exists()) continue;
            // 清单没了/写坏了，但目录里（任意深度）看得到音频：多半是被删过
            // 清单的缓存，留着（清系统缓存不能误删音频）；真没音频的才算残留。
            if (await _containsAudioDeep(entity)) continue;
            // 有排队/在跑任务的目录别动（首次下载的书还没清单也没有音频）：
            // 删了它，任务下一轮会把目录重建出来还报「完成」。
            if (_hasJobForDir(WebDavCacheManager._baseName(entity.path))) continue;
            ok = await WebDavCacheManager._removeDir(entity) && ok;
          } else if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {
              ok = false;
            }
          }
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteSystemCache failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 目录里任意深度有没有音频文件。manifest 被删掉/写坏的书目录靠这个在
  /// 「清系统缓存」时幸存；必须递归检查，多碟书可能是 `Disc1/CD1/01.mp3`。
  static Future<bool> _containsAudioDeep(Directory dir) async {
    try {
      final files = (await WebDavCacheManager._scan(dir)).files;
      return files.keys.any((relPath) {
        final name = relPath.split('/').last;
        return audioExtensions.contains(extensionOf(name));
      });
    } catch (e) {
      LogUtils.loge('WEBDAV', 'scan audio in ${dir.path} failed: $e');
    }
    // 扫描失败时按「可能有音频」处理，宁可留着也不误删。
    return true;
  }
}
