import 'dart:convert';

import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_shelf_sections.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 重复文件检查页：书架里「认出来的书名相同」的多本书分组列出，
/// 供清理重复目录时参考。数据来自书架扫描缓存，不联网。
class WebDavDuplicatesPage extends StatelessWidget {
  const WebDavDuplicatesPage({super.key});

  /// 按「认出来的书名」分组（忽略作者——同名书不同译本也算重复候选）。
  /// 键 = 去标点小写的书名；值 = 同名书的 (路径, 显示名) 列表。
  static Map<String, List<(String, String)>> duplicateGroups(List<ShelfBook> books) {
    final groups = <String, List<(String, String)>>{};
    for (final book in books) {
      final meta = WebDavMetadata.guessFromName(book.name);
      final title = meta?.title ?? book.name;
      final key = WebDavMetadata.normalizeTitle(title);
      if (key.length <= 1) continue;
      groups.putIfAbsent(key, () => []).add((book.path, title));
    }
    return Map.fromEntries(
      groups.entries.where((entry) => entry.value.length > 1),
    );
  }

  /// 从书架扫描缓存读取全部书。走 [WebDavStore]，和书架用同一套书库隔离键。
  static List<ShelfBook> _loadShelfBooks() {
    final json = WebDavStore.loadShelf();
    if (json == null || json.isEmpty) return const [];
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return const [];
      final list = decoded['books'];
      if (list is! List) return const [];
      final result = <ShelfBook>[];
      for (final item in list) {
        if (item is! Map) continue;
        final book = ShelfBook.fromJson(Map<String, dynamic>.from(item));
        if (book != null) result.add(book);
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  @override
  Widget build(BuildContext context) {
    final books = _loadShelfBooks();
    final groups = duplicateGroups(books);
    final groupList = groups.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text('webdav.duplicates_check'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: groupList.isEmpty
          ? AppStateView(icon: Icons.copy_all_rounded, message: 'webdav.duplicates_none'.tr())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                for (final entry in groupList)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: AppCard(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AppSectionTitle(entry.value.first.$2, trailing: '${entry.value.length}'),
                          for (final (path, title) in entry.value)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 5),
                              child: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(8),
                                    child: SizedBox(
                                      width: 40,
                                      height: 54,
                                      child: BookCover(
                                        bookPath: path,
                                        label: title,
                                        radius: 8,
                                        iconSize: 16,
                                        cacheWidth: 120,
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
                                          title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.w600,
                                            color: AppUi.textPrimary(context),
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          path,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}
