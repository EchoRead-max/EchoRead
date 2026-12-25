import 'dart:async';
import 'dart:io';

import 'package:echoread/business/events/play_button_state.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

// 旧 import 路径兼容：PlayButtonState 已上移到 events 层，此处 re-export。
export 'package:echoread/business/events/play_button_state.dart';

class AnimatedPlayButton extends StatefulWidget {
  final double size;
  final Color? color;
  final PlayButtonState state;
  final VoidCallback? onTap;
  final bool usePause;

  const AnimatedPlayButton({super.key, this.size = 64, this.color, required this.state, this.onTap, this.usePause = true});

  @override
  State<AnimatedPlayButton> createState() => _AnimatedPlayButtonState();
}

class _AnimatedPlayButtonState extends State<AnimatedPlayButton> with TickerProviderStateMixin {
  late AnimationController _coverRotationController;
  late AnimationController _iconRotationController;
  double _scale = 1.0;
  StreamSubscription? _indexStreamSubscription;

  Widget? coverArt;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _coverRotationController = AnimationController(vsync: this, duration: Duration(seconds: 10), lowerBound: 0, upperBound: 1);
    _iconRotationController = AnimationController(vsync: this, duration: Duration(seconds: 5), lowerBound: 0, upperBound: 1);

    _updateCoverRotationState();

    final initialTag = player.sequenceState.currentSource?.tag;
    if (initialTag is MediaItem) coverArt = _coverOf(initialTag);

    _indexStreamSubscription = player.currentIndexStream.listen((index) {
      if (index != null && index < player.sequence.length) {
        final audioSource = player.sequence[index];
        final tag = audioSource.tag;
        // 不是 WebDAV 的源可能没带 MediaItem tag：别让一个转型异常打断整个监听。
        if (tag is MediaItem && tag.artUri != null) {
          if (mounted) {
            setState(() {
              // 封面要么是公开图床（带 Referer），要么是本地安全缓存文件；
              // 认证头不会出现在 MediaItem.artHeaders 里（见 WebDavPlayback._load）。
              coverArt = _coverOf(tag);
            });
            // 封面是这一拍才拿到的：之前按「没有封面」停下的旋转要重新启动。
            _updateCoverRotationState();
          }
        } else {
          if (mounted) {
            setState(() {
              coverArt = null;
            });
            _updateCoverRotationState();
          }
        }
      } else {
        if (mounted) {
          setState(() {
            coverArt = null;
          });
          _updateCoverRotationState();
        }
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (reduce != _reduceMotion) {
      _reduceMotion = reduce;
      _updateCoverRotationState();
    }
  }

  /// 本地缓存封面直接读文件；公开图床走网络。两者都不带 WebDAV 认证头。
  /// 坏图/离线统一回退到空占位，不再把错误图标画在圆形封面里。
  static Widget? _coverOf(MediaItem tag) {
    final uri = tag.artUri;
    if (uri == null) return null;
    if (uri.scheme == 'file') {
      return Image.file(
        File.fromUri(uri),
        cacheWidth: 256,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      );
    }
    return Image.network(
      uri.toString(),
      headers: tag.artHeaders,
      cacheWidth: 256,
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    );
  }

  @override
  void didUpdateWidget(covariant AnimatedPlayButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateCoverRotationState();
  }

  void _updateCoverRotationState() {
    if (_reduceMotion) {
      _coverRotationController.stop();
      _iconRotationController.stop();
      _iconRotationController.reset();
      return;
    }
    if (widget.state == PlayButtonState.playing && coverArt != null) {
      _coverRotationController.repeat();
      _iconRotationController.stop();
      _iconRotationController.reset();
    } else if (widget.state == PlayButtonState.loading || widget.state == PlayButtonState.buffing) {
      _coverRotationController.stop();
      _iconRotationController.repeat();
    } else {
      _coverRotationController.stop();
      _iconRotationController.stop();
      _iconRotationController.reset();
    }
  }

  @override
  void dispose() {
    _indexStreamSubscription?.cancel();
    _coverRotationController.dispose();
    _iconRotationController.dispose();
    super.dispose();
  }

  Widget _buildIcon() {
    IconData? iconData = Icons.pause;
    switch (widget.state) {
      case PlayButtonState.playing:
        iconData = widget.usePause?Icons.pause:null;
        break;
      case PlayButtonState.paused:
        iconData = Icons.play_arrow;
        break;
      case PlayButtonState.loading:
        iconData = Icons.sync_sharp;
        break;
      case PlayButtonState.buffing:
        iconData = Icons.sync_sharp;
        break;
      case PlayButtonState.none:
        iconData = Icons.play_arrow;
        break;
    }
    return Stack(
      children: [
        coverArt != null
            ? Center(
                child: RotationTransition(
                  turns: _coverRotationController,
                  child: ClipOval(
                    child: SizedBox(
                      width: widget.size * 0.8,
                      height: widget.size * 0.8,
                      child: coverArt,
                    ),
                  ),
                ),
              )
            : const SizedBox.shrink(),
        Center(
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: coverArt==null?0.0:0.2),
                  blurRadius: 8,
                  spreadRadius: 1,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: RotationTransition(
              turns: _iconRotationController,
              child: Icon(iconData),
            )
            // Icon(iconData),
          ),
        ),
      ],
    );
  }

  void _onTapDown(_) {
    setState(() => _scale = 0.9);
  }

  void _onTapUp(_) {
    setState(() => _scale = 1.0);
    widget.onTap?.call();
  }

  void _onTapCancel() {
    setState(() => _scale = 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final resolvedColor = widget.color ?? scheme.primary;
    final label = widget.state == PlayButtonState.playing
        ? 'player.pause'.tr()
        : 'player.play'.tr();
    return Semantics(
      button: true,
      label: label,
      child: ExcludeSemantics(
        child: GestureDetector(
          onTapDown: _onTapDown,
          onTapUp: _onTapUp,
          onTapCancel: _onTapCancel,
          child: AnimatedScale(
            scale: _scale,
            duration: const Duration(milliseconds: 120),
            child: Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                color: resolvedColor,
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: resolvedColor.withValues(alpha: 0.4), blurRadius: 8, offset: const Offset(0, 4))],
              ),
              child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  transitionBuilder: (child, animation) {
                    return ScaleTransition(
                      scale: animation,
                      child: FadeTransition(opacity: animation, child: child),
                    );
                  },
                  child: IconTheme(
                    data: IconThemeData(color: scheme.onPrimary, size: widget.size * 0.5),
                    child: _buildIcon(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}