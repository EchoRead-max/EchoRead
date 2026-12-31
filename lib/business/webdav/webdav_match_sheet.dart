import 'dart:async';
import 'dart:io';

import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_cover_sync.dart';
import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:echoread/business/webdav/webdav_apple.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/webdav/webdav_ximalaya.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

/// 「匹配元数据」面板：按书名搜封面 / 作者 / 简介——豆瓣给的是纸质书，喜马拉雅
/// 给的是有声书专辑；也可以直接用文件夹名里认出来的信息，或者手动填书名和作者。
class WebDavMatchSheet extends StatefulWidget {
  const WebDavMatchSheet({
    super.key,
    required this.bookPath,
    required this.bookName,
    required this.hasSaved,
    required this.onSaved,
    required this.onCleared,
    this.onCoverChanged,
    this.bookSearch,
    this.albumSearch,
    this.podcastSearch,
    this.introSearch,
  });

  final String bookPath;
  final String bookName;

  /// 之前匹配/保存过：面板里给「清除」入口，也不再显示文件夹名识别的那张卡。
  final bool hasSaved;

  /// 第二个参数是豆瓣的条目号：有就表示还要另外去取简介（喜马拉雅专辑的简介
  /// 已经在面板里取全了，传 null）。
  final void Function(WebDavMeta meta, String? subjectId) onSaved;
  final VoidCallback onCleared;

  /// 用户选了自定义封面后回调（父页面刷新封面显示）。
  final VoidCallback? onCoverChanged;

  /// 测试用：换掉联网搜索（面板一打开就会搜）。不传走豆瓣 / 喜马拉雅 / Apple。
  final Future<List<DoubanBook>> Function(String keyword)? bookSearch;
  final Future<List<XimalayaAlbum>> Function(String keyword)? albumSearch;
  final Future<List<ApplePodcast>> Function(String keyword)? podcastSearch;
  final Future<String> Function(String albumId)? introSearch;

  @override
  State<WebDavMatchSheet> createState() => _WebDavMatchSheetState();
}

class _WebDavMatchSheetState extends State<WebDavMatchSheet> {
  late final WebDavMeta _current = WebDavMetadata.display(widget.bookPath, widget.bookName);
  late final WebDavMeta? _guessed = widget.hasSaved ? null : WebDavMetadata.guessFromName(widget.bookName);

  late final TextEditingController _keyword = TextEditingController(text: _current.title);
  late final TextEditingController _author = TextEditingController(text: _current.author);

  bool _searching = false;
  bool _failed = false;
  bool _pickingCover = false;
  List<DoubanBook> _results = const [];

  /// 喜马拉雅的专辑，排在豆瓣结果后面。
  List<XimalayaAlbum> _albums = const [];
  List<ApplePodcast> _podcasts = const [];

  /// 正在取简介的专辑（点了它的那一行）：同时只取一个。
  String? _pickingAlbum;
  int _searchId = 0;

  /// 从相册选一张图当这本书的封面（存在本机 Documents，优先级高于联网刮削）。
  Future<void> _pickCustomCover() async {
    if (_pickingCover) return;
    setState(() => _pickingCover = true);
    try {
      final picked = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 1600, imageQuality: 92);
      if (picked == null) return;
      final saved = await WebDavStore.saveCustomCover(widget.bookPath, picked.path);
      if (!mounted) return;
      if (saved == null) {
        ToastUtils.showError(context, 'webdav.cover_save_failed'.tr());
        return;
      }
      ToastUtils.showSuccess(context, 'webdav.cover_custom_saved'.tr());
      widget.onCoverChanged?.call();
      // 用户主动换的封面：立即同步到书目录（可替换本功能写入的 cover.jpg）。
      final config = WebDavStore.loadConfig();
      if (config != null) {
        try {
          final bytes = await File(saved).readAsBytes();
          unawaited(WebDavCoverSync.syncBytes(
            config: config,
            bookPath: widget.bookPath,
            bytes: bytes,
            explicitUserAction: true,
          ));
        } catch (_) {}
      }
    } catch (_) {
      if (mounted) ToastUtils.showError(context, 'webdav.cover_save_failed'.tr());
    } finally {
      if (mounted) setState(() => _pickingCover = false);
    }
  }

  @override
  void initState() {
    super.initState();
    // 打开就按当前书名搜一次；书名是空的就不白跑一趟。
    if (_current.title.trim().isNotEmpty) unawaited(_search());
  }

  @override
  void dispose() {
    _keyword.dispose();
    _author.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty || _searching) return;
    final id = ++_searchId;
    setState(() {
      _searching = true;
      _failed = false;
    });
    // 豆瓣和喜马拉雅同时搜：一边失败不影响另一边的结果，两边都失败才算失败。
    final books = WebDavMetadata.search(keyword, lookup: widget.bookSearch);
    final albums = WebDavMetadata.searchAlbums(keyword, lookup: widget.albumSearch);
    final podcasts = WebDavMetadata.searchPodcasts(keyword, lookup: widget.podcastSearch);
    var failed = 0;
    List<DoubanBook> foundBooks = const [];
    List<XimalayaAlbum> foundAlbums = const [];
    List<ApplePodcast> foundPodcasts = const [];
    try {
      foundBooks = await books;
    } catch (_) {
      failed++;
    }
    try {
      foundAlbums = await albums;
    } catch (_) {
      failed++;
    }
    try {
      foundPodcasts = await podcasts;
    } catch (_) {
      failed++;
    }
    if (!mounted || id != _searchId) return;
    setState(() {
      _searching = false;
      // 只有一个源失败、其他源明确为空时，不能报「没搜到」——失败那个源里可能
      // 正好有这本书，应该让用户看到失败并重试。全部失败才是彻底失败。
      _failed = failed > 0 && foundBooks.isEmpty && foundAlbums.isEmpty && foundPodcasts.isEmpty;
      _results = foundBooks;
      _albums = foundAlbums;
      _podcasts = foundPodcasts;
    });
  }

  void _save(WebDavMeta meta, String? subjectId) {
    widget.onSaved(meta, subjectId);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final guessed = _guessed;
    return Padding(
      // 弹层跟着键盘上移，输入框不被挡住。
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSheetHeader('webdav.match_title'.tr(), subtitle: 'webdav.match_hint'.tr()),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 0),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _keyword,
                      textInputAction: TextInputAction.search,
                      onSubmitted: (_) => unawaited(_search()),
                      style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(context)),
                      decoration: _inputDecoration(context, 'webdav.match_keyword'.tr()),
                    ),
                  ),
                  IconButton(
                    tooltip: 'webdav.match_search'.tr(),
                    onPressed: _searching ? null : () => unawaited(_search()),
                    icon: const Icon(Icons.search_rounded),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 4),
              child: TextField(
                controller: _author,
                style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(context)),
                decoration: _inputDecoration(context, 'webdav.match_author'.tr()),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (guessed != null)
                    ActionChip(
                      avatar: const Icon(Icons.folder_rounded, size: 16),
                      label: Text('webdav.match_use_name'.tr()),
                      onPressed: () => _save(
                        guessed.copyWith(coverUrl: _current.coverUrl),
                        null,
                      ),
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.edit_outlined, size: 16),
                    label: Text('webdav.match_manual_save'.tr()),
                    onPressed: () => _save(_manualMeta(), null),
                  ),
                  ActionChip(
                    avatar: const Icon(Icons.image_outlined, size: 16),
                    label: Text('webdav.cover_custom'.tr()),
                    onPressed: _pickingCover ? null : () => unawaited(_pickCustomCover()),
                  ),
                ],
              ),
            ),
            if (guessed != null &&
                (guessed.author.isNotEmpty || guessed.narrator.isNotEmpty))
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                child: Text(
                  [
                    'webdav.match_from_name'.tr(),
                    if (guessed.author.isNotEmpty) guessed.author,
                    if (guessed.narrator.isNotEmpty) '${'webdav.narrator'.tr()} ${guessed.narrator}',
                  ].join(' · '),
                  style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                ),
              ),
            const SizedBox(height: 8),
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380, minHeight: 120),
                child: _buildResults(context),
              ),
            ),
            if (widget.hasSaved)
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                leading: Icon(Icons.delete_outline_rounded, color: AppUi.danger(context)),
                title: Text(
                  'webdav.match_clear'.tr(),
                  style: TextStyle(fontSize: 14.5, color: AppUi.danger(context)),
                ),
                onTap: () {
                  widget.onCleared();
                  Navigator.of(context).pop();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 没有联网结果时用输入框里的书名和作者。
  WebDavMeta _manualMeta() => WebDavMeta(
        title: _keyword.text.trim().isEmpty ? _current.title : _keyword.text.trim(),
        author: _author.text.trim(),
        description: _current.description,
        coverUrl: _current.coverUrl,
        narrator: _current.narrator,
        year: _current.year,
        genres: _current.genres,
      );

  InputDecoration _inputDecoration(BuildContext context, String hint) => InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: TextStyle(fontSize: 13.5, color: AppUi.textTertiary(context)),
        filled: true,
        fillColor: AppUi.fillColor(context),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      );

  Widget _buildResults(BuildContext context) {
    if (_searching) {
      return const Center(child: AppLoadingIndicator());
    }
    if (_failed) {
      return _message(context, 'webdav.match_failed'.tr(), icon: Icons.cloud_off_outlined);
    }
    if (_results.isEmpty && _albums.isEmpty && _podcasts.isEmpty) {
      return _message(context, 'webdav.match_empty'.tr(), icon: Icons.search_off_rounded);
    }
    // 豆瓣的排前面，喜马拉雅专辑跟在一行小标题后面，Apple 播客再跟一段。
    final albumsHeader = _albums.isNotEmpty;
    final podcastsStart = _results.length + (albumsHeader ? 1 : 0) + _albums.length;
    final podcastsHeader = _podcasts.isNotEmpty ? podcastsStart : -1;
    final total = _results.length + (albumsHeader ? 1 : 0) + _albums.length + (podcastsHeader >= 0 ? 1 : 0) + _podcasts.length;
    String? headerAt(int index) {
      if (albumsHeader && index == _results.length) return 'webdav.match_albums';
      if (podcastsHeader >= 0 && index == podcastsStart) return 'webdav.match_podcasts';
      return null;
    }
    return ListView.builder(
      shrinkWrap: true,
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      itemCount: total,
      itemBuilder: (context, index) {
        if (index < _results.length) return _buildCandidateRow(context, _results[index]);
        final header = headerAt(index);
        if (header != null) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 2),
            child: Text(
              header.tr(),
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textSecondary(context)),
            ),
          );
        }
        final podcastIndex = podcastsHeader >= 0 && index > podcastsStart ? index - podcastsStart - 1 : -1;
        if (podcastIndex >= 0 && podcastIndex < _podcasts.length) {
          return _buildPodcastRow(context, _podcasts[podcastIndex]);
        }
        final albumIndex = index - _results.length - (albumsHeader ? 1 : 0);
        if (albumIndex >= 0 && albumIndex < _albums.length) {
          return _buildAlbumRow(context, _albums[albumIndex]);
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _buildPodcastRow(BuildContext context, ApplePodcast podcast) {
    return ListTile(
      key: ValueKey<String>('match_podcast_${podcast.trackId}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: 48,
          height: 64,
          child: podcast.bigArtworkUrl.isEmpty
              ? const CoverPlaceholder(iconSize: 20)
              : Image.network(
                  podcast.bigArtworkUrl,
                  cacheWidth: 192,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                ),
        ),
      ),
      title: Text(
        podcast.title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
      ),
      subtitle: podcast.author.isEmpty
          ? null
          : Text(
              podcast.author,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
            ),
      trailing: Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
      onTap: () {
        // 苹果播客：封面/作者直接用，简介走通用兜底（播客没有章节结构可拉）。
        _save(WebDavMetadata.fromApple(podcast, fallback: _current), null);
      },
    );
  }

  Widget _message(BuildContext context, String text, {required IconData icon}) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28, color: AppUi.textTertiary(context)),
            const SizedBox(height: 8),
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.5, color: AppUi.textSecondary(context)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCandidateRow(BuildContext context, DoubanBook book) {
    final cover = book.coverUrl;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: 48,
          height: 64,
          child: cover.isEmpty
              ? const CoverPlaceholder(iconSize: 20)
              : Image.network(
                  cover,
                  headers: WebDavMetadata.coverHeaders(cover),
                  // 48x64 的小缩略图，不按原图解码。
                  cacheWidth: 192,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                ),
        ),
      ),
      title: Text(
        book.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
      ),
      subtitle: Text(
        [book.author, book.year].where((part) => part.isNotEmpty).join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
      ),
      trailing: Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
      onTap: () {
        final meta = WebDavMetadata.fromDouban(book, fallback: _current);
        // 输入框里手填过作者的话以手填的为准（豆瓣这条的作者未必是有声书作者）。
        final typed = _author.text.trim();
        _save(typed.isEmpty ? meta : meta.copyWith(author: typed), book.subjectId);
      },
    );
  }

  /// 挑了一个专辑：先把完整简介取回来再保存（行尾转个圈；取不到就用搜索结果里那段）。
  Future<void> _pickAlbum(XimalayaAlbum album) async {
    if (_pickingAlbum != null) return;
    setState(() => _pickingAlbum = album.albumId);
    try {
      final meta = await WebDavMetadata.fromXimalaya(
        album,
        fallback: _current,
        withNarrator: true,
        fetchIntro: widget.introSearch,
      );
      if (!mounted) return;
      // 专辑标题带着一堆宣传词，不当书名：用输入框里的；作者以手填的为准。
      final typedTitle = _keyword.text.trim();
      final typedAuthor = _author.text.trim();
      _save(
        meta.copyWith(
          title: typedTitle.isEmpty ? _current.title : typedTitle,
          author: typedAuthor.isEmpty ? meta.author : typedAuthor,
        ),
        null,
      );
    } catch (_) {
      // 这个方法是被 unawaited 调用的：异常漏出去就是未捕获的异步错误，用户只看到
      // 行尾的圈收起、什么都没保存。给一句提示。
      if (mounted) ToastUtils.showError(context, 'webdav.match_failed'.tr());
    } finally {
      if (mounted) setState(() => _pickingAlbum = null);
    }
  }

  Widget _buildAlbumRow(BuildContext context, XimalayaAlbum album) {
    final cover = album.coverUrl;
    final picking = _pickingAlbum == album.albumId;
    return ListTile(
      key: ValueKey<String>('match_album_${album.albumId}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: 48,
          height: 64,
          child: cover.isEmpty
              ? const CoverPlaceholder(iconSize: 20)
              : Image.network(
                  cover,
                  headers: WebDavMetadata.coverHeaders(cover),
                  cacheWidth: 192,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                ),
        ),
      ),
      title: Text(
        album.title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
      ),
      subtitle: Text(
        [
          if (album.anchor.isNotEmpty) 'webdav.album_anchor'.tr(namedArgs: {'name': album.anchor}),
          if (album.tracks > 0) 'webdav.album_tracks'.tr(namedArgs: {'n': '${album.tracks}'}),
          album.finished ? 'webdav.album_finished'.tr() : 'webdav.album_ongoing'.tr(),
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
      ),
      trailing: picking
          ? const AppLoadingIndicator(size: 18, strokeWidth: 2)
          : Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
      onTap: picking ? null : () => unawaited(_pickAlbum(album)),
    );
  }
}
