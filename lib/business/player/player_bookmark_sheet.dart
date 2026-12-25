import 'dart:async';

import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_bookmarks.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 书签面板：顶部「在当前位置加一条」，下面列出这本书的全部书签，
/// 点一条直接跳过去（集和位置都回到书签处），左滑删除。
class PlayerBookmarkSheet extends StatefulWidget {
  const PlayerBookmarkSheet({super.key});

  @override
  State<PlayerBookmarkSheet> createState() => _PlayerBookmarkSheetState();
}

class _PlayerBookmarkSheetState extends State<PlayerBookmarkSheet> {
  /// 打开面板时正在播的那本书的身份（书库 + 路径）。两台服务器同路径同集数
  /// 的书不能共用面板状态/书签列表。
  BookIdentity? _identity;
  List<WebDavBookmark> _bookmarks = const [];

  String? get _bookPath => _identity?.bookPath;

  @override
  void initState() {
    super.initState();
    _identity = WebDavPlayback.nowPlaying()?.identity;
    final bookPath = _bookPath;
    if (bookPath != null) {
      _bookmarks = WebDavBookmarks.load(bookPath, scopeKey: _identity?.scopeKey);
    }
  }

  void _addHere() {
    final now = WebDavPlayback.nowPlaying();
    final position = player.position.inMilliseconds / 1000.0;
    // 书库也要对上：面板打开后用户切到另一台服务器的同路径书，不能把书签
    // 加进旧书库。
    if (now == null || _identity == null || !WebDavPlayback.isPlaying(_identity!)) {
      // 不是在播 WebDAV 的书（或根本没在播）：明确提示，别让按钮点了没反应。
      ToastUtils.showError(context, 'webdav.bookmark_need_webdav'.tr());
      return;
    }
    final total = position.round();
    final minutes = total ~/ 60;
    final seconds = total % 60;
    final bookmark = WebDavBookmark(
      bookPath: now.bookPath,
      filePath: now.filePath,
      fileIndex: now.fileIndex,
      positionSeconds: position,
      // 默认书签名走 i18n（集数 + 分秒），不再硬编码中文格式
      label: 'webdav.bookmark_default_label'.tr(namedArgs: {
        'episode': '${now.fileIndex + 1}',
        'minutes': '$minutes',
        'seconds': seconds.toString().padLeft(2, '0'),
      }),
      episodeTitle: PlayerUtils.getCurrentMediaItem()?.title ?? '',
      createdAt: DateTime.now(),
    );
    WebDavBookmarks.add(bookmark, scopeKey: now.identity.scopeKey);
    setState(() => _bookmarks = WebDavBookmarks.load(now.bookPath, scopeKey: now.identity.scopeKey));
    ToastUtils.showSuccess(context, 'webdav.bookmark_added'.tr());
  }

  Future<void> _jumpTo(WebDavBookmark bookmark) async {
    if (_identity == null || !WebDavPlayback.isPlaying(_identity!)) {
      if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    // 不信书签里存的下标：按相对路径反查队列，书源变过（离线子集、重传）也不跳错集。
    var index = -1;
    final sequence = player.sequenceState.sequence;
    for (var i = 0; i < sequence.length; i++) {
      final tag = sequence[i].tag;
      if (tag is MediaItem && tag.extras?['webdavFilePath'] == bookmark.filePath) {
        index = i;
        break;
      }
    }
    if (index < 0) {
      if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    final seeked = await WebDavPlayback.seekTo(index, position: bookmark.positionSeconds);
    if (!mounted) return;
    if (!seeked) {
      // 跳转失败（队列失效触发重载失败）：提示用户而不是静默关面板。
      ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    // 收尾走 pause+play：completed 时 playing 是残留的 true，直接 play 会被短路哑掉。
    unawaited(PlayerUtils.ensureAudibleAfterSkip());
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.62,
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(color: AppUi.divider(context), borderRadius: BorderRadius.circular(2)),
          ),
          AppSheetHeader('webdav.bookmark_title'.tr()),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: primary,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppUi.buttonRadius)),
                  minimumSize: const Size.fromHeight(46),
                ),
                onPressed: _addHere,
                icon: const Icon(Icons.bookmark_add_rounded, size: 18),
                label: Text('webdav.bookmark_add'.tr()),
              ),
            ),
          ),
          Expanded(
            child: _bookmarks.isEmpty
                ? AppStateView(icon: Icons.bookmark_border_rounded, message: 'webdav.bookmark_empty'.tr())
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 24),
                    itemCount: _bookmarks.length,
                    itemBuilder: (context, index) {
                      final bookmark = _bookmarks[index];
                      return Dismissible(
                        key: ValueKey('bookmark-${bookmark.filePath}-${bookmark.createdAt.millisecondsSinceEpoch}'),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          color: AppUi.danger(context),
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.only(right: 28),
                          child: const Icon(Icons.delete_outline_rounded, color: Colors.white),
                        ),
                        onDismissed: (_) {
                          WebDavBookmarks.remove(_bookPath!, bookmark, scopeKey: _identity?.scopeKey);
                          setState(() =>
                              _bookmarks = WebDavBookmarks.load(_bookPath!, scopeKey: _identity?.scopeKey));
                          ToastUtils.showSuccess(context, 'webdav.bookmark_deleted'.tr());
                        },
                        child: ListTile(
                          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                          leading: AppIconBox(icon: Icons.bookmark_rounded, color: primary, size: 38),
                          title: Text(
                            bookmark.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                          ),
                          subtitle: Text(
                            [
                              if (bookmark.episodeTitle.isNotEmpty) bookmark.episodeTitle,
                              bookmark.createdAt.toString().substring(0, 16),
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                          ),
                          onTap: () => unawaited(_jumpTo(bookmark)),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
