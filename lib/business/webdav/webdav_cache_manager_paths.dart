part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCachePaths {
  _WebDavCachePaths._();


  // ---------------------------------------------------------------- 路径

  static String _join(String dir, String name) => '$dir${Platform.pathSeparator}$name';

  static String _baseName(String path) {
    final index = path.lastIndexOf(Platform.pathSeparator);
    return index < 0 ? path : path.substring(index + 1);
  }

  /// 缓存根目录：放在持久目录（Application Support / files），系统清理临时
  /// 文件时不会把手动下载的整本书一起回收；旧版 Caches 目录一次性迁移过来。
  static Future<Directory> cacheRoot() async {
    var rootPath = WebDavCacheManager._cacheRootPath;
    if (rootPath == null) {
      if (WebDavCacheManager.cacheRootOverride != null) {
        rootPath = WebDavCacheManager.cacheRootOverride;
      } else {
        final support = await getApplicationSupportDirectory();
        await _migrateLegacyCache(support);
        rootPath = support.path;
      }
      WebDavCacheManager._cacheRootPath = rootPath;
    }
    final dir = Directory(_join(rootPath!, 'webdav_cache'));
    if (!await dir.exists()) {
      try {
        await dir.create(recursive: true);
      } catch (e) {
        // 建目录失败留给调用方按正常错误处理，下次再试。
        LogUtils.loge('WEBDAV', 'prepare cache root failed: $e');
      }
    }
    if (!WebDavCacheManager._cacheRootPrepared) {
      if (WebDavCacheManager.cacheRootOverride == null) {
        // 只把可再生的缓存目录排除出 iCloud 备份，不再整份排除
        // Application Support——以后放进去的用户数据还得备份。
        await StorageSpace.excludeFromBackup(dir.path);
        await StorageSpace.excludeFromBackup(_join(rootPath, WebDavCacheManager._coversDirName));
      }
      WebDavCacheManager._cacheRootPrepared = true;
    }
    return dir;
  }

  /// 把旧版 Caches 下的缓存/封面搬到持久目录（目标已存在就保持现状）。
  static Future<void> _migrateLegacyCache(Directory support) async {
    try {
      final legacyBase = await getApplicationCacheDirectory();
      if (legacyBase.path == support.path) return;
      await _moveDirIfMissing(
        Directory(_join(legacyBase.path, 'webdav_cache')),
        Directory(_join(support.path, 'webdav_cache')),
      );
      await _moveDirIfMissing(
        Directory(_join(legacyBase.path, WebDavCacheManager._coversDirName)),
        Directory(_join(support.path, WebDavCacheManager._coversDirName)),
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cache migrate failed: $e');
    }
  }

  static Future<void> _moveDirIfMissing(Directory from, Directory to) async {
    try {
      if (await to.exists() || !await from.exists()) return;
      try {
        await from.rename(to.path);
      } catch (_) {
        // 跨卷或被占用：逐文件复制后删旧目录。
        await _copyDir(from, to);
        try {
          await from.delete(recursive: true);
        } catch (_) {}
      }
      LogUtils.log('WEBDAV', 'migrated ${from.path} -> ${to.path}');
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate ${from.path} failed: $e');
    }
  }

  static Future<void> _copyDir(Directory from, Directory to) async {
    await to.create(recursive: true);
    await for (final entity in from.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = entity.path.substring(from.path.length + 1);
      final target = File(_join(to.path, rel));
      await target.parent.create(recursive: true);
      await entity.copy(target.path);
    }
  }


  /// 缓存目录名：稳定（djb2）、可读、不含路径非法字符。
  static String bookDirName(String bookPath) {
    var name = WebDavHref.nameOf(bookPath)
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f]'), '_')
        .trim();
    if (name.isEmpty || name == '.' || name == '..') name = 'book';
    if (name.length > 24) {
      // 别把代理对（emoji 等）从中间切开，否则落盘会报非法文件名。
      final unit = name.codeUnitAt(23);
      final cut = unit >= 0xD800 && unit <= 0xDBFF ? 23 : 24;
      name = name.substring(0, cut);
    }
    return '${WebDavApi.djb2Hex(bookPath)}_$name';
  }

  /// 下载/删除用的目标目录。给了 [scopeKey] 落在当前书库的 scope 子目录下
  /// （先把旧版平铺目录迁进来再解析）；没给则按旧版平铺布局解析。
  static Future<Directory> _bookDir(String bookPath, {String? scopeKey}) async {
    final root = await cacheRoot();
    if (scopeKey == null) return Directory(_join(root.path, bookDirName(bookPath)));
    await _ensureScopeMigrated(scopeKey);
    return Directory(_join(_join(root.path, scopeKey), bookDirName(bookPath)));
  }

  /// 目录名是不是书库隔离键：scopeKey 是 8 位十六进制、不含下划线；书目录名
  /// 恒为 `<hash>_<名字>`（带下划线），凭这个区分新旧两种布局。
  static bool _isScopeDirName(String name) => RegExp(r'^[0-9a-f]+$').hasMatch(name);

  /// 首次以某份配置访问缓存时，把旧版平铺在根下的书目录整体搬进这本书库的
  /// 子目录（旧目录兼容迁移）。搬不动的留在原地并记日志，磁盘视角照常列出，
  /// 下次启动再试。
  static Future<void> _ensureScopeMigrated(String scopeKey) {
    return WebDavCacheManager._scopeMigrations.putIfAbsent(scopeKey, () => _migrateLegacyDirs(scopeKey));
  }

  static Future<void> _migrateLegacyDirs(String scopeKey) async {
    try {
      final root = await cacheRoot();
      if (!await root.exists()) return;
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final name = _baseName(entity.path);
        // 别的书库的 scope 目录和封面目录不动。
        if (_isScopeDirName(name) || name == WebDavCacheManager._coversDirName) continue;
        try {
          final target = Directory(_join(_join(root.path, scopeKey), name));
          if (!await target.parent.exists()) await target.parent.create(recursive: true);
          await entity.rename(target.path);
          LogUtils.log('WEBDAV', 'migrated legacy cache dir "$name" into scope $scopeKey');
        } catch (e) {
          // 移动失败：留在原地（还能被磁盘视角列出来），下次再试。
          LogUtils.loge('WEBDAV', 'migrate legacy cache dir "$name" failed: $e');
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'migrate legacy cache dirs failed: $e');
    }
  }

  /// 这本书的缓存目录。
  ///
  /// 给了 [scopeKey] 只认当前书库名下的（另加旧版平铺目录兜底——迁移没搬动的
  /// 单服务器时代存量数据）；别的书库的同名缓存绝不串过来用。
  /// 没给 scope（磁盘视角的调用方/测试）：先看旧版平铺，再扫各 scope 子目录。
  static Future<Directory?> existingBookDir(String bookPath, {String? scopeKey}) async {
    try {
      final root = await cacheRoot();
      final name = bookDirName(bookPath);
      if (scopeKey != null) {
        await _ensureScopeMigrated(scopeKey);
        final scoped = Directory(_join(_join(root.path, scopeKey), name));
        if (await scoped.exists()) return scoped;
        final legacy = Directory(_join(root.path, name));
        if (await legacy.exists()) return legacy;
        return null;
      }
      final legacy = Directory(_join(root.path, name));
      if (await legacy.exists()) return legacy;
      if (!await root.exists()) return null;
      final scopes = <Directory>[];
      await for (final entity in root.list(followLinks: false)) {
        if (entity is Directory && _isScopeDirName(_baseName(entity.path))) scopes.add(entity);
      }
      scopes.sort((a, b) => a.path.compareTo(b.path));
      for (final scope in scopes) {
        final candidate = Directory(_join(scope.path, name));
        if (await candidate.exists()) return candidate;
      }
      return null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'existingBookDir failed: $e');
      return null;
    }
  }

  /// 相对路径里的一段能不能原样落盘。只有 NUL、`.`、`..` 和超长名字要处理。
  static String _safeSegment(String segment) {
    var name = segment.replaceAll('\x00', '_');
    if (name == '.' || name == '..') name = '_$name';
    if (utf8.encode(name).length > WebDavCacheManager._maxSegmentBytes) {
      final buffer = StringBuffer();
      var bytes = 0;
      for (final rune in name.runes) {
        final width = utf8.encode(String.fromCharCode(rune)).length;
        if (bytes + width > WebDavCacheManager._maxSegmentBytes - 12) break;
        buffer.writeCharCode(rune);
        bytes += width;
      }
      // 接一段原名的哈希，截短后不会和别的长名字撞车。
      name = '$buffer~${WebDavApi.djb2Hex(segment)}';
    }
    return name;
  }

  /// 本地缓存文件路径（书目录 + 相对路径，子文件夹原样保留）。
  static String localFilePath(Directory bookDir, String relPath) {
    final segments = relPath
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .map(_safeSegment)
        .toList();
    if (segments.isEmpty) return _join(bookDir.path, '_');
    return _join(bookDir.path, segments.join(Platform.pathSeparator));
  }

  /// 目录里已经缓存完整的文件：相对书目录的路径 → 字节数。不含清单和残片。
  static Future<Map<String, int>> cachedFilesIn(Directory dir) async {
    return (await WebDavCacheManager._scan(dir)).files;
  }
}
