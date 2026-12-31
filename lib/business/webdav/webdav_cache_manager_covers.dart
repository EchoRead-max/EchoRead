part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheCovers {
  _WebDavCacheCovers._();


  // ---------------------------------------------------------------- 封面

  static Future<Directory> _coversRoot() async {
    await WebDavCacheManager.cacheRoot(); // 确保应用缓存目录已经解析过
    return Directory(WebDavCacheManager._join(WebDavCacheManager._cacheRootPath!, WebDavCacheManager._coversDirName));
  }

  /// 封面缓存按书库分目录：两台服务器都有 /Books/封面.jpg 时各存各的。
  static Future<Directory> _coversScopeDir({String? scopeKey}) async {
    final root = await _coversRoot();
    final scope = scopeKey ?? WebDavStore.currentScopeKey;
    return scope.isEmpty ? root : Directory(WebDavCacheManager._join(root.path, scope));
  }

  /// 封面缓存文件名（scope 目录内，按 URL 路径哈希）。
  static String _coverFileName(String hrefPath) => '${WebDavApi.djb2Hex(hrefPath)}.img';

  /// 已经存到本地的封面文件；没有返回 null。
  ///
  /// [scopeKey] 不传时用当前配置的书库；旧版本平铺的封面文件首次访问时搬进
  /// 当前书库目录。
  static Future<File?> cachedCoverFile(String hrefPath, {String? scopeKey}) async {
    try {
      final root = await _coversRoot();
      final scope = scopeKey ?? WebDavStore.currentScopeKey;
      final dir = scope.isEmpty ? root : Directory(WebDavCacheManager._join(root.path, scope));
      final name = _coverFileName(hrefPath);
      final target = File(WebDavCacheManager._join(dir.path, name));
      if (await target.exists()) return target;
      if (scope.isEmpty) return null;

      // 上一个版本把 scope 拼在文件名里平铺在 covers 根下：搬到新布局。
      final legacyScoped = File(WebDavCacheManager._join(root.path, '${scope}_$name'));
      if (await legacyScoped.exists()) {
        try {
          if (!await dir.exists()) await dir.create(recursive: true);
          await legacyScoped.rename(target.path);
          return target;
        } catch (_) {
          return legacyScoped;
        }
      }
      // 更早的版本没有书库前缀：只在当前书库下搬一次。
      final legacy = File(WebDavCacheManager._join(root.path, name));
      if (!await legacy.exists()) return null;
      try {
        if (!await dir.exists()) await dir.create(recursive: true);
        await legacy.rename(target.path);
        return target;
      } catch (_) {
        return legacy;
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cachedCoverFile failed: $e');
      return null;
    }
  }

  /// 把封面图存到本地，下次打开书架不用再去服务器取。
  static Future<File?> saveCoverBytes(String hrefPath, Uint8List bytes, {String? scopeKey}) async {
    try {
      final scope = scopeKey ?? WebDavStore.currentScopeKey;
      final dir = await _coversScopeDir(scopeKey: scope);
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File(WebDavCacheManager._join(dir.path, _coverFileName(hrefPath)));
      await file.writeAsBytes(bytes, flush: true);
      final root = await _coversRoot();
      // 旧布局的两份文件（scope 前缀 / 无前缀）都不再读，清掉免得占空间、串读。
      final legacyScoped = File(WebDavCacheManager._join(root.path, '${scope}_${_coverFileName(hrefPath)}'));
      if (legacyScoped.path != file.path && await legacyScoped.exists()) await legacyScoped.delete();
      final legacy = File(WebDavCacheManager._join(root.path, _coverFileName(hrefPath)));
      if (scope.isNotEmpty && await legacy.exists()) await legacy.delete();
      return file;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'saveCoverBytes failed: $e');
      return null;
    }
  }
}
