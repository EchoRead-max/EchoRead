part of 'webdav_book_detail_page.dart';

/// 由 webdav_book_detail_page.dart 拆出的 _WebDavBookDetailPageState 实现分组（同一 library 的 part）。
extension _BookDetailMeta on _WebDavBookDetailPageState {


  // ---------------------------------------------------------------- 刮削

  bool get _hasSavedMeta => WebDavMetadata.load(widget.bookPath) != null;

  /// 打开书时自动刮一次：还没匹配过的书，按认出来的书名去豆瓣找，书名和作者都对得上的
  /// 那条直接用上（封面、出版年、简介）。书名带着「第一部」这类卷号、整名搜不到的，
  /// 去掉卷号再搜一次；豆瓣没有（多半是有声书才有的名字）就去喜马拉雅找同名专辑，
  /// 只补封面和简介。都对不上就不动，留给用户自己挑，下次打开也不再搜。
  Future<void> _autoMatch() async {
    if (_hasSavedMeta || WebDavMetadata.autoChecked(widget.bookPath)) return;
    // 隐私模式下不把书名自动发给第三方检索（服务端日志会记下查询词）；
    // 用户在匹配面板里手动搜=明确同意，不受此门限制。
    if (WebDavPrefs.privacyMode) return;
    final generation = _loadGeneration;
    final folderMeta = WebDavMetadata.display(widget.bookPath, widget.bookName);
    try {
      final result = await WebDavMetadata.autoMatchAny(widget.bookName);
      if (!mounted || generation != _loadGeneration) return;
      final hit = result.hit;
      if (hit != null) {
        // 这期间用户自己挑过了就以用户的为准。
        if (_hasSavedMeta) return;
        var meta = WebDavMetadata.fromDouban(hit, fallback: folderMeta);
        // 书名写法不一样的（放宽一级才对上：目录叫「第二部」，豆瓣那条是整部书的条目）：
        // 封面、作者、简介用豆瓣的，书名仍叫目录里的名字——不然「第二部」「第三部」
        // 在书架上会变成同一个名字。
        if (!WebDavMetadata.sameTitle(hit.title, folderMeta.title)) meta = meta.copyWith(title: folderMeta.title);
        await _applyMeta(meta, hit.subjectId, quiet: true);
        return;
      }
      final album = result.album;
      // 喜马拉雅命中：换封面补简介（百科词条同时命中时补简介——专辑常缺完整简介）。
      if (album != null) {
        // 这期间用户自己挑过了就以用户的为准。
        if (_hasSavedMeta) return;
        var meta = await WebDavMetadata.fromXimalaya(album, fallback: folderMeta);
        final baike = result.baike;
        // 百科词条：专辑缺完整简介/封面时用词条补。
        if (baike != null) {
          if (meta.description.trim().isEmpty && baike.abstract.isNotEmpty) {
            meta = meta.copyWith(description: baike.abstract);
          }
          if (meta.coverUrl.trim().isEmpty && baike.photoUrl.isNotEmpty) {
            meta = meta.copyWith(coverUrl: baike.photoUrl);
          }
        }
        if (!mounted || generation != _loadGeneration || _hasSavedMeta) return;
        WebDavMetadata.save(widget.bookPath, meta);
        _applyState(() => _meta = meta);
        return;
      }
      // 苹果播客命中（有声书常以播客上架）：封面/简介/作者。
      final podcast = result.podcast;
      if (podcast != null) {
        if (_hasSavedMeta) return;
        final meta = folderMeta.copyWith(
          description: folderMeta.description.trim().isEmpty ? 'Apple 播客：${podcast.title}' : folderMeta.description,
          coverUrl: podcast.bigArtworkUrl,
        );
        if (!mounted || generation != _loadGeneration || _hasSavedMeta) return;
        WebDavMetadata.save(widget.bookPath, meta);
        _applyState(() => _meta = meta);
        return;
      }
      // 全部源都没命中：矢量书封兜底（本地生成，无网络，用户可自定义覆盖）。
      if (!result.failed) {
        WebDavMetadata.markAutoChecked(widget.bookPath);
        await _applyVectorCover();
      }
      return;
    } catch (_) {
      // 兜底：断网、解析异常等。不记 autoChecked，下次打开再试。
    }
  }

  /// 全链未命中时的矢量书封兜底：按书名生成一张本地封面（标记为自动矢量图）。
  ///
  /// 书目录里本来就有封面图（cover.jpg / 内嵌封面）或用户已自选封面时不生成：
  /// 自动矢量图只是美化的占位，绝不能把服务器上真正的封面或用户自选封面盖掉。
  Future<void> _applyVectorCover() async {
    try {
      if (_hasSavedMeta) return;
      // 用户自己挑过封面（非自动矢量图）绝不覆盖。
      final userCustom = await WebDavStore.loadCustomCover(widget.bookPath, scopeKey: _scopeKey);
      if (userCustom != null &&
          !WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey)) {
        return;
      }
      if (_hasSavedMeta || !mounted) return;
      // 先再核一遍书目录有没有封面文件：之前缓存的 noCover 可能是旧的或格式没认出来。
      try {
        final top = await WebDavDirCache.list(WebDavApi(widget.config), widget.bookPath);
        if (!mounted) return;
        final dirCover = WebDavPlayback.pickCoverEntry(top);
        if (dirCover != null) {
          WebDavStore.saveCoverHref(widget.bookPath, dirCover.hrefPath, scopeKey: _scopeKey);
          if (mounted) _applyState(() {});
          return;
        }
      } catch (_) {
        // 列目录失败不挡兜底；下面还有 coverHref 检查。
      }
      final href = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
      if (href != null && href.isNotEmpty && href != WebDavStore.noCover) return;
      final file = await WebDavVectorCover.generate(widget.bookName);
      if (file == null) return;
      try {
        // 生成期间用户可能已经自己挑了封面/元数据：以用户的为准。
        if (_hasSavedMeta || !mounted) return;
        if (WebDavStore.isAutoCustomCover(widget.bookPath, scopeKey: _scopeKey) == false) {
          final latestCustom = await WebDavStore.loadCustomCover(widget.bookPath, scopeKey: _scopeKey);
          if (latestCustom != null) return;
        }
        final latestHref = WebDavStore.loadCoverHref(widget.bookPath, scopeKey: _scopeKey);
        if (latestHref != null && latestHref.isNotEmpty && latestHref != WebDavStore.noCover) return;
        await WebDavStore.saveCustomCover(
          widget.bookPath,
          file.path,
          scopeKey: _scopeKey,
          autoGenerated: true,
        );
        if (mounted) _applyState(() {});
      } finally {
        // 生成器建的是临时目录：saveCustomCover 已复制走，原件要清掉。
        try {
          await file.parent.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }
}
