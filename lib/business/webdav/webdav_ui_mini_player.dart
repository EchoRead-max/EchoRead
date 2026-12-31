part of 'webdav_ui.dart';

/// 底部迷你播放条：有内容载入播放器时显示，点一下回到播放页。
class WebDavMiniPlayer extends StatefulWidget {
  const WebDavMiniPlayer({super.key, this.attachedToNav = false});

  /// 贴在五 Tab 底栏上方：去掉外边距/圆角，改为整条扁平样式。
  final bool attachedToNav;

  @override
  State<WebDavMiniPlayer> createState() => _WebDavMiniPlayerState();
}

class _WebDavMiniPlayerState extends State<WebDavMiniPlayer> {
  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<PlayPositionEvent>? _positionSub;
  StreamSubscription<Duration>? _posStreamSub;
  MediaItem? _item;
  String _positionText = '';
  double _fraction = 0;

  @override
  void initState() {
    super.initState();
    _item = PlayerUtils.getCurrentMediaItem();
    _positionText = AppUi.formatDuration(player.position);
    _updateFraction(player.position, player.duration);
    _statusSub = eventBus.on<PlayStatusEvent>().listen((_) => _refreshItem());
    _positionSub = eventBus.on<PlayPositionEvent>().listen((event) {
      // 播放进度一秒变一次就够了，别跟着进度流每帧重建。
      final text = AppUi.formatSeconds(event.currentSyncDuration ?? 0);
      final nextFraction = _fractionOf(player.position, player.duration);
      if ((text == _positionText && nextFraction == _fraction) || !mounted) {
        return;
      }
      setState(() {
        _positionText = text;
        _fraction = nextFraction;
      });
    });
    // PlayPositionEvent 只有 WebDAV 的 handlePositionTick 会发：听百度网盘的书时
    // 这条流是静默的，迷你条的进度文字/进度条会冻在切集那一刻。挂全局唯一的
    // 每秒位置节拍兜底（有订阅者才广播，不再额外 createPositionStream）。
    _posStreamSub = WebDavPositionTicker.ticks.listen(
      (_) => _refreshPosition(),
    );
  }

  void _refreshPosition() {
    if (!mounted) return;
    final text = AppUi.formatDuration(player.position);
    final nextFraction = _fractionOf(player.position, player.duration);
    if (text == _positionText && nextFraction == _fraction) return;
    setState(() {
      _positionText = text;
      _fraction = nextFraction;
    });
  }

  static double _fractionOf(Duration position, Duration? duration) {
    final total = duration?.inMilliseconds ?? 0;
    if (total <= 0) return 0;
    return (position.inMilliseconds / total).clamp(0.0, 1.0);
  }

  void _updateFraction(Duration position, Duration? duration) {
    _fraction = _fractionOf(position, duration);
  }

  void _refreshItem() {
    if (!mounted) return;
    setState(() {
      _item = PlayerUtils.getCurrentMediaItem();
      _positionText = AppUi.formatDuration(player.position);
      _fraction = _fractionOf(player.position, player.duration);
    });
  }

  void _togglePlay() {
    // 播完后 playing 仍是 true、play() 不重启：回卷到开头重播。
    if (player.processingState == ProcessingState.completed) {
      WebDavPlayback.noteUserPlay();
      unawaited(PlaybackRouter.replayCurrent());
      return;
    }
    if (player.playing) {
      WebDavPlayback.noteUserPause();
      unawaited(PlayerUtils.pause());
      return;
    }
    WebDavPlayback.noteUserPlay();
    // 手点播放：起播 + 出声验收 + 失败重试（见 PlayerUtils.playWithVerify）。
    unawaited(PlayerUtils.playWithVerify());
  }

  /// 能不能切下一集。
  ///
  /// ❗不能只看 player.hasNext：completed（刚播完一集，正是最想点「下一集」的时候）
  /// 和出错边界上平台经常误报 false，按钮会变灰；而 WebDAV 的队列下标 / 部分队列
  /// 补缓存明明还有下一集。与 WebDavPlayback._advanceAfterCompleted 同口径。
  bool _canGoNext() {
    if (player.hasNext) return true;
    final seq = player.sequenceState;
    final idx = seq.currentIndex ?? player.currentIndex;
    if (idx != null && idx + 1 < seq.sequence.length) return true;
    final now = WebDavPlayback.nowPlaying();
    if (now == null) return false;
    if (now.fileCount > 0 &&
        now.fileIndex >= 0 &&
        now.fileIndex + 1 < now.fileCount) {
      return true;
    }
    // 部分队列播到末尾：next() 还能从磁盘把后续缓存集补进队列。
    return now.partial;
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _positionSub?.cancel();
    _posStreamSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = _item;
    if (item == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final coverUri = item.artUri;
    final privacy = item.extras?['webdavPrivacy'] == true;
    final album = privacy
        ? 'webdav.now_playing'.tr()
        : (item.album?.trim() ?? '');
    final playing =
        player.playing && player.processingState != ProcessingState.completed;
    final radius = BorderRadius.circular(20);

    final attached = widget.attachedToNav;
    final content = Semantics(
      container: true,
      button: true,
      label: 'player.open_player'.tr(),
      child: GestureDetector(
        onTap: () => unawaited(openPlayerPage()),
        child: Container(
          // 只给下限：系统字号调大时两行字会变高，写死高度会被裁掉。
          constraints: BoxConstraints(minHeight: attached ? 58 : 62),
          padding: EdgeInsets.fromLTRB(
            12,
            attached ? 6 : 8,
            6,
            attached ? 6 : 8,
          ),
          decoration: BoxDecoration(
            // 贴底栏时与页面同为近黑；独立页面保留圆角卡片形态。
            color: attached && AppUi.isDark(context)
                ? AppUi.pageBackground(context)
                : AppUi.cardColor(context),
            borderRadius: attached ? BorderRadius.zero : radius,
            border: attached
                ? Border(top: BorderSide(color: AppUi.divider(context)))
                : Border.all(color: AppUi.divider(context)),
            boxShadow: attached || AppUi.isDark(context)
                ? null
                : [AppUi.softShadow()],
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(attached ? 10 : 12),
                child: SizedBox(
                  width: 44,
                  height: 44,
                  child: coverUri == null
                      ? const CoverPlaceholder(iconSize: 20)
                      : coverUri.scheme == 'file'
                      ? Image.file(
                          File.fromUri(coverUri),
                          cacheWidth: 176,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              const CoverPlaceholder(iconSize: 20),
                        )
                      : Image.network(
                          coverUri.toString(),
                          headers: item.artHeaders,
                          cacheWidth: 176,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              const CoverPlaceholder(iconSize: 20),
                        ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                // 必须 min：bottomNavigationBar 槽位给的高度上限是整屏那么高，
                // 默认 max 会有多少占多少，播放条就被撑成整屏幕布、盖住整个书架
                // （真机表现：回首页看到「白页 + 悬在屏幕正中的播放条」）。
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      album.isNotEmpty ? album : item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppUi.textPrimary(context),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${item.title} · $_positionText',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppUi.textSecondary(context),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'player.next'.tr(),
                style: IconButton.styleFrom(
                  disabledForegroundColor: AppUi.textTertiary(context),
                ),
                onPressed: _canGoNext()
                    ? () {
                        WebDavSleepTimer.noteInteraction();
                        unawaited(PlaybackRouter.next());
                      }
                    : null,
                icon: const Icon(Icons.skip_next_rounded),
              ),
              const SizedBox(width: 2),
              Tooltip(
                message: playing ? 'player.pause'.tr() : 'player.play'.tr(),
                child: Semantics(
                  button: true,
                  label: playing ? 'player.pause'.tr() : 'player.play'.tr(),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _togglePlay,
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: Center(
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: scheme.primary,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            color: scheme.onPrimary,
                            size: 24,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (!attached) {
      return SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        child: content,
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 顶部 2px 细进度线：与播放进度同步（参考的贴底迷你条结构）。
        ClipRect(
          child: LinearProgressIndicator(
            value: _fraction,
            minHeight: 2,
            color: scheme.primary,
            backgroundColor: AppUi.seekTrack(context),
          ),
        ),
        content,
      ],
    );
  }
}

// ------------------------------------------------------------------ 弹层
