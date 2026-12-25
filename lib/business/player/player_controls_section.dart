import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/widgets/animated_play_button.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

/// 播放页的控制区：±15 秒、上一集/下一集、播放键，下面一排次要操作
/// （倍速 / 睡眠定时 / 循环 / 播放列表）。
///
/// 整页是深色沉浸式背景，控件固定用白色系，只在「选中」时带上主题色。
class PlayerControlsSection extends StatelessWidget {
  const PlayerControlsSection({
    super.key,
    required this.playState,
    required this.speed,
    required this.loopMode,
    required this.onPreviousTap,
    required this.onNextTap,
    required this.onPlayPauseTap,
    required this.onQueueTap,
    required this.onSpeedTap,
    required this.onLoopTap,
    required this.onRewind15Tap,
    required this.onForward15Tap,
    this.sleepButton,
    this.skipButton,
  });

  final PlayButtonState playState;
  final double speed;
  final LoopMode loopMode;
  final VoidCallback onPreviousTap;
  final VoidCallback onNextTap;
  final VoidCallback onPlayPauseTap;
  final VoidCallback onQueueTap;
  final VoidCallback onSpeedTap;
  final VoidCallback onLoopTap;
  final VoidCallback onRewind15Tap;
  final VoidCallback onForward15Tap;

  /// 倍速和循环之间插入的睡眠定时按钮（由播放页提供）。
  final Widget? sleepButton;

  /// 睡眠定时右边插入的「跳过片头片尾」按钮（由播放页提供）。
  final Widget? skipButton;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final loading = playState == PlayButtonState.loading || playState == PlayButtonState.buffing;
    return Column(
      children: [
        // 窄屏/大字号下不整体缩放控件（会缩小 48dp 热区），改为横向滚动并保持居中。
        LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const ClampingScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _SkipButton(icon: Icons.replay_rounded, tooltip: 'player.rewind'.tr(), onTap: onRewind15Tap),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: 'player.prev'.tr(),
                    onPressed: onPreviousTap,
                    iconSize: 38,
                    color: Colors.white,
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  const SizedBox(width: 12),
                  _PlayButton(playing: playState == PlayButtonState.playing, loading: loading, accent: accent, onTap: onPlayPauseTap),
                  const SizedBox(width: 12),
                  IconButton(
                    tooltip: 'player.next'.tr(),
                    onPressed: onNextTap,
                    iconSize: 38,
                    color: Colors.white,
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                  const SizedBox(width: 4),
                  _SkipButton(icon: Icons.refresh_rounded, tooltip: 'player.forward'.tr(), onTap: onForward15Tap),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 26),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            Expanded(
              child: PlayerSecondaryButton(
                icon: Icons.speed_rounded,
                text: AppUi.formatSpeed(speed),
                tooltip: 'player.speed'.tr(),
                selected: speed != 1.0,
                onTap: onSpeedTap,
              ),
            ),
            if (sleepButton != null) Expanded(child: sleepButton!),
            if (skipButton != null) Expanded(child: skipButton!),
            Expanded(
              child: PlayerSecondaryButton(
                icon: loopMode == LoopMode.one ? Icons.repeat_one_rounded : Icons.repeat_rounded,
                text: 'player.loop_short'.tr(),
                tooltip: 'player.loop_mode'.tr(),
                selected: loopMode != LoopMode.off,
                onTap: onLoopTap,
              ),
            ),
            Expanded(
              child: PlayerSecondaryButton(
                icon: Icons.queue_music_rounded,
                text: 'player.queue_short'.tr(),
                tooltip: 'player.playlist'.tr(),
                onTap: onQueueTap,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// ±15 秒：圆形图标中间叠一个「15」。
class _SkipButton extends StatelessWidget {
  const _SkipButton({required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      iconSize: 40,
      color: Colors.white,
      icon: Stack(
        alignment: Alignment.center,
        children: [
          Icon(icon, size: 40),
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text('15', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Colors.white)),
          ),
        ],
      ),
    );
  }
}

/// 大播放键：白到主题色的渐变圆，加载时转圈。
class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.playing, required this.loading, required this.accent, required this.onTap});

  final bool playing;
  final bool loading;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final onPrimary = Theme.of(context).colorScheme.onPrimary;
    final Widget icon;
    if (loading) {
      icon = SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.6, color: onPrimary));
    } else if (playing) {
      icon = Icon(Icons.pause_rounded, key: const ValueKey('pause'), size: 42, color: onPrimary);
    } else {
      // 播放三角 visually 偏左，往右挪一点看起来才居中。
      icon = Padding(
        padding: const EdgeInsets.only(left: 5),
        child: Icon(Icons.play_arrow_rounded, key: const ValueKey('play'), size: 46, color: onPrimary),
      );
    }
    // 无障碍：给 VoiceOver/TalkBack 明确的按钮名与状态（在播=暂停意图）。
    return Semantics(
      button: true,
      label: (playing ? 'player.pause' : 'player.play').tr(),
      onTap: onTap,
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            key: const ValueKey<String>('player_play_button'),
            width: 94,
            height: 94,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              // 参考播放页：实心珊瑚大圆钮 + 白色图标。
              color: accent,
              boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.35), blurRadius: 30, offset: const Offset(0, 12))],
            ),
            child: Center(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 160),
                transitionBuilder: (child, animation) => ScaleTransition(scale: animation, child: child),
                child: icon,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 次要操作按钮：图标 + 文字，选中时珊瑚色。
class PlayerSecondaryButton extends StatelessWidget {
  const PlayerSecondaryButton({
    super.key,
    this.icon,
    this.text = '',
    required this.tooltip,
    required this.onTap,
    this.selected = false,
  });

  final IconData? icon;
  final String text;
  final String tooltip;
  final VoidCallback onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final foreground = selected ? accent : Colors.white.withValues(alpha: 0.8);
    final resolvedIcon = icon;
    return Semantics(
      button: true,
      selected: selected,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              color: selected ? accent.withValues(alpha: 0.14) : Colors.transparent,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (resolvedIcon != null) Icon(resolvedIcon, size: 21, color: foreground),
                if (resolvedIcon != null && text.isNotEmpty) const SizedBox(height: 3),
                if (text.isNotEmpty)
                  Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: foreground),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
