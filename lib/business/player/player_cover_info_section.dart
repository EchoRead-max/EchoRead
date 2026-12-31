import 'package:echoread/business/webdav/webdav_book_files.dart' show cleanAudioTitle;
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 这一集的名字；没有在播的内容时给一句占位。
String playerTrackName(MediaItem? item) {
  final raw = item?.title.trim() ?? '';
  if (raw.isEmpty) return 'fallback.no_playing_content'.tr();
  return cleanTrackTitle(raw);
}

/// 播放页展示用的单集标题：去扩展名和推广尾巴，合并中文之间的规避连字符。
/// 清理规则与 WebDAV/百度 MediaItem 标题共用 [cleanAudioTitle]，锁屏与播放页一致。
String cleanTrackTitle(String raw) => cleanAudioTitle(raw);

/// 书名和作者，拼成一行。
String playerAlbumLine(MediaItem? item) {
  final albumName = (item?.album?.trim().isNotEmpty ?? false) ? item!.album!.trim() : 'fallback.unknown_album'.tr();
  final artist = item?.artist?.trim() ?? '';
  return artist.isEmpty ? albumName : '$albumName · $artist';
}

/// 播放页顶部：封面 + 这一集的名字 + 书名/作者。
///
/// 整页是深色沉浸式背景（不跟随浅色主题），这里文字固定用白色系。
/// 封面播放时缓慢地放大缩小（呼吸），暂停时缩小并压暗。
class PlayerCoverInfoSection extends StatefulWidget {
  const PlayerCoverInfoSection({
    super.key,
    required this.mediaItem,
    required this.playing,
    this.coverSide,
    this.showInfo = true,
  });

  final MediaItem? mediaItem;
  final bool playing;

  /// 封面边长上限；不传就占满可用宽度。
  final double? coverSide;

  /// 封面下面还要不要带歌名和书名（横屏的紧凑排法把它们放到右边，这里就只留封面）。
  final bool showInfo;

  @override
  State<PlayerCoverInfoSection> createState() => _PlayerCoverInfoSectionState();
}

class _PlayerCoverInfoSectionState extends State<PlayerCoverInfoSection>
    with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(vsync: this, duration: const Duration(milliseconds: 3200));
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(covariant PlayerCoverInfoSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.playing && !_reduceMotion) {
      if (!_breath.isAnimating) _breath.repeat(reverse: true);
    } else {
      _breath.stop();
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.mediaItem;
    final trackName = playerTrackName(item);
    final albumName = (item?.album?.trim().isNotEmpty ?? false) ? item!.album!.trim() : 'fallback.unknown_album'.tr();
    // 封面统一走书架同一条解析链（自定义 → 刮削 → 书目录 → 占位）：
    // MediaItem.artUri 只保存了「当时解析到的地址」，常为空或指向上一本书。
    final extras = item?.extras;
    final bookPath = extras?['webdavBookPath'] as String? ?? '';
    final scopeKey = extras?['webdavScopeKey'] as String? ?? '';
    final config = bookPath.isEmpty ? null : WebDavStore.loadConfig();
    final meta = bookPath.isEmpty ? null : WebDavMetadata.display(bookPath, albumName);

    final Widget cover = bookPath.isEmpty
        ? CoverPlaceholder(label: albumName, iconSize: 76)
        : BookCover(
            bookPath: bookPath,
            config: config,
            metaCoverUrl: meta?.coverUrl ?? '',
            label: albumName,
            scopeKey: scopeKey,
            radius: 24,
            iconSize: 76,
            cacheWidth: 900,
          );

    return ConstrainedBox(
      // 关键：给整块一个宽度上限。否则超长文件名会把 Text 撑到几千像素宽，
      // 外层 FittedBox 为了塞进屏幕把封面和文字整体缩小（封面变成小方块）。
      constraints: BoxConstraints(maxWidth: widget.coverSide ?? double.infinity),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
        // 暂停时缩到 0.9 并压暗，和播放中的状态一眼能分开。
        ConstrainedBox(
          constraints: BoxConstraints(maxWidth: widget.coverSide ?? double.infinity),
          child: AnimatedScale(
          scale: widget.playing ? 1 : 0.9,
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic,
          child: AnimatedOpacity(
            opacity: widget.playing ? 1 : 0.72,
            duration: const Duration(milliseconds: 320),
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.985, end: 1.015).animate(
                CurvedAnimation(parent: _breath, curve: Curves.easeInOut),
              ),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.5), blurRadius: 44, offset: const Offset(0, 26)),
                  ],
                ),
                // 3:4 竖版大封面：参考播放页的核心比例。
                child: ClipRRect(borderRadius: BorderRadius.circular(24), child: AspectRatio(aspectRatio: 3 / 4, child: cover)),
              ),
            ),
          ),
        ),
        ),
        if (widget.showInfo) ...[
        const SizedBox(height: 24),
        Text(
          trackName,
          maxLines: 2,
          textAlign: TextAlign.center,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 24, height: 1.3, fontWeight: FontWeight.w700, color: Colors.white),
        ),
        const SizedBox(height: 8),
        Text(
          playerAlbumLine(item),
          maxLines: 1,
          textAlign: TextAlign.center,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 13.5, color: Colors.white.withValues(alpha: 0.55)),
        ),
        ],
      ],
      ),
    );
  }
}
