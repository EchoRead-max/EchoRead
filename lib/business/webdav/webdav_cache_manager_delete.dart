part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheDelete {
  _WebDavCacheDelete._();


  // ---------------------------------------------------------------- 删除

  static Future<bool> _removeDir(Directory dir) async {
    // 没删干净（个别文件正被占着/写盘器刚关闭还没释放句柄）：退避重试几次。
    // 只试一次 300ms 在 Windows 上不够——关闭句柄/杀毒扫描常要 0.5~1s。
    const delays = [Duration(milliseconds: 150), Duration(milliseconds: 300), Duration(milliseconds: 600)];
    for (var attempt = 0; attempt <= delays.length; attempt++) {
      try {
        if (!await dir.exists()) return true;
        await dir.delete(recursive: true);
        return true;
      } catch (e) {
        if (attempt == 0) LogUtils.loge('WEBDAV', 'delete ${dir.path} failed: $e');
        if (attempt >= delays.length) {
          LogUtils.loge('WEBDAV', 'delete ${dir.path} retry failed: $e');
          return false;
        }
        await Future<void>.delayed(delays[attempt]);
      }
    }
    return false;
  }

  /// 等正在传这本书的那个任务真正停下（确认没有谁还在往目录里写）。
  ///
  /// [scopeKey] 给了就只认那个书库的任务：删 B 的缓存不能把 A 正在下的同路径书
  /// 一起停掉。
  static Future<bool> _awaitActive(String bookPath, {String? dirName, String? scopeKey}) async {
    final active = WebDavCacheManager._active;
    if (active == null) return true;
    final matchesPath = active.bookPath == bookPath || (dirName != null && WebDavCacheManager.bookDirName(active.bookPath) == dirName);
    if (!matchesPath) return true;
    if (scopeKey != null && active.scopeKey != scopeKey) return true;
    active.abort(_AbortReason.cancelled);
    try {
      await active.settled.future.timeout(WebDavCacheManager.abortWait);
      return true;
    } on TimeoutException {
      // 超时 ≠ 已停止：任务可能还握着文件句柄在写盘。此时继续删目录会形成
      // 「边删边写」竞态（甚至写到已删除的目录）。按失败处理，下次再清。
      LogUtils.logw('WEBDAV', 'delete deferred: active download ${active.bookPath} still running after ${WebDavCacheManager.abortWait.inSeconds}s');
      return false;
    }
  }

  /// 删除某本书中**单集**的缓存文件（含未下完的残片），并在 manifest 锁内
  /// 从清单移除这一条（不动整本 total/expected，也不删别的集）。
  /// 目录不存在或文件本就不在也视为成功（幂等）；路径不合法返回 false。
  static Future<bool> deleteCachedEpisode(
    String bookPath,
    String relPath, {
    String? scopeKey,
  }) async {
    if (bookPath.isEmpty || relPath.isEmpty || relPath.length > 1024) return false;
    final normalized = relPath.replaceAll('\\', '/');
    if (normalized.startsWith('/') || normalized.split('/').any((seg) => seg.isEmpty || seg == '..')) {
      return false;
    }
    final resolvedScope = (scopeKey != null && scopeKey.isNotEmpty) ? scopeKey : WebDavStore.currentScopeKey;
    try {
      final dir = await WebDavCacheManager._bookDir(bookPath, scopeKey: resolvedScope);
      final target = File(WebDavCacheManager.localFilePath(dir, normalized));
      if (await target.exists()) await target.delete();
      final part = File('${target.path}${WebDavCacheManager._partSuffix}');
      if (await part.exists()) await part.delete();
      final streamPart = File('${target.path}${WebDavCacheManager._streamPartSuffix}');
      if (await streamPart.exists()) await streamPart.delete();

      var remainingCount = 0;
      var totalCount = 0;
      final wrote = await WebDavCacheManager._withManifestLock(dir.path, () async {
        final manifest = await WebDavCacheManager._readManifest(dir);
        if (manifest == null) return true;
        final all = WebDavCacheManager._filesOf(manifest);
        final remaining = <String, Map<String, dynamic>>{};
        for (final entry in all.entries) {
          if (entry.key == normalized) continue;
          final raw = entry.value;
          remaining[entry.key] =
              raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
        }
        final rawExpected = manifest['expected'];
        final expected = rawExpected is List
            ? <String>[
                for (final item in rawExpected)
                  if (item is String && item.isNotEmpty) item,
              ]
            : null;
        final total = manifest['total'];
        remainingCount = remaining.length;
        final tt = total;
        totalCount = tt is int && tt > 0 ? tt : remaining.length;
        final rawName = manifest['bookName'];
        return WebDavCacheManager._writeManifest(
          dir,
          bookPath,
          rawName is String && rawName.isNotEmpty ? rawName : bookPath,
          remaining,
          total is int ? total : null,
          expected: expected,
        );
      });

      if (wrote) {
        WebDavCacheManager._fire(WebDavCacheEvent(
          bookPath: bookPath,
          done: remainingCount,
          total: totalCount,
          finished: true,
          scopeKey: resolvedScope,
        ));
      }
      return wrote;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteCachedEpisode $bookPath/$normalized failed: $e');
      return false;
    }
  }

  /// 删掉一本书的缓存，连同它的下载任务。返回是否真的删干净了。
  ///
  /// 给了 [scopeKey] 只删这本书库名下的（外加没迁走的旧版平铺目录）；
  /// 没给（磁盘视角的调用方/测试）把这本书在各处的目录都清掉。
  static Future<bool> deleteBook(String bookPath, {String? scopeKey}) async {
    // 先停旁路写盘器：正在流播的这本书在删完后的下一个窗口会把目录重建回来。
    await WebDavCacheManager.discardStreamWriter(bookPath, scopeKey);
    WebDavCacheManager._dropQueued(bookPath, scopeKey: scopeKey);
    if (!await _awaitActive(bookPath, scopeKey: scopeKey)) return false;
    WebDavCacheManager._removeProgressFor(bookPath, scopeKey: scopeKey);
    if (scopeKey != null) {
      var ok = await _removeDir(await WebDavCacheManager._bookDir(bookPath, scopeKey: scopeKey));
      try {
        // 迁移没搬走的旧版平铺目录一并清掉。
        final root = await WebDavCacheManager.cacheRoot();
        final legacy = Directory(WebDavCacheManager._join(root.path, WebDavCacheManager.bookDirName(bookPath)));
        if (await legacy.exists()) ok = await _removeDir(legacy) && ok;
      } catch (e) {
        LogUtils.loge('WEBDAV', 'deleteBook legacy dir failed: $e');
        ok = false;
      }
      return ok;
    }
    var ok = true;
    try {
      final root = await WebDavCacheManager.cacheRoot();
      if (await root.exists()) {
        final name = WebDavCacheManager.bookDirName(bookPath);
        await for (final entity in root.list(followLinks: false)) {
          if (entity is! Directory) continue;
          // 旧版平铺目录本身，或各 scope 子目录下的同名书目录。
          if (WebDavCacheManager._baseName(entity.path) == name) {
            ok = await _removeDir(entity) && ok;
            continue;
          }
          final candidate = Directory(WebDavCacheManager._join(entity.path, name));
          if (await candidate.exists()) ok = await _removeDir(candidate) && ok;
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteBook failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 按目录删除（清单损坏、拿不到 bookPath 时用）。管理页的磁盘视角也走这里：
  /// 只删用户点的那一份，同路径在别的书库的缓存和任务都不动。
  static Future<bool> deleteCachedBook(WebDavCachedBook book) async {
    // 先停旁路写盘器：否则删除后下一个写盘窗口会把目录重建、书「复活」。
    await WebDavCacheManager.discardStreamWriter(book.bookPath, book.scopeKey);
    final dirName = WebDavCacheManager._baseName(book.dirPath);
    // 目录在 scope 子目录下时，任务按「同书库 + 同目录名」精确匹配。
    final scopeName = WebDavCacheManager._baseName(Directory(book.dirPath).parent.path);
    final inScope = WebDavCacheManager._isScopeDirName(scopeName);
    for (final job in WebDavCacheManager._queue
        .where((job) =>
            WebDavCacheManager.bookDirName(job.bookPath) == dirName &&
            (!inScope || job.scopeKey == scopeName))
        .toList()) {
      WebDavCacheManager._dropQueued(job.bookPath, scopeKey: job.scopeKey);
    }
    if (!await _awaitActive('', dirName: dirName, scopeKey: inScope ? scopeName : null)) return false;
    return _removeDir(Directory(book.dirPath));
  }

  /// 启动时调用：代数升级 → 清音频缓存并记新版本。封面保留。
  static Future<void> invalidateOnSchemaChange() async {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final stored = prefs.getInt(WebDavCacheManager._cacheSchemaKey);
    if (stored == WebDavCacheManager.cacheSchemaVersion) return;
    if (stored == null) {
      // 第一次引入代数键：存量缓存就是当前格式，只记账不清盘——升级不能
      // 把用户的离线缓存整树清空。
      await prefs.setInt(WebDavCacheManager._cacheSchemaKey, WebDavCacheManager.cacheSchemaVersion);
      return;
    }
    LogUtils.log('WEBDAV', 'cache schema $stored -> ${WebDavCacheManager.cacheSchemaVersion}, clearing audio cache');
    WebDavCacheManager.cancelAllDownloads();
    // 全部旁路写盘器先停并等关闭完成（不然清空后正在流播的书立刻「复活」，
    // 或句柄未释放导致目录删不干净）。
    await WebDavCacheManager._discardAllStreamWriters();
    final active = WebDavCacheManager._active;
    if (active != null) {
      try {
        await active.settled.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      } catch (_) {}
    }
    try {
      // 只清音频缓存（各书库/书目录与根下散文件），封面目录保留——封面与
      // 缓存格式代数无关，重刮要花豆瓣/喜马拉雅配额。
      final root = await WebDavCacheManager.cacheRoot();
      if (await root.exists()) {
        await for (final entity in root.list(followLinks: false)) {
          if (entity is Directory) {
            if (WebDavCacheManager._baseName(entity.path) == WebDavCacheManager._coversDirName) continue;
            await _removeDir(entity);
          } else if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'schema cache clear failed: $e');
    }
    await prefs.setInt(WebDavCacheManager._cacheSchemaKey, WebDavCacheManager.cacheSchemaVersion);
  }

  /// 清空全部缓存（含封面）。返回是否真的删干净了。
  static Future<bool> deleteAll() async {
    WebDavCacheManager.cancelAllDownloads();
    // 全部旁路写盘器先停（不然清空后正在流播的书立刻「复活」）。
    await WebDavCacheManager._discardAllStreamWriters();
    final active = WebDavCacheManager._active;
    if (active != null) {
      try {
        await active.settled.future.timeout(WebDavCacheManager.abortWait);
      } on TimeoutException {
        LogUtils.logw('WEBDAV', 'deleteAll deferred: active download did not settle');
        return false;
      }
    }
    var ok = true;
    try {
      ok = await _removeDir(await WebDavCacheManager.cacheRoot()) && ok;
      ok = await _removeDir(await WebDavCacheManager._coversRoot()) && ok;
      // 根目录已经删掉：下次 cacheRoot() 重建时要把 excludeFromBackup 再做一遍
      // （标志是进程级的，不清掉的话重建出来的缓存不再被排除出 iCloud 备份）。
      WebDavCacheManager._cacheRootPrepared = false;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'deleteAll failed: $e');
      ok = false;
    }
    return ok;
  }

  /// 删掉已经整本听完的书的缓存。
  ///
  /// 特意不在「听完」那一刻删：那时播放器还占着这些文件，删了的话在播放页点重播
  /// 就会报错。改成下次换书或下次启动时再清，[exceptBookPath] 是当前这本。
  ///
  /// 进度和删除都按「这本书自己的书库」来：换服务器后，另一台服务器同路径的书
  /// 不能因为当前书库的进度被误删。旧版平铺目录没有书库身份，不自动删。
  ///
  /// [launch] 为 true 表示冷启动那次：全量扫缓存目录是纯 I/O，12 小时内只做一次；
  /// 换书时的清理不受这个节流限制。
  static Future<void> cleanupFinishedIfEnabled({
    String? exceptBookPath,
    String? exceptScopeKey,
    bool launch = false,
  }) async {
    if (!WebDavPrefs.autoDeleteFinished) return;
    final prefs = SPUtils.prefs;
    if (launch) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = prefs?.getInt(WebDavCacheManager._keyLastCleanupAt) ?? 0;
      if (last > 0 && now - last < const Duration(hours: 12).inMilliseconds) return;
      prefs?.setInt(WebDavCacheManager._keyLastCleanupAt, now);
    }
    try {
      final books = await WebDavCacheManager.listCachedBooks();
      for (final book in books) {
        final path = book.bookPath;
        final scope = book.scopeKey;
        if (path.isEmpty || scope == null) continue;
        if (path == exceptBookPath && (exceptScopeKey == null || scope == exceptScopeKey)) continue;
        final active = WebDavCacheManager._active;
        if (active != null && active.bookPath == path && active.scopeKey == scope) continue;
        if (WebDavCacheManager.isDownloading(path, scopeKey: scope)) continue;
        if (WebDavStore.loadProgress(path, scopeKey: scope)?.isFinished == true) {
          await deleteBook(path, scopeKey: scope);
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cleanupFinished failed: $e');
    }
  }

  /// 测试用：停掉所有任务、清空队列。根目录缓存一并清掉，下次重新取。
  @visibleForTesting
  static Future<void> resetForTesting() async {
    WebDavCacheManager.cancelAllDownloads();
    final active = WebDavCacheManager._active;
    if (active != null) {
      await active.settled.future.timeout(WebDavCacheManager.abortWait, onTimeout: () {});
    }
    WebDavCacheManager._wakeTimer?.cancel();
    WebDavCacheManager._wakeTimer = null;
    // 停掉在册的旁路写盘器并清表：否则上一个用例的写盘器还挂着句柄/在册，
    // 下一个用例删缓存时会被它「复活」或互相串扰。
    await WebDavCacheManager._discardAllStreamWriters();
    WebDavNetwork.status.removeListener(WebDavCacheManager._onNetworkChanged);
    WebDavNetwork.reachabilityRevision.removeListener(WebDavCacheManager._onReachabilityChanged);
    WebDavEnergySaver.powerRevision.removeListener(WebDavCacheManager._onEnergyChanged);
    WebDavCacheManager._listeningNetwork = false;
    WebDavCacheManager._queue.clear();
    WebDavCacheManager._progress.clear();
    WebDavCacheManager._scopeMigrations.clear();
    WebDavCacheManager._manifestLocks.clear();
    WebDavCacheManager._cacheRootPath = null;
    WebDavCacheManager._cacheRootPrepared = false;
    WebDavCacheManager._eventBus = null;
    WebDavCacheManager._playingKey = null;
    WebDavCacheManager._lastLimitCheck = DateTime.fromMillisecondsSinceEpoch(0);
    WebDavCacheManager._enforcingLimit = false;
    WebDavCacheManager.retryDelays = WebDavCacheManager._retryDelays;
    WebDavCacheManager.minFreeReserveBytes = 200 * 1024 * 1024;
    // 全局后台调度器的排队/运行状态也一起清：上一个用例延后的任务不能带进下一个。
    // 测试复位链级联调用调度器的 @visibleForTesting 复位口。
    // ignore: invalid_use_of_visible_for_testing_member
    BackgroundTaskScheduler.instance.resetForTesting();
  }
}
