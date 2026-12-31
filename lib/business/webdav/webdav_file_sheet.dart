import 'dart:async';
import 'dart:io';

import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_embedded.dart';
import 'package:echoread/business/webdav/webdav_audio_health.dart';
import 'package:echoread/business/webdav/webdav_audio_info.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 章节名；写章的工具没起名字时按序号叫。
String webdavChapterLabel(WebDavChapter chapter, int index) => chapter.title.isNotEmpty
    ? chapter.title
    : 'webdav.chapter_untitled'.tr(namedArgs: {'n': '${index + 1}'});

/// 章节行下面那行小字：时长；终点不明的（最后一章没写）写从哪儿开始。
String webdavChapterSubtitle(WebDavChapter chapter) {
  final duration = chapter.durationSeconds;
  if (duration > 0) return AppUi.formatSeconds(duration);
  return 'webdav.chapter_start_at'.tr(namedArgs: {'t': AppUi.formatSeconds(chapter.startSeconds)});
}

/// 长按某一集弹出的面板：这个文件里的内嵌章节（点一章直接跳过去）和音频信息。
///
/// 多文件的书不逐个翻章节，哪个文件带章节只有问过才知道：这里现读，读到的
/// 交给 [onLoaded] 记回详情页。
class WebDavFileSheet extends StatefulWidget {
  const WebDavFileSheet({
    super.key,
    required this.config,
    required this.bookPath,
    required this.file,
    required this.allowNetwork,
    required this.onChapter,
    this.chapters,
    this.current = -1,
    this.onLoaded,
  });

  final WebDavConfig config;
  final String bookPath;
  final WebDavEntry file;
  final bool allowNetwork;

  /// 已经读过的章节；null = 还没读，打开面板时读。
  final List<WebDavChapter>? chapters;

  /// 正在播的是第几章；不是这个文件在播时是 -1。
  final int current;

  /// 现读的结果（null = 读不了），给调用方记下来。
  final ValueChanged<List<WebDavChapter>?>? onLoaded;

  /// 点了一章：调用方负责跳过去播放，面板自己关。
  final ValueChanged<WebDavChapter> onChapter;

  @override
  State<WebDavFileSheet> createState() => _WebDavFileSheetState();
}

class _WebDavFileSheetState extends State<WebDavFileSheet> {
  static const _loading = Object();

  /// 章节：[_loading] 读着，null 读不了，空表没有。
  Object? _chapters;

  /// 音频信息：[_loading] 读着，null 这个文件没缓存过（看不了）。
  Object? _info = _loading;

  /// 体检结论：null 没问题 / 没查；别的值是原因的 i18n key。
  String? _health;

  @override
  void initState() {
    super.initState();
    final known = widget.chapters;
    if (known != null) {
      _chapters = known;
    } else {
      _chapters = _loading;
      unawaited(_loadChapters());
    }
    // 清单上就看得出来的：空文件不用等体检。
    if ((widget.file.contentLength ?? 1) == 0 && _health == null) _health = 'webdav.health_empty';
    unawaited(_loadInfo());
  }

  Future<void> _loadChapters() async {
    final result = await WebDavChapters.loadFile(
      config: widget.config,
      bookPath: widget.bookPath,
      entry: widget.file,
      allowNetwork: widget.allowNetwork,
    );
    if (!mounted) return;
    setState(() => _chapters = result?.chapters);
    widget.onLoaded?.call(result?.chapters);
    if (result == null) unawaited(_probeHealth());
  }

  /// 章节读不出来：看一眼这个文件的开头是不是音频，给用户一句人话原因
  /// （章节读不出来也可能是「本来就没有章节」，所以只在这之后才查）。
  Future<void> _probeHealth() async {
    if (!widget.allowNetwork || _health != null) return;
    final issue = await WebDavAudioHealth.probe(WebDavApi(widget.config), widget.file);
    if (!mounted || _health != null) return;
    setState(() => _health = issue?.reasonKey);
  }

  /// 音频信息只认已缓存的本地文件：从文件头解析（编码 / 采样率 / 码率 / 声道）。
  Future<void> _loadInfo() async {
    AudioTrackInfo? info;
    try {
      final dir = await WebDavCacheManager.existingBookDir(
        widget.bookPath,
        scopeKey: WebDavApi(widget.config).scopeKey,
      );
      if (dir != null) {
        final path = WebDavCacheManager.localFilePath(dir, widget.file.relPathUnder(widget.bookPath));
        if (await File(path).exists()) info = WebDavAudioInfo.parseFile(path);
      }
    } catch (_) {
      // 目录都拿不到：按「看不了」处理。
    }
    if (mounted) setState(() => _info = info);
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final size = file.contentLength;
    final chapters = _chapters;
    final info = _info;
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetHeader(
            displayName(file.name),
            subtitle: size == null ? null : AppUi.formatBytes(size),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              children: [
                AppSectionTitle(
                  'webdav.embedded_in_file'.tr(),
                  trailing: chapters is List<WebDavChapter> && chapters.isNotEmpty ? '${chapters.length}' : null,
                ),
                if (identical(chapters, _loading))
                  _hint('webdav.loading'.tr())
                else if (chapters == null)
                  _hint('webdav.embedded_unavailable'.tr())
                else if (chapters is List<WebDavChapter> && chapters.isEmpty)
                  _hint('webdav.embedded_none'.tr())
                else
                  for (var i = 0; i < (chapters as List<WebDavChapter>).length; i++)
                    _buildChapterRow(context, chapters, i),
                if (_health != null)
                  Padding(
                    key: const ValueKey<String>('file_sheet_health'),
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
                    child: Row(
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 16, color: AppUi.warning(context)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _health!.tr(),
                            style: TextStyle(fontSize: 13, height: 1.5, color: AppUi.warning(context)),
                          ),
                        ),
                      ],
                    ),
                  ),
                const Divider(height: 32),
                AppSectionTitle('webdav.audio_info'.tr()),
                if (identical(info, _loading))
                  _hint('webdav.loading'.tr())
                else if (info is! AudioTrackInfo)
                  _hint('webdav.audio_info_unavailable'.tr())
                else
                  ..._audioInfoRows(context, info, size),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _hint(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
        child: Text(text, style: TextStyle(fontSize: 13, height: 1.5, color: AppUi.textSecondary(context))),
      );

  Widget _buildChapterRow(BuildContext context, List<WebDavChapter> chapters, int index) {
    final chapter = chapters[index];
    final primary = Theme.of(context).colorScheme.primary;
    final isCurrent = widget.current == index;
    return InkWell(
      key: ValueKey<String>('file_sheet_chapter_$index'),
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        Navigator.of(context).pop();
        widget.onChapter(chapter);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: isCurrent ? AppUi.primaryContainer(context) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 34,
              child: Center(
                child: isCurrent
                    ? Icon(Icons.graphic_eq_rounded, size: 18, color: primary)
                    : Text(
                        '${index + 1}',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: AppUi.textTertiary(context)),
                      ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                webdavChapterLabel(chapter, index),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14.5,
                  height: 1.35,
                  fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                  color: isCurrent ? primary : AppUi.textPrimary(context),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              webdavChapterSubtitle(chapter),
              style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context)),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _audioInfoRows(BuildContext context, AudioTrackInfo info, int? size) {
    return [
      for (final (label, value) in [
        ('webdav.audio_codec', info.codec),
        ('webdav.audio_sample_rate', '${info.sampleRate} Hz'),
        ('webdav.audio_bitrate', info.bitrateKbps > 0 ? '${info.bitrateKbps} kbps' : '—'),
        ('webdav.audio_channels', info.channels == 1 ? 'webdav.audio_mono'.tr() : 'webdav.audio_stereo'.tr()),
        if (size != null) ('webdav.audio_size', AppUi.formatBytes(size)),
      ])
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              SizedBox(
                width: 88,
                child: Text(label.tr(), style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
              ),
              Expanded(
                child: Text(
                  value,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                ),
              ),
            ],
          ),
        ),
    ];
  }
}
