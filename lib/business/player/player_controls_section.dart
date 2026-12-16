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
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _SkipButton(icon: Icons.replay_rounded, tooltip: 'player.rewind'.tr(), onTap: onRewind15Tap),
            const SizedBox(width: 6),
            IconButton(
              onPressed: onPreviousTap,
              iconSize: 42,
              color: Colors.white,
              icon: const Icon(Icons.skip_previous_rounded),
            ),
            const SizedBox(width: 18),
            _PlayButton(playing: playState == PlayButtonState.playing, loading: loading, accent: accent, onTap: onPlayPauseTap),
            const SizedBox(width: 18),
            IconButton(
              onPressed: onNextTap,
              iconSize: 42,
              color: Colors.white,
              icon: const Icon(Icons.skip_next_rounded),
            ),
            const SizedBox(width: 6),
            _SkipButton(icon: Icons.refresh_rounded, tooltip: 'player.forward'.tr(), onTap: onForward15Tap),
          ],
        ),
        const SizedBox(height: 34),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            PlayerSecondaryButton(
              text: AppUi.formatSpeed(speed),
              tooltip: 'player.speed'.tr(),
              selected: speed != 1.0,
              onTap: onSpeedTap,
            ),
            ?sleepButton,
            ?skipButton,
            PlayerSecondaryButton(
              icon: loopMode == LoopMode.one ? Icons.repeat_one_rounded : Icons.repeat_rounded,
              tooltip: 'player.loop_mode'.tr(),
              selected: loopMode != LoopMode.off,
              onTap: onLoopTap,
            ),
            PlayerSecondaryButton(icon: Icons.queue_music_rounded, tooltip: 'player.playlist'.tr(), onTap: onQueueTap),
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

  static const Color _ink = Color(0xFF15171D);

  @override
  Widget build(BuildContext context) {
    final Widget icon;
    if (loading) {
      icon = const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.6, color: _ink));
    } else if (playing) {
      icon = const Icon(Icons.pause_rounded, key: ValueKey('pause'), size: 42, color: _ink);
    } else {
      // 播放三角 visually 偏左，往右挪一点看起来才居中。
      icon = const Padding(
        padding: EdgeInsets.only(left: 5),
        child: Icon(Icons.play_arrow_rounded, key: ValueKey('play'), size: 46, color: _ink),
      );
    }
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 82,
        height: 82,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Colors.white, Color.lerp(Colors.white, accent, 0.4)!],
          ),
          boxShadow: [BoxShadow(color: accent.withValues(alpha: 0.45), blurRadius: 30, offset: const Offset(0, 12))],
        ),
        child: Center(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            transitionBuilder: (child, animation) => ScaleTransition(scale: animation, child: child),
            child: icon,
          ),
        ),
      ),
    );
  }
}

/// 次要操作按钮：深色页上的半透明圆钮。给 [text] 就是文字药丸（倍速、定时剩余时间）。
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
    final isPill = text.isNotEmpty;
    final foreground = selected ? accent : Colors.white.withValues(alpha: 0.85);
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          height: 42,
          padding: EdgeInsets.symmetric(horizontal: isPill ? 14 : 0),
          constraints: const BoxConstraints(minWidth: 42),
          decoration: BoxDecoration(
            shape: isPill ? BoxShape.rectangle : BoxShape.circle,
            borderRadius: isPill ? BorderRadius.circular(21) : null,
            color: Colors.white.withValues(alpha: selected ? 0.14 : 0.07),
            border: Border.all(color: selected ? accent.withValues(alpha: 0.7) : Colors.white.withValues(alpha: 0.1)),
          ),
          child: Center(
            child: isPill
                ? Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: foreground))
                : Icon(icon, size: 22, color: foreground),
          ),
        ),
      ),
    );
  }
}
