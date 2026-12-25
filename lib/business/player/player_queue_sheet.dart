import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

/// 播放列表：点一条跳过去。点正在播的那条只切换播放/暂停，不从头放。
///
/// 打开时自动滚到正在播的那一集附近——几百集的书，不滚的话当前那一集在很下面，
/// 每次都要自己找。
class PlayerQueueSheet extends StatefulWidget {
  const PlayerQueueSheet({super.key});

  /// 一行大约多高（两行字加上下留白），只用来估打开时的滚动位置。
  static const double _rowHeight = 58;

  @override
  State<PlayerQueueSheet> createState() => _PlayerQueueSheetState();
}

class _PlayerQueueSheetState extends State<PlayerQueueSheet> {
  late final ScrollController _scroll = ScrollController(
    // 当前是第 1、2 集时会算出负数，必须夹到 0，否则滚动位置断言崩溃。
    initialScrollOffset: math.max(0.0, ((player.currentIndex ?? 0) - 2) * PlayerQueueSheet._rowHeight),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onTap(int index, {required bool isCurrent}) {
    if (isCurrent) {
      // 播到末尾时 playing 仍为 true、play() 不重启：回卷到开头重播。
      if (player.processingState == ProcessingState.completed) {
        WebDavPlayback.noteUserPlay();
        unawaited(WebDavPlayback.replayFromStart());
        return;
      }
      if (player.playing) {
        WebDavPlayback.noteUserPause();
        unawaited(PlayerUtils.pause());
      } else {
        WebDavPlayback.noteUserPlay();
        PlayerUtils.startPlayback();
      }
      return;
    }
    WebDavPlayback.noteUserPlay();
    if (WebDavPlayback.isCurrentSource) {
      // WebDAV 的书：出错后的队列是空的，直接 seek 不起作用，交给它判断要不要重新载入。
      // 收尾走 pause+play：completed 时 playing 是残留的 true，直接 play 会被短路哑掉。
      unawaited(WebDavPlayback.seekTo(index).then((_) {
        unawaited(PlayerUtils.ensureAudibleAfterSkip());
      }).catchError((Object e) {
        // seekTo 内部要重列目录/重装队列，失败不能变成未捕获异步错误。
        LogUtils.loge('PLAYER', 'queue seek failed: $e');
      }));
      return;
    }
    unawaited(PlayerUtils.seek(Duration.zero, index: index));
    unawaited(PlayerUtils.ensureAudibleAfterSkip());
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Stack(
        children: [
          Column(
            children: [
              const SizedBox(height: 10),
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(color: AppUi.divider(context), borderRadius: BorderRadius.circular(2)),
              ),
              AppSheetHeader('player.playlist'.tr()),
              Expanded(
                child: StreamBuilder<SequenceState?>(
                  // 必须跟 sequenceStateStream：partial 队列升级/补缓存会整体换
                  // sequence，但 currentIndex 常常不变；只听 indexStream 的话，
                  // 打开着的队列面板会一直显示旧的那几集。
                  stream: player.sequenceStateStream,
                  initialData: player.sequenceState,
                  builder: (context, sequenceSnapshot) {
                    final now = sequenceSnapshot.data ?? player.sequenceState;
                    final currentIndex = now.currentIndex ?? -1;
                    final sequence = now.sequence;
                    if (sequence.isEmpty) {
                      return AppStateView(icon: Icons.queue_music_rounded, message: 'player.queue_empty'.tr());
                    }
                    // 播放/暂停只改 playerState，不改当前下标：跳条要另外跟着它走，
                    // 不然暂停之后还一直在跳。
                    return StreamBuilder<PlayerState>(
                      stream: player.playerStateStream,
                      initialData: player.playerState,
                      builder: (context, stateSnapshot) {
                        final playing = stateSnapshot.data?.playing ?? false;
                        return ListView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.only(bottom: 16),
                          itemCount: sequence.length,
                          itemBuilder: (context, index) {
                            final tag = sequence[index].tag;
                            return _buildRow(
                              context,
                              tag is MediaItem ? tag : null,
                              index: index,
                              isCurrent: index == currentIndex,
                              playing: playing,
                              played: currentIndex >= 0 && index < currentIndex,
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
          // 一键定位到正在播的那一集：几百集的书翻远了之后一键回到当前位置。
          Positioned(
            right: 14,
            bottom: 14,
            child: FloatingActionButton.small(
              heroTag: 'queue_locate',
              tooltip: 'player.queue_locate'.tr(),
              backgroundColor: AppUi.primaryContainer(context),
              foregroundColor: Theme.of(context).colorScheme.primary,
              onPressed: () {
                if (!_scroll.hasClients) return;
                final index = player.currentIndex ?? 0;
                _scroll.animateTo(
                  math.max(0.0, index * PlayerQueueSheet._rowHeight),
                  duration: const Duration(milliseconds: 320),
                  curve: Curves.easeOutCubic,
                );
              },
              child: const Icon(Icons.my_location_rounded),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    MediaItem? item, {
    required int index,
    required bool isCurrent,
    required bool playing,
    required bool played,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      onTap: () => _onTap(index, isCurrent: isCurrent),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
        child: Row(
          children: [
            SizedBox(
              width: 30,
              child: Center(
                child: isCurrent
                    ? PlayingIndicator(playing: playing, color: primary)
                    : played
                        ? Icon(Icons.check_rounded, size: 17, color: AppUi.success(context))
                        : Text(
                            '${index + 1}',
                            style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                          ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item?.title ?? 'chapter.unknown'.tr(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                      color: isCurrent
                          ? primary
                          : played
                              ? AppUi.textTertiary(context)
                              : AppUi.textPrimary(context),
                    ),
                  ),
                  if (item?.album?.isNotEmpty ?? false)
                    Text(
                      item!.album!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
