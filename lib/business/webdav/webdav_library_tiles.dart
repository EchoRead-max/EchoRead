part of 'webdav_library_page.dart';

/// 书格角上的缓存状态（3 列放不下大号 chip）。
enum _CacheBadge { none, downloading, partial, complete }

/// 书架/搜索结果里的一个 3 列书格：3:4 封面 + 书名 + 作者/状态，没有播放按钮。
///
/// 点书格进详情，长按弹出统一操作面板；置顶星标、播放中跳条、缓存角标都叠在封面上。
class _BookGridTile extends StatelessWidget {
  const _BookGridTile({
    required this.title,
    required this.subtitle,
    required this.statusLine,
    required this.badge,
    required this.playing,
    required this.cover,
    required this.onTap,
    required this.onLongPress,
    this.favorite = false,
  });

  final String title;
  final String subtitle;

  /// 珊瑚色状态行：集数/进度/未收听。
  final String statusLine;
  final _CacheBadge badge;
  final bool playing;
  final Widget cover;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  /// 已置顶：封面上加个星标。
  final bool favorite;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final radius = BorderRadius.circular(AppUi.rowCoverRadius);
    final coverBorder = AppUi.isDark(context)
        ? Colors.white.withValues(alpha: 0.09)
        : Colors.black.withValues(alpha: 0.06);

    final Widget? badgeIcon = switch (badge) {
      _CacheBadge.none => null,
      _CacheBadge.downloading => Icon(
        Icons.downloading_rounded,
        size: 12,
        color: AppUi.warning(context),
      ),
      _CacheBadge.partial => Icon(
        Icons.cloud_queue_rounded,
        size: 12,
        color: AppUi.warning(context),
      ),
      _CacheBadge.complete => Icon(
        Icons.cloud_done_rounded,
        size: 12,
        color: AppUi.success(context),
      ),
    };

    return Semantics(
      button: true,
      label: [
        title,
        subtitle,
        statusLine,
      ].where((line) => line.isNotEmpty).join('，'),
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        behavior: HitTestBehavior.opaque,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 3:4 竖版封面：宽度由 3 列网格决定，高度随之。
            AspectRatio(
              aspectRatio: 3 / 4,
              child: ClipRRect(
                borderRadius: radius,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    cover,
                    // 深色封面和近黑背景会融在一起：加一层很淡的描边 + 底部渐变，
                    // 让角标/播放中条在深色封面上也能看清。
                    Positioned.fill(
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              stops: const [0, 0.30, 1],
                              colors: [
                                Colors.black.withValues(alpha: 0.22),
                                Colors.transparent,
                                Colors.transparent,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (favorite)
                      Positioned(
                        top: 4,
                        left: 4,
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Icon(
                            Icons.star_rounded,
                            size: 12,
                            color: AppUi.star(context),
                          ),
                        ),
                      ),
                    if (playing)
                      Positioned(
                        top: 4,
                        right: 4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const PlayingIndicator(
                            playing: true,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    if (badgeIcon != null)
                      Positioned(
                        left: 4,
                        bottom: 4,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: badgeIcon,
                        ),
                      ),
                    // 3 列书格没有播放键，长按是唯一入口：给一个可见的「更多」。
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Semantics(
                        button: true,
                        label: 'webdav.more'.tr(),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: onLongPress,
                          child: SizedBox(
                            width: 44,
                            height: 44,
                            child: Center(
                              child: Container(
                                width: 30,
                                height: 30,
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.45),
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: const Icon(
                                  Icons.more_horiz_rounded,
                                  size: 18,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned.fill(
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: radius,
                            border: Border.all(color: coverBorder),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                height: 1.22,
                fontWeight: FontWeight.w600,
                color: AppUi.textPrimary(context),
              ),
            ),
            if (subtitle.isNotEmpty) ...[
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: AppUi.textSecondary(context),
                ),
              ),
            ],
            const SizedBox(height: 2),
            Text(
              statusLine,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: statusLine == 'webdav.not_listened'.tr()
                    ? AppUi.textSecondary(context)
                    : primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 首屏扫描时的一格骨架：封面块 + 标题/作者占位。
class _SkeletonTile extends StatelessWidget {
  const _SkeletonTile();

  @override
  Widget build(BuildContext context) {
    final fill = AppUi.fillColor(context);
    Widget bar(double widthFactor, double height) => FractionallySizedBox(
      widthFactor: widthFactor,
      child: Container(
        height: height,
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(5),
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: 3 / 4,
          child: Container(
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(AppUi.rowCoverRadius),
            ),
          ),
        ),
        const SizedBox(height: 10),
        bar(0.9, 12),
        const SizedBox(height: 7),
        bar(0.55, 10),
      ],
    );
  }
}
