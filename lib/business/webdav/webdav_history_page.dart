import 'dart:async';

import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_listen_ui.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:echoread/business/utils/page_jump_throttle.dart';

/// 播放历史：按天分组列出听过的每一集，最新的在前。点一行进书的详情页，
/// 右边的播放键接着听那一集；左滑删一条。
class WebDavHistoryPage extends StatelessWidget {
  const WebDavHistoryPage({super.key, required this.config, this.embedded = false});

  final WebDavConfig config;
  final bool embedded;

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('webdav.history_clear'.tr()),
        content: Text('webdav.history_clear_confirm'.tr()),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text('webdav.cancel'.tr())),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('webdav.confirm'.tr(), style: TextStyle(color: AppUi.danger(context))),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    WebDavListenLog.clearHistory();
    ToastUtils.showSuccess(context, 'webdav.history_cleared'.tr());
  }

  /// 历史续播起播位置：本机当前保存进度正好在这一集且未完成 → 用本机进度；
  /// 否则（比如本机已经听到后面别的集了）回退历史条目记录的那集当时位置。
  static double resolveResumeSeconds({
    required WebDavProgress? progress,
    required String filePath,
    required double historyPositionSeconds,
  }) {
    final progressRel = progress != null
        ? (progress.filePath.isNotEmpty ? progress.filePath : progress.fileName)
        : '';
    if (progress != null &&
        !progress.isFinished &&
        progressRel == filePath &&
        progress.positionInFile > 0) {
      return progress.positionInFile;
    }
    if (historyPositionSeconds.isFinite && historyPositionSeconds > 0) return historyPositionSeconds;
    return 0;
  }

  static String _formatPosition(double seconds) {
    final total = seconds.round();
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  /// 接着听这一集：这一集有存过的进度就从进度处开始。
  static Future<void> playEntry(BuildContext context, WebDavConfig config, PlayHistoryEntry entry) async {
    var files = <WebDavEntry>[];
    // 子文件夹太多没全展开/名字有冲突/列目录失败：都按不完整清单处理，
    // 不然自动缓存和「整本听完」会把缺角的列表当整本。
    var partial = false;
    try {
      // 与书架/文件夹/缓存页共用统一清单与集序（离线自动退磁盘缓存）。
      final playlist = await WebDavPlayback.loadPlaylist(config, entry.bookPath);
      files = playlist.files;
      partial = playlist.partial;
    } catch (_) {
      // 离线且一集缓存都没有：保持空清单，下面提示失败。
      files = const <WebDavEntry>[];
      partial = true;
    }
    if (!context.mounted) return;
    if (files.isEmpty) {
      ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    var index = files.indexWhere((file) => file.relPathUnder(entry.bookPath) == entry.filePath);
    if (index < 0) index = 0;
    final progress = WebDavStore.loadProgress(entry.bookPath, scopeKey: WebDavApi(config).scopeKey);
    final seekSeconds = resolveResumeSeconds(
      progress: progress,
      filePath: entry.filePath,
      historyPositionSeconds: entry.positionSeconds,
    );
    // 用户明确点播：记录播放意图，清掉睡眠定时留下的「已停下」标记。
    WebDavPlayback.noteUserPlay();
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: entry.bookPath,
      bookName: entry.bookName,
      audioFiles: files,
      startIndex: index,
      seekSeconds: seekSeconds,
      partialList: partial,
    );
    if (!context.mounted) return;
    if (result == WebDavPlayResult.failed) {
      ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    unawaited(openPlayerPage());
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: !embedded,
        toolbarHeight: 64,
        title: Text('webdav.history_title'.tr(), style: AppUi.pageTitleStyle(context)),
        actions: [
          ValueListenableBuilder<int>(
            valueListenable: WebDavListenLog.revision,
            builder: (context, _, _) => IconButton(
              tooltip: 'webdav.history_clear'.tr(),
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: WebDavListenLog.history().isEmpty
                  ? null
                  : () => unawaited(_confirmClear(context)),
            ),
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: WebDavListenLog.revision,
        builder: (context, _, _) => _buildList(context),
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final entries = WebDavListenLog.history();
    if (entries.isEmpty) {
      return AppStateView(icon: Icons.history_rounded, message: 'webdav.history_empty'.tr());
    }
    final now = DateTime.now();
    final items = <Object>[];
    DateTime? lastDay;
    for (final entry in entries) {
      final day = DateTime(entry.at.year, entry.at.month, entry.at.day);
      if (lastDay != day) {
        items.add(_DayHeader(historyDayText(day, now: now)));
        lastDay = day;
      }
      items.add(entry);
    }
    return ListView.builder(
      padding: const EdgeInsets.only(top: 4, bottom: 24),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        if (item is _DayHeader) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
            child: Text(
              item.label,
              style: AppUi.sectionTitleStyle(context),
            ),
          );
        }
        final entry = item as PlayHistoryEntry;
        return _HistoryRow(
          key: ValueKey('history-${entry.playKey}-${entry.at.millisecondsSinceEpoch}'),
          entry: entry,
          config: config,
        );
      },
    );
  }
}

class _DayHeader {
  const _DayHeader(this.label);

  final String label;
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({super.key, required this.entry, required this.config});

  final PlayHistoryEntry entry;
  final WebDavConfig config;

  @override
  Widget build(BuildContext context) {
    final meta = WebDavMetadata.display(entry.bookPath, entry.bookName);
    return Dismissible(
      key: ValueKey('dismiss-${entry.playKey}-${entry.at.millisecondsSinceEpoch}'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: AppUi.danger(context),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 28),
        child: const Icon(Icons.delete_outline_rounded, color: Colors.white),
      ),
      // 滑出去之后在 onDismissed 里删：列表随后重建，这一行就没了。
      onDismissed: (_) {
        WebDavListenLog.removeHistory(entry);
        if (context.mounted) ToastUtils.showSuccess(context, 'webdav.history_deleted'.tr());
      },
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () {
            if (!PageJumpThrottle.shared.allow('history-play:${entry.playKey}')) return;
            unawaited(WebDavHistoryPage.playEntry(context, config, entry));
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppUi.rowCoverRadius),
                  child: SizedBox(
                    // 3:4 小封面。
                    width: 50,
                    height: 66,
                    child: BookCover(
                      bookPath: entry.bookPath,
                      config: config,
                      metaCoverUrl: meta.coverUrl,
                      label: meta.title,
                      radius: AppUi.rowCoverRadius,
                      iconSize: 18,
                      cacheWidth: 150,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        meta.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        entry.positionSeconds >= 1
                            ? '${hhmm(entry.at)} · ${WebDavHistoryPage._formatPosition(entry.positionSeconds)}'
                            : hhmm(entry.at),
                        style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context)),
                      ),
                    ],
                  ),
                ),
                // 圆形播放键：视觉与命中区均为 44pt。
                SizedBox(
                  width: 44,
                  height: 44,
                  child: Material(
                    color: Theme.of(context).colorScheme.primary,
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => unawaited(WebDavHistoryPage.playEntry(context, config, entry)),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        // 白图标压珊瑚主色对比度不足：用主题的 onPrimary（深墨）。
                        child: Icon(
                          Icons.play_arrow_rounded,
                          size: 24,
                          color: Theme.of(context).colorScheme.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
