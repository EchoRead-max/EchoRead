import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:echoread/business/player/subtitle_sync.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';

/// 播放页字幕 / 歌词面板：按 positionStream 高亮当前句、自动滚到当前句、
/// 支持 ±0.5s 偏移微调、点某一句跳转过去播、手动刷新重新找侧车字幕。
class PlayerSubtitleSheet extends StatefulWidget {
  const PlayerSubtitleSheet({
    super.key,
    required this.mediaItem,
    required this.positionStream,
    required this.initialPosition,
    this.onSeek,
    this.cuesLoader,
  });

  final MediaItem? mediaItem;
  final Stream<Duration> positionStream;
  final Duration initialPosition;
  final void Function(Duration target)? onSeek;

  /// 测试可注入的字幕加载器（默认走 SubtitleLoader.loadForMediaItem）。
  final Future<List<SubtitleCue>> Function(MediaItem? item, {bool forceRefresh})? cuesLoader;

  @override
  State<PlayerSubtitleSheet> createState() => _PlayerSubtitleSheetState();
}

class _PlayerSubtitleSheetState extends State<PlayerSubtitleSheet> {
  late Future<List<SubtitleCue>> _future;
  int _offsetMs = 0;
  int _lastAutoScrolled = -1;
  final Map<int, GlobalKey> _lineKeys = <int, GlobalKey>{};

  Future<List<SubtitleCue>> _load({bool forceRefresh = false}) {
    final loader = widget.cuesLoader;
    if (loader != null) return loader(widget.mediaItem, forceRefresh: forceRefresh);
    return SubtitleLoader.loadForMediaItem(widget.mediaItem, forceRefresh: forceRefresh);
  }

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  void _refresh() {
    setState(() {
      _lastAutoScrolled = -1;
      _lineKeys.clear();
      _future = _load(forceRefresh: true);
    });
  }

  void _adjustOffset(int deltaMs) {
    setState(() => _offsetMs += deltaMs);
  }

  String _formatOffset() {
    final seconds = _offsetMs / 1000.0;
    final sign = seconds > 0 ? '+' : '';
    return '$sign${seconds.toStringAsFixed(1)}s';
  }

  void _scheduleAutoScroll(int activeIndex) {
    if (activeIndex < 0 || activeIndex == _lastAutoScrolled) return;
    _lastAutoScrolled = activeIndex;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _lineKeys[activeIndex]?.currentContext;
      if (ctx == null || !ctx.mounted) return;
      unawaited(Scrollable.ensureVisible(
        ctx,
        alignment: 0.42,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ));
    });
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 8, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'player.subtitles'.tr(),
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                  ),
                ),
                IconButton(
                  key: const ValueKey<String>('subtitle_refresh'),
                  tooltip: 'player.subtitle_refresh'.tr(),
                  onPressed: _refresh,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                Text('player.subtitle_offset'.tr(), style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    OutlinedButton(
                      key: const ValueKey<String>('subtitle_offset_minus'),
                      onPressed: () => _adjustOffset(-500),
                      child: const Text('-0.5s'),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Text(
                        _formatOffset(),
                        key: const ValueKey<String>('subtitle_offset_label'),
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: primary),
                      ),
                    ),
                    OutlinedButton(
                      key: const ValueKey<String>('subtitle_offset_plus'),
                      onPressed: () => _adjustOffset(500),
                      child: const Text('+0.5s'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: FutureBuilder<List<SubtitleCue>>(
              future: _future,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: AppLoadingIndicator());
                }
                final cues = snapshot.data ?? const <SubtitleCue>[];
                if (cues.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(28),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.lyrics_outlined, size: 40, color: AppUi.textTertiary(context)),
                        const SizedBox(height: 12),
                        Text(
                          'player.subtitle_empty'.tr(),
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 14, height: 1.5, color: AppUi.textSecondary(context)),
                        ),
                      ],
                    ),
                  );
                }
                return StreamBuilder<Duration>(
                  stream: widget.positionStream,
                  initialData: widget.initialPosition,
                  builder: (context, posSnapshot) {
                    final posMs = posSnapshot.data?.inMilliseconds ?? 0;
                    final active = SubtitleParser.indexAt(cues, posMs, offsetMs: _offsetMs);
                    _scheduleAutoScroll(active);
                    return ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                      itemCount: cues.length,
                      itemBuilder: (context, index) {
                        final cue = cues[index];
                        final isActive = index == active;
                        var key = _lineKeys[index];
                        if (key == null) {
                          key = GlobalKey(debugLabel: 'subtitle_$index');
                          _lineKeys[index] = key;
                        }
                        return Padding(
                          key: key,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: InkWell(
                            key: ValueKey<String>('subtitle_cue_$index'),
                            onTap: widget.onSeek == null
                                ? null
                                : () => widget.onSeek!(
                                      Duration(milliseconds: (cue.startMs + _offsetMs).clamp(0, 1 << 31)),
                                    ),
                            child: Text(
                              cue.text,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: isActive ? 18 : 15,
                                height: 1.45,
                                fontWeight: isActive ? FontWeight.w700 : FontWeight.w400,
                                color: isActive ? primary : AppUi.textSecondary(context),
                              ),
                            ),
                          ),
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
    );
  }
}
