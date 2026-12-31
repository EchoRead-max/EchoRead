import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/player/player_controls_section.dart';
import 'package:echoread/business/player/player_bookmark_sheet.dart';
import 'package:echoread/business/player/player_cover_info_section.dart';
import 'package:echoread/business/player/cover_palette.dart';
import 'package:echoread/business/player/player_subtitle_sheet.dart';
import 'package:echoread/business/player/player_progress_section.dart';
import 'package:echoread/business/player/player_queue_sheet.dart';
import 'package:echoread/business/player/player_skip_sheet.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_sleep_sheet.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

/// 播放页：深色沉浸式背景（主色渐变 + 顶部光晕），不跟随浅色主题。
class Player extends StatefulWidget {
  const Player({super.key});

  @override
  State<Player> createState() => _PlayerState();
}

class _PlayerState extends State<Player> {
  static const List<LoopMode> _loopModes = [LoopMode.off, LoopMode.all, LoopMode.one];

  /// 封面下面的歌名 + 书名那一块的高度（歌名最多两行）。
  static const double _infoHeight = 100;

  /// 进度条 + 两排控件 + 底部留白的高度。
  static const double _bottomHeight = 300;

  /// 竖屏时正文最少要这么高（3:4 封面缩到最小宽 120，即高 160）；再矮（横屏、老款小屏）
  /// 就换成「封面在左、控件在右」的紧凑排法，免得挤出一屏。
  static const double _minPortraitHeight = 160 + _infoHeight + _bottomHeight;

  /// 这两个在 build 里跟着流更新，只给「次要操作」那一排用。
  double _speed = 1.0;
  LoopMode _loopMode = LoopMode.off;

  StreamSubscription<PlayErrorEvent>? _errorSub;

  @override
  void initState() {
    super.initState();
    _speed = SPUtils.getPlaySpeed();
    _loopMode = player.loopMode;
    // 加载/播放出错不能只停在转圈，要让人看见原因。
    _errorSub = eventBus.on<PlayErrorEvent>().listen((event) {
      if (!mounted) return;
      final message = event.message.trim();
      ToastUtils.showError(context, message.isEmpty ? 'errors.play_failed'.tr() : message);
    });
  }

  @override
  void dispose() {
    _errorSub?.cancel();
    super.dispose();
  }

  void _onPlayPauseTap() {
    // 播完一整本后 just_audio 仍是 playing=true、play() 直接返回不重启：
    // 回卷到开头重播，不能走下面的 pause 分支。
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

  void _onSeek(Duration target) {
    WebDavSleepTimer.noteInteraction();
    unawaited(_userSeek(target));
  }

  void _rewind15() {
    WebDavSleepTimer.noteInteraction();
    final target = player.position - const Duration(seconds: 15);
    unawaited(_userSeek(target < Duration.zero ? Duration.zero : target));
  }

  void _forward15() {
    WebDavSleepTimer.noteInteraction();
    final duration = player.duration;
    final target = player.position + const Duration(seconds: 15);
    unawaited(_userSeek(duration != null && target > duration ? duration : target));
  }

  /// 用户拖进度 / ±15 秒：seek 成功后才通知（重置暂停回退基线 + 立刻落盘），
  /// 失败（loading 中 seek 被静默吞掉）不能把新位置当成已生效写进去。
  Future<void> _userSeek(Duration target) async {
    final ok = await PlayerUtils.seekWithResult(target);
    if (ok) PlaybackRouter.noteUserSeek(target);
  }

  void _toggleLoopMode() {
    final next = _loopModes[(_loopModes.indexOf(_loopMode) + 1) % _loopModes.length];
    unawaited(PlayerUtils.setLoopMode(next));
    setState(() => _loopMode = next);
  }

  /// 倍速手动调节：1.0–3.0 连续可调（滑杆 0.05 步进 + ±0.1 微调 + 常用档快选）。
  /// 拖动即时生效；离开面板时把当前倍速记下来，下次启动沿用。
  Future<void> _openSpeedSheet() async {
    await showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) {
        var value = player.speed.clamp(1.0, 3.0);
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            void apply(double v) {
              value = v;
              unawaited(PlayerUtils.setSpeed(v));
              setSheetState(() {});
            }

            return SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppSheetHeader('player.speed'.tr()),
                    Row(
                      children: [
                        IconButton(
                          tooltip: 'player.speed_down'.tr(),
                          onPressed: value > 1.01 ? () => apply((value - 0.1).clamp(1.0, 3.0)) : null,
                          icon: const Icon(Icons.remove_circle_outline_rounded),
                        ),
                        Expanded(
                          child: Center(
                            child: Text(
                              AppUi.formatSpeed(value),
                              style: TextStyle(
                                fontSize: 26,
                                fontWeight: FontWeight.w700,
                                color: AppUi.textPrimary(sheetContext),
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'player.speed_up'.tr(),
                          onPressed: value < 2.99 ? () => apply((value + 0.1).clamp(1.0, 3.0)) : null,
                          icon: const Icon(Icons.add_circle_outline_rounded),
                        ),
                      ],
                    ),
                    Slider(
                      value: value.clamp(1.0, 3.0),
                      min: 1.0,
                      max: 3.0,
                      divisions: 40,
                      label: AppUi.formatSpeed(value),
                      onChanged: (v) => apply(v),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        for (final preset in const [1.0, 1.25, 1.5, 2.0, 2.5, 3.0])
                          ChoiceChip(
                            label: Text(AppUi.formatSpeed(preset)),
                            selected: (value - preset).abs() < 0.026,
                            onSelected: (_) => apply(preset),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    OutlinedButton(
                      style: AppUi.secondaryButton(sheetContext),
                      onPressed: () => Navigator.of(sheetContext).pop(),
                      child: Text('player.done'.tr()),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    final speed = player.speed;
    SPUtils.savePlaySpeed(speed);
    if (mounted) setState(() => _speed = speed);
  }

  /// 上一集/下一集（delta -1/+1）：按当前集下标算目标集，走续播路径跳转；
  /// 越界时停在第一集/最后一集（第一集按上一集=重头播当前集的标准听书行为）。
  /// 逻辑在 [WebDavPlayback.skipEpisode]：completed 残留播放态、装载后才缓存
  /// 好的下一集、partial 队列补缓存都在那里统一处理。
  Future<void> _skipEpisode(int delta) => PlaybackRouter.skipEpisode(delta);

  void _openQueue() {
    showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => const PlayerQueueSheet(),
    );
  }

  Widget _buildSleepButton(BuildContext context) {
    return ValueListenableBuilder<Duration?>(
      valueListenable: WebDavSleepTimer.remaining,
      builder: (context, left, _) => ValueListenableBuilder<bool>(
        valueListenable: WebDavSleepTimer.chapterEndArmed,
        builder: (context, chapterArmed, _) {
          final active = WebDavSleepTimer.isActive;
          return PlayerSecondaryButton(
            icon: active ? Icons.nights_stay_rounded : Icons.nights_stay_outlined,
            text: chapterArmed
                ? 'webdav.sleep_chapter_short'.tr()
                : (left != null ? AppUi.formatDuration(left) : 'player.sleep_short'.tr()),
            tooltip: 'webdav.sleep_title'.tr(),
            selected: active,
            onTap: () => WebDavSleepSheet.show(context),
          );
        },
      ),
    );
  }

  /// 「跳过片头片尾」入口。这本书设置过就点亮，一眼看出它是开着的。
  Widget _buildSkipButton(BuildContext context) {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final key = WebDavPlayback.skipBookKey(extras);
    final scope = WebDavPlayback.skipScopeKey(extras);
    final settings = key == null ? null : WebDavStore.loadSkip(key, scopeKey: scope);
    final active = settings != null &&
        (settings.skipSilence ||
            settings.loudnessNormalize ||
            settings.volumeBoostLevel > 0 ||
            settings.voiceEnhance ||
            (settings.introEnabled && settings.introSeconds > 0) ||
            (settings.outroEnabled && settings.outroSeconds > 0));
    return PlayerSecondaryButton(
      icon: Icons.graphic_eq_rounded,
      text: 'player.skip_short'.tr(),
      tooltip: 'player.skip_title'.tr(),
      selected: active,
      onTap: () => PlayerSkipSheet.show(context),
    );
  }

  PlayButtonState _playStateOf(PlayerState state) {
    // completed 时 playing 仍为 true，必须先判「播完」，否则图标错成暂停态。
    if (state.processingState == ProcessingState.completed) return PlayButtonState.none;
    if (state.playing) return PlayButtonState.playing;
    switch (state.processingState) {
      case ProcessingState.loading:
      case ProcessingState.buffering:
        return PlayButtonState.loading;
      case ProcessingState.idle:
      case ProcessingState.completed:
        return PlayButtonState.none;
      case ProcessingState.ready:
        return PlayButtonState.paused;
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0B0E),
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: Colors.white,
          systemOverlayStyle: SystemUiOverlayStyle.light,
          leading: IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonLabel,
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 32),
            onPressed: () {
              final navigator = Navigator.of(context);
              if (navigator.canPop()) {
                navigator.pop();
                return;
              }
              // 播放页正常总在别的页面之上；万一成为根路由（通知点击冷启动等），
              // 兜底直接回首页，不给用户留"按了没反应"的死路。
              Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
                MaterialPageRoute<void>(builder: (_) => const WebDavHomeGate()),
                (route) => false,
              );
            },
          ),
          centerTitle: true,
          title: StreamBuilder<SequenceState?>(
            stream: player.sequenceStateStream,
            initialData: player.sequenceState,
            builder: (context, snapshot) {
              final tag = snapshot.data?.currentSource?.tag;
              final album = tag is MediaItem ? (tag.album?.trim() ?? '') : '';
              return Text(
                album.isEmpty ? 'player.now_playing'.tr() : album,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: Colors.white),
              );
            },
          ),
          actions: [
            // 直接回首页书架（不逐级返回）：不判断「首页在栈里哪个位置」，
            // 一律整栈替换为首页网关；播放不中断，回来后迷你播放条还在。
            IconButton(
              tooltip: 'player.back_home'.tr(),
              iconSize: 26,
              icon: const Icon(Icons.home_outlined),
              onPressed: () {
                // 明确的到达反馈：按下这个键一定会看到这条提示。
                ToastUtils.showSuccess(context, 'player.back_home_done'.tr());
                // 不依赖路由栈判断「首页是哪」：无论栈里是什么状态，
                // 直接清空整栈、换成唯一的首页书架。
                Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
                  MaterialPageRoute<void>(builder: (_) => const WebDavHomeGate()),
                  (route) => false,
                );
              },
            ),
            IconButton(
              key: const ValueKey<String>('player_subtitles_button'),
              tooltip: 'player.subtitles'.tr(),
              iconSize: 24,
              icon: const Icon(Icons.subtitles_outlined),
              onPressed: () {
                final tag = player.sequenceState.currentSource?.tag;
                showAppSheet<void>(
                  context,
                  isScrollControlled: true,
                  builder: (_) => PlayerSubtitleSheet(
                    mediaItem: tag is MediaItem ? tag : null,
                    positionStream: player.positionStream,
                    initialPosition: player.position,
                    onSeek: _onSeek,
                  ),
                );
              },
            ),
            IconButton(
              tooltip: 'webdav.bookmark_title'.tr(),
              iconSize: 26,
              icon: const Icon(Icons.bookmarks_outlined),
              onPressed: () {
                showAppSheet<void>(
                  context,
                  isScrollControlled: true,
                  builder: (_) => const PlayerBookmarkSheet(),
                );
              },
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: Stack(
          children: [
            Positioned.fill(
              child: StreamBuilder<SequenceState?>(
                stream: player.sequenceStateStream,
                initialData: player.sequenceState,
                builder: (context, snapshot) {
                  final tag = snapshot.data?.currentSource?.tag;
                  return CoverBackgroundGradient(
                    fallbackAccent: accent,
                    mediaItem: tag is MediaItem ? tag : null,
                  );
                },
              ),
            ),
            // 页面延伸到透明的 AppBar 下面，Scaffold 已经把「状态栏 + 工具栏」的高度
            // 算进了这一块的顶部安全区，SafeArea 自己就会让出来；再多加一层内边距的话
            // 工具栏就被算了两次，封面白白被挤小。
            SafeArea(
              bottom: false,
              child: StreamBuilder<SequenceState?>(
                stream: player.sequenceStateStream,
                initialData: player.sequenceState,
                builder: (context, sequenceSnapshot) {
                  final tag = sequenceSnapshot.data?.currentSource?.tag;
                  final item = tag is MediaItem ? tag : PlayerUtils.getCurrentMediaItem();
                  return StreamBuilder<PlayerState>(
                    stream: player.playerStateStream,
                    initialData: player.playerState,
                    builder: (context, stateSnapshot) {
                      final state = stateSnapshot.data ?? player.playerState;
                      return StreamBuilder<double>(
                        stream: player.speedStream,
                        initialData: player.speed,
                        builder: (context, speedSnapshot) {
                          _speed = speedSnapshot.data ?? _speed;
                          return StreamBuilder<LoopMode>(
                            stream: player.loopModeStream,
                            initialData: player.loopMode,
                            builder: (context, loopSnapshot) {
                              _loopMode = loopSnapshot.data ?? _loopMode;
                              return LayoutBuilder(
                                builder: (context, constraints) => _buildContent(
                                  context,
                                  item: item,
                                  playing: state.playing,
                                  playState: _playStateOf(state),
                                  maxHeight: constraints.maxHeight,
                                  maxWidth: constraints.maxWidth,
                                ),
                              );
                            },
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  PlayerControlsSection _controls(PlayButtonState playState) {
    return PlayerControlsSection(
      playState: playState,
      speed: _speed,
      loopMode: _loopMode,
      sleepButton: _buildSleepButton(context),
      skipButton: _buildSkipButton(context),
      // 上一集/下一集：WebDAV 的书走续播路径（出错后的空队列直接 seek 不起作用）。
      onPreviousTap: () => unawaited(_skipEpisode(-1)),
      onNextTap: () => unawaited(_skipEpisode(1)),
      onPlayPauseTap: _onPlayPauseTap,
      onQueueTap: _openQueue,
      onSpeedTap: _openSpeedSheet,
      onLoopTap: _toggleLoopMode,
      onRewind15Tap: _rewind15,
      onForward15Tap: _forward15,
    );
  }

  Widget _buildContent(
    BuildContext context, {
    required MediaItem? item,
    required bool playing,
    required PlayButtonState playState,
    required double maxHeight,
    required double maxWidth,
  }) {
    final landscape = maxWidth > maxHeight;
    if (landscape || maxHeight < _minPortraitHeight) {
      return _buildCompact(context, item: item, playing: playing, playState: playState, maxHeight: maxHeight, maxWidth: maxWidth);
    }
    // 封面以外还要放标题、进度条、两排控件；小屏（SE 这类 667pt 高的）放不下大封面，
    // 按剩下的高度缩。封面为 3:4：宽度上限约 280，高度随之。
    final coverSide = math.min(
      (maxWidth - 72).clamp(120.0, 280.0),
      ((maxHeight - _infoHeight - _bottomHeight) * 3 / 4).clamp(120.0, 280.0),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 0, 28, 0),
      child: Column(
        children: [
          Expanded(
            child: Center(
              // 系统字号放大时整块等比缩小，封面与标题不挤爆一屏。
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: PlayerCoverInfoSection(mediaItem: item, playing: playing, coverSide: coverSide),
              ),
            ),
          ),
          const SizedBox(height: 22),
          PlayerProgressSection(onSeek: _onSeek),
          const SizedBox(height: 6),
          _controls(playState),
          SizedBox(height: 24 + MediaQuery.paddingOf(context).bottom),
        ],
      ),
    );
  }

  /// 横屏、或者屏幕矮到竖排放不下：封面在左，歌名和控件在右。
  Widget _buildCompact(
    BuildContext context, {
    required MediaItem? item,
    required bool playing,
    required PlayButtonState playState,
    required double maxHeight,
    required double maxWidth,
  }) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    final coverWidth = ((maxHeight - 16 - bottom) * 3 / 4).clamp(96.0, 220.0);
    final secondary = Colors.white.withValues(alpha: 0.55);
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, 8 + bottom),
      child: Row(
        children: [
          SizedBox(
            width: coverWidth,
            height: coverWidth * 4 / 3,
            child: PlayerCoverInfoSection(mediaItem: item, playing: playing, coverSide: coverWidth, showInfo: false),
          ),
          const SizedBox(width: 20),
          Expanded(
            // 系统字号调大时右边这一列会变高，放不下就让它能滚，别溢出。
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playerTrackName(item),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 20, height: 1.3, fontWeight: FontWeight.w700, color: Colors.white),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    playerAlbumLine(item),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: secondary),
                  ),
                  const SizedBox(height: 12),
                  PlayerProgressSection(onSeek: _onSeek),
                  const SizedBox(height: 8),
                  _controls(playState),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

