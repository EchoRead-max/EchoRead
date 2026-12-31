part of 'webdav_playback.dart';

/// 由 webdav_playback.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavPlaybackPlaylist {
  _WebDavPlaybackPlaylist._();


  // ------------------------------------------------------------ 条目判定

  /// 下面几个判定和播放列表的规则都在 webdav_book_files / webdav_sort 里，
  /// 这里留一层同名入口，页面不用关心规则放在哪个文件。
  static String extensionOf(String fileName) => book_files.extensionOf(fileName);

  static bool isAudioEntry(WebDavEntry entry) => book_files.isAudioEntry(entry);

  static bool isPlayableEntry(WebDavEntry entry) => isPlayable(entry, ios: Platform.isIOS);

  static bool isPlayable(WebDavEntry entry, {required bool ios}) =>
      book_files.isPlayableEntry(entry, ios: ios);

  static bool isImageEntry(WebDavEntry entry) {
    if (entry.isCollection) return false;
    // gif/bmp 由引擎原生解码；avif/heic 在支持的系统上可解，解不了由 Image errorBuilder 兜底。
    return const {'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'avif', 'heic'}.contains(extensionOf(entry.name));
  }

  /// 文件名去掉扩展名，用作集名。
  static String displayName(String fileName) => book_files.displayName(fileName);

  /// 目录里能播的音频，保持传入的顺序。
  static List<WebDavEntry> audioFilesOf(List<WebDavEntry> entries) =>
      book_files.audioFilesOf(entries, ios: Platform.isIOS);

  /// 当前播放器里的队列是否和这份清单完全一致（路径和顺序）。
  ///
  /// 只比集数不够：服务器原地替换/改名但数量不变时，按同一个下标 seek
  /// 会把用户点的那一集放到旧队列的另一集上。路径不一致就让调用方重新
  /// play 这份新清单。
  static bool canReuseQueue(String bookPath, List<WebDavEntry> files) {
    if (WebDavPlayback._files.length != files.length) return false;
    for (var i = 0; i < files.length; i++) {
      final current = WebDavPlayback._files[i];
      final incoming = files[i];
      if (current.relPathUnder(bookPath) != incoming.relPathUnder(bookPath) ||
          current.contentLength != incoming.contentLength ||
          current.etag != incoming.etag ||
          current.lastModified != incoming.lastModified) {
        return false;
      }
    }
    return true;
  }

  /// 书目录里的封面：优先叫 cover / folder / front 的图，其次第一张图。
  static WebDavEntry? pickCoverEntry(List<WebDavEntry> entries) {
    WebDavEntry? firstImage;
    for (final entry in entries) {
      if (!isImageEntry(entry)) continue;
      firstImage ??= entry;
      final lower = entry.name.toLowerCase();
      final stem = lower.substring(0, lower.length - extensionOf(lower).length - 1);
      if (stem.startsWith('cover') || stem == 'folder' || stem.startsWith('front')) return entry;
    }
    return firstImage;
  }

  /// 多碟的书里，集名带上碟名（`CD2 / 03`），不然锁屏和队列里全是 `01`。
  static String episodeTitle(WebDavEntry entry, String bookPath) {
    final relPath = entry.relPathUnder(bookPath);
    final slash = relPath.lastIndexOf('/');
    // 文件名里的推广尾巴/规避连字符不该进锁屏和通知：展示前统一清理。
    final name = book_files.cleanAudioTitle(displayName(entry.name));
    return slash < 0 ? name : '${relPath.substring(0, slash)} / $name';
  }

  /// 这本书的完整播放列表（多文件夹的书按文件夹顺序连成一张）。
  ///
  /// 有子文件夹没列出来时抛错：拿一份缺了角的清单去恢复播放，会认错集。
  static Future<book_files.WebDavBookPlaylist> listBookPlaylist(
    WebDavConfig config,
    String bookPath, {
    bool force = false,
  }) async {
    final api = WebDavApi(config);
    final top = await WebDavDirCache.list(api, bookPath, force: force);
    final playlist = await book_files.buildWebDavPlaylist(
      list: (path) => WebDavDirCache.list(api, path, force: force),
      bookPath: bookPath,
      topEntries: top,
      ios: Platform.isIOS,
    );
    if (playlist.failedFolders > 0) throw WebDavException('webdav.err_list'.tr());
    return playlist;
  }

  /// 是否按集号重排这一本书的播放列表（详情页 / 文件夹 / 缓存页 / 续播统一口径）。
  static bool shouldSortEpisodes(String bookPath, {required String scopeKey}) =>
      WebDavPrefs.episodeSortOf(bookPath, scopeKey: scopeKey);

  /// 按统一口径对播放列表应用集号排序。
  static List<WebDavEntry> applyEpisodeSort(
    String bookPath,
    List<WebDavEntry> files, {
    required String scopeKey,
    List<book_files.WebDavBookGroup>? groups,
  }) =>
      shouldSortEpisodes(bookPath, scopeKey: scopeKey)
          ? resortFilesByEpisode(files, groups)
          : files;

  /// 全 App 唯一的播放列表构造入口：书架详情 / 继续收听 / 文件夹模式 / 缓存管理页
  /// 都从这里取清单，保证同一目录从任意入口进入时「全集范围 + 集序」完全一致。
  ///
  /// 在线用 [listBookPlaylist]（跨子目录合并）；离线/服务器不可达时退回磁盘上
  /// 已缓存的逐集清单（顺序与在线一致）并标记 partial=true。
  static Future<({List<WebDavEntry> files, bool partial})> loadPlaylist(
    WebDavConfig config,
    String bookPath, {
    bool force = false,
  }) async {
    final scopeKey = WebDavApi(config).scopeKey;
    try {
      final playlist = await listBookPlaylist(config, bookPath, force: force).timeout(WebDavPlayback._listTimeout);
      return (
        files: applyEpisodeSort(bookPath, playlist.files, scopeKey: scopeKey, groups: playlist.groups),
        partial: !playlist.complete,
      );
    } catch (e) {
      final cached = await WebDavCacheManager.loadCachedEntries(bookPath, scopeKey: scopeKey);
      if (cached.isEmpty) rethrow;
      return (
        files: applyEpisodeSort(bookPath, cached, scopeKey: scopeKey),
        partial: true,
      );
    }
  }
}
