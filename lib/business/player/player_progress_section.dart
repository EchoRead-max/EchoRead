import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:flutter/material.dart';

/// 播放进度：已缓冲/已播放两层轨道 + 可拖动的圆钮，下面是「已播 / 剩余」。
///
/// 位置、时长、缓冲都只影响这一小块，所以三个流都订阅在这里，不牵动整页重绘。
class PlayerProgressSection extends StatelessWidget {
  const PlayerProgressSection({super.key, required this.onSeek});

  final ValueChanged<Duration> onSeek;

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
                      onSeek: onSeek,
                      // 参考播放页：粗圆角轨道、已播珊瑚、深棕轨道、白色圆钮。
                      activeColor: Theme.of(context).colorScheme.primary,
                      trackColor: AppUi.seekTrack(context),
                      height: 42,
                      trackHeight: 9,
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Row(
                        children: [
                          Text(
                            AppUi.formatDuration(position),
                            style: TextStyle(fontSize: 12.5, fontFeatures: const [FontFeature.tabularFigures()], color: Colors.white.withValues(alpha: 0.7)),
                          ),
                          const Spacer(),
                          Text(
                            '-${AppUi.formatDuration(duration - position)}',
                            style: TextStyle(fontSize: 12.5, fontFeatures: const [FontFeature.tabularFigures()], color: Colors.white.withValues(alpha: 0.55)),
                          ),
                        ],
                      ),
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
