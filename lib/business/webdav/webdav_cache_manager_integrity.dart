part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheIntegrity {
  _WebDavCacheIntegrity._();


  // ---------------------------------------------------------------- 完整性

  /// 边缘指纹：读文件首尾各 4KB + 文件大小，做一个快速哈希。
  /// 能检测截断（下载中断）、边缘损坏和错误内容（HTML 报错页写成了音频）。
  /// 不是加密安全的 SHA-256，但比全文件哈希快 100 倍（400MB 只读 8KB）。
  static Future<String> edgeFingerprint(File file) async {
    final length = await file.length();
    const edge = 4096;
    var hash = length ^ 0x5A5A5A5A;
    final raf = await file.open();
    try {
      // 头 4KB
      final headLen = length < edge ? length : edge;
      final head = await raf.read(headLen);
      for (final b in head) {
        hash = ((hash * 31) + b) & 0x7FFFFFFF;
      }
      // 尾 4KB（与头重叠的短文件只读一次）
      if (length > edge) {
        await raf.setPosition(length - edge);
        final tail = await raf.read(edge);
        for (final b in tail) {
          hash = ((hash * 31) + b) & 0x7FFFFFFF;
        }
      }
    } finally {
      await raf.close();
    }
    return '$length-${hash.toRadixString(16)}';
  }

  /// 完整性检查：对一本书的所有缓存文件验证大小 + 边缘指纹。
  /// 返回损坏文件列表（重新下载的候选）。
  static Future<List<({String relPath, int actualSize, int manifestSize, String reason})>> verifyIntegrity(
    String bookPath, {
    String? scopeKey,
    Set<String>? only,
  }) async {
    final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
    if (dir == null) return [];
    final manifest = await WebDavCacheManager._readManifest(dir);
    final expected = WebDavCacheManager._filesOf(manifest);
    final files = await WebDavCacheManager.cachedFilesIn(dir);
    final broken = <({String relPath, int actualSize, int manifestSize, String reason})>[];
    for (final item in expected.entries) {
      final relPath = item.key;
      if (only != null && !only.contains(relPath)) continue;
      final meta = item.value;
      final manifestSize = meta['size'] is int ? meta['size'] as int : 0;
      final actual = files[relPath];
      if (actual == null) {
        broken.add((relPath: relPath, actualSize: 0, manifestSize: manifestSize, reason: '文件不存在'));
        continue;
      }
      if (actual != manifestSize) {
        broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '大小不一致'));
        continue;
      }
      // 边缘指纹验证（首尾各 4KB + 大小）：抓同大小截断/边缘损坏。
      final stored = meta['edge_fp'];
      if (stored is String && stored.isNotEmpty) {
        try {
          final fp = await edgeFingerprint(File(WebDavCacheManager.localFilePath(dir, relPath)));
          if (stored != fp) {
            broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '边缘指纹不一致'));
          }
        } catch (_) {
          // 读不了 ≠ 验证通过：文件可能被锁/损坏/IO 异常。单独归为一类，
          // 调用方据此保留文件但本轮不走本地（删好文件是误伤，走流是安全面）。
          broken.add((relPath: relPath, actualSize: actual, manifestSize: manifestSize, reason: '边缘指纹无法读取'));
        }
      }
    }
    return broken;
  }

  /// 下载完成后记录边缘指纹到 manifest 条目里。
  static Future<void> recordEdgeFingerprint(Directory dir, String relPath) async {
    try {
      // 读改写全程持锁：与下载任务/流播转正的整份覆盖互斥。
      await WebDavCacheManager._withManifestLock(dir.path, () async {
        final file = File(WebDavCacheManager.localFilePath(dir, relPath));
        if (!await file.exists()) return;
        final fp = await edgeFingerprint(file);
        final manifest = await WebDavCacheManager._readManifest(dir);
        final recorded = <String, Map<String, dynamic>>{
          for (final item in WebDavCacheManager._filesOf(manifest).entries)
            item.key: item.value is Map ? Map<String, dynamic>.from(item.value as Map) : <String, dynamic>{},
        };
        final meta = recorded[relPath];
        if (meta == null) return;
        meta['edge_fp'] = fp;
        final bookPath = manifest?['bookPath'];
        final bookName = manifest?['bookName'];
        final total = manifest?['total'];
        final rawExpected = manifest?['expected'];
        await WebDavCacheManager._writeManifest(
          dir,
          bookPath is String ? bookPath : '',
          bookName is String ? bookName : '',
          recorded,
          total is int ? total : null,
          expected: rawExpected is List
              ? <String>[
                  for (final path in rawExpected)
                    if (path is String && path.isNotEmpty) path,
                ]
              : null,
        );
      });
    } catch (_) {
      // 指纹记录失败不影响使用。
    }
  }

  static Future<int> cachedFileCountOf(String bookPath, {String? scopeKey}) async {
    final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
    return dir == null ? 0 : (await _scan(dir)).files.length;
  }

  /// 一次 reconcile 同时拿到离线条目和统计，避免启动恢复时扫两遍目录。
  /// 没缓存过返回 null。
  static Future<({List<WebDavEntry> entries, WebDavCacheSummary summary})?> cacheSnapshot(
    String bookPath, {
    String? scopeKey,
  }) async {
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return null;
      final reconciled = await WebDavCacheManager._reconcile(dir, bookPath);
      final expected = reconciled.expected;
      final cachedCount = expected == null
          ? reconciled.files.length
          : expected.toSet().where(reconciled.files.containsKey).length;
      final entries = <WebDavEntry>[
        for (final relPath in orderRelPaths(reconciled.files.keys))
          if (expected == null || expected.contains(relPath))
            WebDavEntry.under(bookPath, relPath, size: reconciled.files[relPath]?['size']),
      ];
      return (
        entries: entries,
        summary: WebDavCacheSummary(
          cached: cachedCount,
          total: reconciled.total,
          partialBytes: reconciled.partialBytes,
          complete: reconciled.complete,
        ),
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cacheSnapshot failed: $e');
      return null;
    }
  }

  /// 这本书缓存了多少、整本多少个文件。没缓存过返回 null。
  static Future<WebDavCacheSummary?> cacheSummaryOf(String bookPath, {String? scopeKey}) async {
    return (await cacheSnapshot(bookPath, scopeKey: scopeKey))?.summary;
  }

  /// 只读清单的轻量版（不递归扫磁盘）。文件夹视图给每个子目录挂缓存状态时用：
  /// 一页几百个目录，逐个全盘扫描会把 IO 打爆。
  static Future<WebDavCacheSummary?> cachedManifestCountOf(
    String bookPath, {
    String? scopeKey,
    bool verifyDisk = false,
  }) async {
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return null;
      final manifest = await WebDavCacheManager._readManifest(dir);
      if (manifest == null) return null;
      final files = WebDavCacheManager._filesOf(manifest);
      final total = manifest['total'];
      final expected = manifest['expected'];
      final expectedList = expected is List
          ? [for (final path in expected) if (path is String && path.isNotEmpty) path]
          : null;
      final present = <String, int>{};
      for (final relPath in files.keys) {
        final meta = files[relPath];
        final size = meta is Map && meta['size'] is int ? meta['size'] as int : 1;
        if (verifyDisk) {
          // 只做逐文件 stat，不递归列目录；文件被系统回收后角标不会继续显示完整。
          final file = File(WebDavCacheManager.localFilePath(dir, relPath));
          if (!await file.exists()) continue;
        }
        present[relPath] = size;
      }
      final evaluated = expectedList == null ? null : evaluateCacheCompleteness(expectedList, total is int ? total : null, present);
      final complete = evaluated?.complete;
      final expectedPaths = evaluated?.expectedPaths ?? present.keys.toList();
      final cached = expectedPaths.where(present.containsKey).length;
      return WebDavCacheSummary(
        cached: cached,
        total: total is int ? total : null,
        partialBytes: 0,
        complete: complete,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cachedManifestCountOf failed: $e');
      return null;
    }
  }

  static Future<_Scan> _scan(Directory dir) async {
    final files = <String, int>{};
    var partialBytes = 0;
    final prefix = dir.path.length + 1;
    Future<void> walk(Directory folder) async {
      await for (final entity in folder.list(followLinks: false)) {
        final relPath = entity.path.substring(prefix).replaceAll(Platform.pathSeparator, '/');
        if (entity is Directory) {
          await walk(entity);
        } else if (entity is File) {
          try {
            final length = await entity.length();
            if (relPath == WebDavCacheManager._manifestName || relPath.startsWith('${WebDavCacheManager._manifestTmpName}.')) continue;
            // 边播边缓存的 .streampart 计入 partialBytes：否则一本只靠旁路
            // 写盘、还没有整文件的书会被扫成「空目录」而被清扫删掉——写盘器
            // 拿着已 unlink 的 fd，这一集的旁路缓存就静默丢了。
            // 残片版本 sidecar 不是音频文件，不能算进缓存清单。
            if (relPath.endsWith(WebDavCacheManager._partMetaSuffix)) continue;
            if (relPath.endsWith(WebDavCacheManager._streamPartSuffix)) {
              // 边播边缓存的 .streampart 计入 partialBytes（不进 files）：
              // 半截流缓存不算完整缓存，但要让「非空目录」判定成立，
              // 否则一本只靠旁路写盘的书会被空目录清扫删掉。
              // ❗注意 .streampart 不以 .part 结尾，上面的 _partSuffix 分支
              // 接不到它——漏了这条分支它会落进 files 被当成完整缓存。
              if (length > 0) partialBytes += length;
            } else if (relPath.endsWith(WebDavCacheManager._partSuffix)) {
              if (length > 0) partialBytes += length;
            } else if (length > 0) {
              // 0 字节文件不能算完整缓存：可能是旧 bug/磁盘异常留下的空文件，
              // 拿去播放必失败，也不能让它把 expected 集合判成完整。
              files[relPath] = length;
            }
          } catch (_) {}
        }
      }
    }

    try {
      await walk(dir);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'scan cached files failed: $e');
    }
    return _Scan(files, partialBytes);
  }
}
