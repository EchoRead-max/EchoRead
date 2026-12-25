import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 一条更新写成人话：「更新了 3 集」「更新了 1 集 · 少了 1 个文件」。
String webDavChangeSummary(WebDavChangeNotice notice) {
  final parts = <String>[
    if (notice.isShelf) ...[
      if (notice.shelfAdded.isNotEmpty)
        'webdav.change_shelf_added_list'.tr(namedArgs: {'list': _shelfNames(notice.shelfAdded)}),
      if (notice.shelfRemoved.isNotEmpty)
        'webdav.change_shelf_removed'.tr(namedArgs: {'n': '${notice.shelfRemoved.length}'}),
    ] else ...[
      if (notice.added.isNotEmpty) 'webdav.change_added'.tr(namedArgs: {'n': '${notice.added.length}'}),
      if (notice.removed > 0) 'webdav.change_removed'.tr(namedArgs: {'n': '${notice.removed}'}),
      if (notice.changed > 0) 'webdav.change_changed'.tr(namedArgs: {'n': '${notice.changed}'}),
    ],
  ];
  return parts.join(' · ');
}

/// 写给人看的书名清单：最多列三本，多了加「等 N 本」。
String _shelfNames(List<String> names) {
  final shown = names.take(3).join('、');
  if (names.length <= 3) return shown;
  return '$shown${'webdav.change_and_more'.tr(namedArgs: {'n': '${names.length - 3}'})}';
}

/// 「有更新」的提示条。书架顶上的横幅（点一下进书）和详情页列表上方的那条
/// （带一个「从新一集听」）是同一个。
class WebDavChangeNoticeBar extends StatelessWidget {
  const WebDavChangeNoticeBar({
    super.key,
    required this.notice,
    this.showTitle = true,
    this.hint,
    this.onTap,
    this.actionLabel,
    this.onAction,
    this.onDismiss,
  });

  final WebDavChangeNotice notice;

  /// 第一行写不写书名（详情页里书名就在上面，不重复）。
  final bool showTitle;

  /// 提示条下面的一行小字。
  final String? hint;

  /// 点整条。
  final VoidCallback? onTap;

  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final radius = BorderRadius.circular(12);
    final action = actionLabel != null && onAction != null
        ? TextButton(
            key: const ValueKey<String>('webdav_change_action'),
            onPressed: onAction,
            child: Text(actionLabel!.tr()),
          )
        : null;
    final dismiss = onDismiss == null
        ? null
        : TextButton(
            key: const ValueKey<String>('webdav_change_dismiss'),
            onPressed: onDismiss,
            child: Text('webdav.change_dismiss'.tr()),
          );
    return Material(
      key: const ValueKey<String>('webdav_change_bar'),
      color: AppUi.tint(context, primary, 0.14),
      borderRadius: radius,
      child: InkWell(
        key: const ValueKey<String>('webdav_change_tap'),
        borderRadius: radius,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 8, 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Icons.new_releases_rounded, size: 20, color: primary),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (showTitle)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Text(
                              notice.isShelf ? 'webdav.change_updated'.tr() : notice.bookName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: AppUi.textPrimary(context),
                              ),
                            ),
                          ),
                        Text(
                          webDavChangeSummary(notice),
                          style: TextStyle(fontSize: 13, height: 1.4, color: AppUi.textSecondary(context)),
                        ),
                      ],
                    ),
                  ),
                  if (onTap != null) Icon(Icons.chevron_right_rounded, size: 20, color: primary),
                ],
              ),
              if (hint != null)
                Padding(
                  padding: const EdgeInsets.only(left: 28, top: 2),
                  child: Text(
                    hint!,
                    style: TextStyle(fontSize: 12, height: 1.4, color: AppUi.textSecondary(context)),
                  ),
                ),
              // 按钮的字长了就折到下一行，不挤出边框。
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  ?dismiss,
                  ?action,
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
