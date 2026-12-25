import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:flutter/material.dart';

/// 播放进度：已缓冲/已播放两层轨道 + 可拖动的圆钮，下面是「已播 / 剩余」。
///
/// 位置、时长、缓冲都只影响这一小块，所以三个流都订阅在这里，不牵动整页重绘。
/// 拖动进度条时，下方标签显示落点时间而不是播放位置——听书用户靠时间定位，
/// 得看到「这一下会落在哪」。AppSeekBar 把落点写进 [_dragTarget]，这里用
/// ValueListenableBuilder 只重建标签两行文本，拖动不额外牵动轨道重建；
/// 松手 seek 之后落点清空，标签自动回到真实播放位置。
class PlayerProgressSection extends StatefulWidget {
  const PlayerProgressSection({super.key, required this.onSeek});

  final ValueChanged<Duration> onSeek;

  @override
  State<PlayerProgressSection> createState() => _PlayerProgressSectionState();
}

class _PlayerProgressSectionState extends State<PlayerProgressSection> {
  /// 拖动中的落点；null = 没在拖。
  final ValueNotifier<Duration?> _dragTarget = ValueNotifier<Duration?>(null);

  @override
  void dispose() {
    _dragTarget.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration?>(
      stream: player.durationStream,
      initialData: player.duration,
      builder: (context, durationSnapshot) {
        final duration = durationSnapshot.data ?? Duration.zero;
        return StreamBuilder<Duration>(
          stream: player.bufferedPositionStream,
          initialData: player.bufferedPosition,
          builder: (context, bufferedSnapshot) {
            return StreamBuilder<Duration>(
              stream: player.positionStream,
              initialData: player.position,
              builder: (context, positionSnapshot) {
                var position = positionSnapshot.data ?? Duration.zero;
                if (duration > Duration.zero && position > duration) position = duration;
                return Column(
                  children: [
                    AppSeekBar(
                      duration: duration,
                      position: position,
                      buffered: bufferedSnapshot.data ?? Duration.zero,
                      onSeek: widget.onSeek,
                      dragTarget: _dragTarget,
                      // 参考播放页：粗圆角轨道、已播珊瑚、深棕轨道、白色圆钮。
                      activeColor: Theme.of(context).colorScheme.primary,
                      trackColor: AppUi.seekTrack(context),
                      height: 42,
                      trackHeight: 9,
                    ),
                    ValueListenableBuilder<Duration?>(
                      valueListenable: _dragTarget,
                      builder: (context, dragTarget, _) {
                        final shown = dragTarget ?? position;
                        var remain = duration - shown;
                        if (remain < Duration.zero) remain = Duration.zero;
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: Row(
                            children: [
                              Text(
                                AppUi.formatDuration(shown),
                                style: TextStyle(fontSize: 12.5, fontFeatures: const [FontFeature.tabularFigures()], color: Colors.white.withValues(alpha: 0.7)),
                              ),
                              const Spacer(),
                              Text(
                                '-${AppUi.formatDuration(remain)}',
                                style: TextStyle(fontSize: 12.5, fontFeatures: const [FontFeature.tabularFigures()], color: Colors.white.withValues(alpha: 0.55)),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }
}
