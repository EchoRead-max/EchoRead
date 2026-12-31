part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheManifest {
  _WebDavCacheManifest._();


  // ---------------------------------------------------------------- 清单

  static Future<Map<String, dynamic>?> _readManifest(Directory dir) async {
    final file = File(WebDavCacheManager._join(dir.path, WebDavCacheManager._manifestName));
    try {
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'read manifest failed: $e');
      return null;
    }
  }

  static Future<bool> _writeManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> files,
    int? total, {
    required List<String>? expected,
  }) async {
    try {
      final target = File(WebDavCacheManager._join(dir.path, WebDavCacheManager._manifestName));
      // ❗tmp 名必须每次唯一：清单有三个并发写者（下载任务/流播转正/指纹登记），
      // 共用一个固定 tmp 会在 read-modify-write 交错时互相截断/混写。
      final tmp = File(WebDavCacheManager._join(dir.path, '${WebDavCacheManager._manifestTmpName}.${DateTime.now().microsecondsSinceEpoch}.${_tmpNonce()}'));
      // 非权威列表（离线/截断）：没有可信的 expected/total，绝不写成「完整」。
      var manifestTotal = total;
      if (expected != null && (manifestTotal == null || expected.length > manifestTotal)) {
        manifestTotal = expected.length;
      }
      // 先写临时文件再改名：写到一半被杀掉，留下的也还是上一份完整的清单。
      await tmp.writeAsString(
        jsonEncode({
          'v': WebDavCacheManager._manifestVersion,
          'bookPath': bookPath,
          'bookName': bookName,
          'updatedAt': DateTime.now().toIso8601String(),
          // 整本多少个文件 + 期望的相对路径集合：只比数量会把「换了文件但数量
          // 相同」误判成完整，必须按路径身份判断。
          'total': manifestTotal,
          'expected': expected,
          'files': files,
        }),
        flush: true,
      );
      await _cleanupStaleManifestTmps(dir);
      // iOS/Android 上 rename 对已存在的目标是原子替换；不能先删旧文件再改名，
      // 否则删完/改名之间被杀掉会新旧清单都没有。只有确认目标存在（平台不支持
      // 覆盖）时才先删；其它 FileSystemException 不能当目标冲突，保留旧清单。
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (!await target.exists()) rethrow;
        await target.delete();
        await tmp.rename(target.path);
      }
      return true;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'write manifest failed: $e');
      return false;
    }
  }

  static Future<T> _withManifestLock<T>(String dirPath, Future<T> Function() action) {
    final prev = WebDavCacheManager._manifestLocks[dirPath] ?? Future<void>.value();
    final completer = Completer<void>();
    WebDavCacheManager._manifestLocks[dirPath] = completer.future;
    return prev.catchError((_) {}).then((_) async {
      try {
        return await action();
      } finally {
        if (!completer.isCompleted) completer.complete();
        if (identical(WebDavCacheManager._manifestLocks[dirPath], completer.future)) {
          WebDavCacheManager._manifestLocks.remove(dirPath);
        }
      }
    });
  }

  /// 任务侧的清单落盘：锁内重读盘上最新清单，把本任务的条目按路径覆盖合并后再
  /// 整份写回。直接写任务手里的运行期快照，会把运行期间流播转正/指纹登记刚写
  /// 进盘上的条目整份盖掉（丢 size/etag，那一集离线播放会退回网络重流）。
  static Future<bool> _mergeWriteManifest(
    Directory dir,
    String bookPath,
    String bookName,
    Map<String, Map<String, dynamic>> recorded,
    int? total, {
    required List<String>? expected,
  }) {
    return _withManifestLock(dir.path, () async {
      final manifest = await _readManifest(dir);
      final merged = <String, Map<String, dynamic>>{
        for (final item in _filesOf(manifest).entries)
          item.key: item.value is Map ? Map<String, dynamic>.from(item.value as Map) : <String, dynamic>{},
      };
      merged.addAll(recorded);
      return _writeManifest(dir, bookPath, bookName, merged, total, expected: expected);
    });
  }

  /// 同一微秒内并发写清单也各自拿到不重名的 tmp。
  static String _tmpNonce() => '${(++WebDavCacheManager._tmpSeq).toRadixString(36)}${DateTime.now().hashCode.toUnsigned(20).toRadixString(36)}';

  /// 清掉改名后遗留/崩溃残留的清单 tmp：前缀匹配 `_manifestTmpName.`、
  /// 修改时间超过 15 分钟的才删——正在写的并发 tmp 都是刚建的，不会误伤。
  static Future<void> _cleanupStaleManifestTmps(Directory dir) async {
    try {
      final now = DateTime.now();
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.startsWith('${WebDavCacheManager._manifestTmpName}.')) continue;
        final stat = await entity.stat();
        if (now.difference(stat.modified).abs() > const Duration(minutes: 15)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {
      // 清扫失败不影响主流程。
    }
  }

  static String _relPathOfHref(String bookPath, String href) {
    final base = bookPath == '/' ? '' : bookPath;
    if (href.length > base.length && href.startsWith('$base/')) {
      return href.substring(base.length + 1);
    }
    return WebDavHref.nameOf(href);
  }

  /// 把清单和磁盘对一遍，得到「确实在本地、算数」的文件。
  ///
  /// 清单里有、磁盘上没有的（系统回收了缓存）不算数——不然离线时列表里有、一点
  /// 播放却报错。磁盘上有、清单里没有的（清单丢了或写坏了）按实际文件补回来。
  /// 旧版清单以文件名为键、另存了原始路径，这里换算成相对路径。
  static Future<({
    Map<String, Map<String, dynamic>> files,
    int? total,
    List<String>? expected,
    bool? complete,
    int partialBytes,
    bool upToDate,
  })> _reconcile(
    Directory dir,
    String bookPath,
  ) async {
    final manifest = await _readManifest(dir);
    final recorded = _filesOf(manifest);
    final scan = await WebDavCacheManager._scan(dir);
    final legacy = manifest?['v'] != WebDavCacheManager._manifestVersion;
    final result = <String, Map<String, dynamic>>{};
    recorded.forEach((key, value) {
      if (key.isEmpty) return;
      final info = value is Map ? value : const <String, dynamic>{};
      var relPath = key;
      if (legacy) {
        final href = info['href'];
        final converted = href is String && href.isNotEmpty ? _relPathOfHref(bookPath, href) : key;
        relPath = scan.files.containsKey(converted) ? converted : key;
      }
      final size = scan.files[relPath];
      if (size == null) return;
      result[relPath] = {
        'size': size,
        'at': info['at'],
        'listed': info['listed'] ?? info['listedSize'],
        'etag': info['etag'] ?? '',
        'lm': info['lm'] ?? '',
        'session': info['session'] ?? '',
        // 边缘指纹必须跟着走：漏了它，下一轮 _run 按 recorded 重写清单时会把
        // 已缓存文件的 edge_fp 全抹掉，verifyIntegrity 从此查不出同大小损坏。
        if (info['edge_fp'] is String && (info['edge_fp'] as String).isNotEmpty) 'edge_fp': info['edge_fp'],
      };
    });
    scan.files.forEach((relPath, size) {
      result.putIfAbsent(relPath, () => <String, dynamic>{'size': size});
    });
    // 旧版清单/清单丢失：存量文件没有验证器记录，一次性按同进程弱一致信任
    // （不重下、可计进度），重建出 v3 清单后下一轮起按新的版本状态机处理。
    if (manifest == null || legacy) {
      for (final info in result.values) {
        info['session'] ??= WebDavCacheManager._sessionId;
      }
    }
    final total = manifest?['total'];
    final totalValue = total is int ? total : null;
    final rawExpected = manifest?['expected'];
    final expected = rawExpected is List
        ? <String>[
            for (final path in rawExpected)
              if (path is String && path.isNotEmpty) path,
          ]
        : null;
    final present = <String, int>{
      for (final entry in result.entries)
        if (entry.value['size'] is int) entry.key: entry.value['size'] as int,
    };
    final complete = expected == null ? null : evaluateCacheCompleteness(expected, totalValue, present).complete;
    final samePaths = result.length == recorded.length && result.keys.every(recorded.containsKey);
    final expectedUnique = expected != null && expected.toSet().length == expected.length;
    return (
      files: result,
      total: totalValue,
      expected: expected,
      complete: complete,
      partialBytes: scan.partialBytes,
      // 清单丢了、还是旧版的、期望集合缺失/重复、或者和磁盘对不上：跑完这一轮要重写。
      upToDate: !legacy && expectedUnique && samePaths && totalValue != null,
    );
  }

  static Map<String, dynamic> _filesOf(Map<String, dynamic>? manifest) {
    final files = manifest?['files'];
    return files is Map ? Map<String, dynamic>.from(files) : {};
  }

  /// 本地这份还是不是服务器上那份。
  ///
  /// 强 ETag 优先，其次强 Last-Modified；只有能证明「同一个版本」才返回 valid。
  /// 一侧有验证器另一侧没有、或双方都没有验证器（只有大小）都是 unknown：
  /// 同大小不能证明同内容，在线时不能当有效缓存，离线可使用但 UI 需标记。
  static CacheFileVersionState _sameAsListed(Map<String, dynamic>? meta, WebDavEntry entry) {
    if (meta == null) return CacheFileVersionState.invalid;
    final recordedEtag = _strongEtag(meta['etag']);
    final currentEtag = _strongEtag(entry.etag);
    if (recordedEtag.isNotEmpty && currentEtag.isNotEmpty) {
      return recordedEtag == currentEtag ? CacheFileVersionState.valid : CacheFileVersionState.stale;
    }
    if (recordedEtag.isNotEmpty || currentEtag.isNotEmpty) {
      return CacheFileVersionState.unknown;
    }
    final recordedLm = meta['lm'] is String ? (meta['lm'] as String).trim() : '';
    final currentLm = entry.lastModified.trim();
    if (recordedLm.isNotEmpty && currentLm.isNotEmpty) {
      return recordedLm == currentLm ? CacheFileVersionState.valid : CacheFileVersionState.stale;
    }
    if (recordedLm.isNotEmpty || currentLm.isNotEmpty) {
      return CacheFileVersionState.unknown;
    }
    // 双方都没有验证器：本进程刚写下的文件按同进程弱一致算有效；跨启动的
    // 只有大小，不能证明同内容 → unknown。但在信任 session 之前，至少要比
    // 一次「下载时目录里的大小」和「现在目录里的大小」——同一进程里服务器
    // 换了文件、大小变了，不能还当有效。
    final listed = meta['listed'];
    final currentSize = entry.contentLength;
    if (listed is int && listed > 0 && currentSize != null && currentSize > 0 && listed != currentSize) {
      return CacheFileVersionState.stale;
    }
    final session = meta['session'] is String ? meta['session'] as String : '';
    if (session.isNotEmpty && session == WebDavCacheManager._sessionId) return CacheFileVersionState.valid;
    return CacheFileVersionState.unknown;
  }

  /// 强 ETag：`W/"..."` 是弱验证器，不参与强匹配。
  static String _strongEtag(Object? raw) {
    final value = raw is String ? raw.trim() : '';
    if (value.isEmpty || value.startsWith('W/')) return '';
    return value;
  }

  /// 下载任务跳过已有文件的条件：能证明同版本；或双方无验证器但长度一致
  /// （旧版行为，只用于下载去重；完整性和进度仍只认 valid）。
  static bool _canSkipExisting(CacheFileVersionState state, Map<String, dynamic>? meta, WebDavEntry entry) {
    if (state == CacheFileVersionState.valid) return true;
    // 清单丢了但磁盘上有文件：不重下，按实际文件重建清单（无法证明版本，进度不算 valid）。
    if (state == CacheFileVersionState.invalid) return true;
    if (state != CacheFileVersionState.unknown) return false;
    final listed = entry.contentLength;
    final recorded = meta?['listed'];
    // 服务器/目录没给大小时没法比：沿用旧行为不重下（完整性仍只认 valid）。
    if (listed == null || listed <= 0) return true;
    return recorded is int && recorded == listed;
  }

  /// 离线恢复：这本书已缓存文件的播放列表，顺序和在线时逐项一致。
  static Future<List<WebDavEntry>> loadCachedEntries(String bookPath, {String? scopeKey}) async {
    return (await WebDavCacheManager.cacheSnapshot(bookPath, scopeKey: scopeKey))?.entries ?? const [];
  }

  /// 播放侧用：磁盘上实际存在的文件 + 清单里每个文件的版本状态。
  ///
  /// 在线只信 [CacheFileVersionState.valid]；unknown/invalid（没有可靠验证器、
  /// 跨启动无法证明同版本）在线必须走流，离线才允许降级播放并标记未验证。
  static Future<({Map<String, int> files, Map<String, CacheFileVersionState> states})> localCacheSnapshot(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) async {
    final empty = (files: <String, int>{}, states: <String, CacheFileVersionState>{});
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return empty;
      final reconciled = await _reconcile(dir, bookPath);
      final files = <String, int>{
        for (final item in reconciled.files.entries)
          if (item.value['size'] is int) item.key: item.value['size'] as int,
      };
      final states = <String, CacheFileVersionState>{};
      for (final entry in playlist) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = reconciled.files[relPath];
        if (meta == null) continue;
        states[relPath] = _sameAsListed(meta, entry);
      }
      return (files: files, states: states);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'local cache snapshot failed: $e');
      return empty;
    }
  }

  /// 清单里记录过版本、但和当前播放列表对不上的本地文件（服务器原地换过内容）。
  ///
  /// 只做 manifest 比对、不扫盘：调用方已经扫描/持有 `cached` 时用它判断该不该
  /// 继续用本地文件。旧版清单没有可靠路径映射，返回空（无法确认，不误删）。
  static Future<Set<String>> stalePathsFor(
    String bookPath,
    List<WebDavEntry> playlist, {
    String? scopeKey,
  }) async {
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return const <String>{};
      final manifest = await _readManifest(dir);
      if (manifest == null || manifest['v'] != WebDavCacheManager._manifestVersion) return const <String>{};
      final recorded = _filesOf(manifest);
      final stale = <String>{};
      for (final entry in playlist) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = recorded[relPath];
        if (meta is Map) {
          final metaMap = Map<String, dynamic>.from(meta);
          if (_sameAsListed(metaMap, entry) == CacheFileVersionState.stale) stale.add(relPath);
        }
      }
      return stale;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'stalePathsFor failed: $e');
      return const <String>{};
    }
  }

  /// 丢掉已确认过期的本地文件（连同残片 sidecar），让接下来的播放/缓存走网络。
  static Future<void> discardCachedFiles(
    String bookPath,
    Iterable<String> relPaths, {
    String? scopeKey,
  }) async {
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return;
      for (final relPath in relPaths) {
        final target = File(WebDavCacheManager.localFilePath(dir, relPath));
        try {
          if (await target.exists()) await target.delete();
        } catch (e) {
          LogUtils.loge('WEBDAV', 'delete stale ${target.path} failed: $e');
        }
        await WebDavCacheManager._deletePart(File('${target.path}${WebDavCacheManager._partSuffix}'));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'discardCachedFiles failed: $e');
    }
  }
}
