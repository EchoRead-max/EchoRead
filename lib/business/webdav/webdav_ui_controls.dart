part of 'webdav_ui.dart';

/// 进度条/拖动条。拖动时只改显示，松手才 seek：边拖边 seek 会让流媒体不停重新缓冲。
class AppSeekBar extends StatefulWidget {
  const AppSeekBar({
    super.key,
    required this.duration,
    required this.position,
    required this.buffered,
    required this.onSeek,
    this.dragTarget,
    this.activeColor,
    this.trackColor,
    this.height = 34,
    this.trackHeight = 9,
  });

  final Duration duration;
  final Duration position;

  /// 已经缓冲到的位置。
  final Duration buffered;
  final ValueChanged<Duration> onSeek;

  /// 拖动落点往外报：按下/移动时报落点时长，松手/取消时报 null。
  /// 播放页用它把下方「已播/剩余」标签临时换成落点时间；不传就维持老行为。
  final ValueNotifier<Duration?>? dragTarget;
  final Color? activeColor;
  final Color? trackColor;
  final double height;

  /// 轨道粗细。播放页用 8-10 的粗圆角轨道。
  final double trackHeight;

  @override
  State<AppSeekBar> createState() => _AppSeekBarState();
}

class _AppSeekBarState extends State<AppSeekBar> {
  /// 拖动中的目标位置（毫秒）；不为 null 时进度条显示它而不是真实播放位置。
  double? _dragMs;

  double get _maxMs => math.max(1.0, widget.duration.inMilliseconds.toDouble());

  double _msAt(Offset local, double width) =>
      (local.dx / math.max(1.0, width)).clamp(0.0, 1.0) * _maxMs;

  @override
  Widget build(BuildContext context) {
    final active = widget.activeColor ?? Theme.of(context).colorScheme.primary;
    final track = widget.trackColor ?? AppUi.seekTrack(context);
    final shownMs = math.min(
      _dragMs ?? widget.position.inMilliseconds.toDouble(),
      _maxMs,
    );
    final shownFactor = (shownMs / _maxMs).clamp(0.0, 1.0);
    final bufferedFactor = (widget.buffered.inMilliseconds / _maxMs).clamp(
      0.0,
      1.0,
    );
    final dragging = _dragMs != null;
    final trackRadius = BorderRadius.circular(widget.trackHeight / 2);

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            final target = _msAt(event.localPosition, width);
            setState(() => _dragMs = target);
            widget.dragTarget?.value = Duration(milliseconds: target.round());
          },
          onPointerMove: (event) {
            final target = _msAt(event.localPosition, width);
            setState(() => _dragMs = target);
            widget.dragTarget?.value = Duration(milliseconds: target.round());
          },
          onPointerUp: (event) {
            // 用拖动过程中最后算出的目标点（松手触点常有轻微抖动/偏移），
            // 并且先把状态清干净再回调：回调里若触发父层移除本组件，也不会再 setState。
            final target = _dragMs ?? _msAt(event.localPosition, width);
            setState(() => _dragMs = null);
            widget.dragTarget?.value = null;
            widget.onSeek(Duration(milliseconds: target.round()));
          },
          onPointerCancel: (_) {
            setState(() => _dragMs = null);
            widget.dragTarget?.value = null;
          },
          child: SizedBox(
            height: widget.height,
            child: Center(
              child: SizedBox(
                height: widget.trackHeight,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: track,
                        borderRadius: trackRadius,
                      ),
                    ),
                    FractionallySizedBox(
                      widthFactor: bufferedFactor,
                      child: Container(
                        decoration: BoxDecoration(
                          color: active.withValues(alpha: 0.35),
                          borderRadius: trackRadius,
                        ),
                      ),
                    ),
                    FractionallySizedBox(
                      widthFactor: shownFactor,
                      child: Container(
                        decoration: BoxDecoration(
                          color: active,
                          borderRadius: trackRadius,
                        ),
                      ),
                    ),
                    // 圆钮跟着进度走；拖动时放大。
                    FractionallySizedBox(
                      widthFactor: shownFactor,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 140),
                          width: dragging ? 20 : 14,
                          height: dragging ? 20 : 14,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: dragging ? 10 : 5,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 播放中的三根跳条；暂停时静止。
class PlayingIndicator extends StatefulWidget {
  const PlayingIndicator({super.key, required this.playing, this.color});

  final bool playing;
  final Color? color;

  @override
  State<PlayingIndicator> createState() => _PlayingIndicatorState();
}

class _PlayingIndicatorState extends State<PlayingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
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
  void didUpdateWidget(covariant PlayingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    if (widget.playing && !_reduceMotion) {
      if (!_controller.isAnimating) _controller.repeat();
    } else {
      _controller.stop();
      _controller.value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? Theme.of(context).colorScheme.primary;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final phase = _controller.value * 2 * math.pi;
        return Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 2),
              Container(
                width: 3,
                height: 4 + 10 * (0.5 + 0.5 * math.sin(phase + i * 1.3)),
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
