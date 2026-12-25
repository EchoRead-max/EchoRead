import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 书架上的一本书。
class ShelfBook {
  const ShelfBook({required this.path, required this.name, required this.section});

  /// 规范路径（已解码、以 / 开头、不带末尾斜杠）。
  final String path;
  final String name;

  /// 所属分类：一级文件夹名。书直接挂在根目录时就是书名。
  final String section;

  Map<String, dynamic> toJson() => {'p': path, 'n': name, 's': section};

  static ShelfBook? fromJson(Object? json) {
    if (json is! Map) return null;
    final path = json['p'];
    final name = json['n'];
    if (path is! String || name is! String || path.isEmpty || name.isEmpty) return null;
    return ShelfBook(path: path, name: name, section: json['s'] is String ? json['s'] as String : name);
  }
}

/// 书架筛选的状态片：全部 / 在听 / 听完 / 离线可听（= 整本已缓存）。
enum ShelfFilterStatus { all, listening, finished, offline }

/// 筛选抽屉与书架共享的单一筛选状态（状态 + 分类 + 排序）。
///
/// 抽屉里改动通过 copyWith 即时回调给书架刷新；[cleared] 用于「重置」。
class ShelfFilterState {
  const ShelfFilterState({
    this.status = ShelfFilterStatus.all,
    this.category,
    this.uncategorizedOnly = false,
    this.sortByRecent = false,
  });

  final ShelfFilterStatus status;

  /// 选中的分类（预设 key 或自定义名）；null = 不限分类。
  final String? category;

  /// 只看没设过分类的书；与 [category] 互斥（抽屉里单选）。
  final bool uncategorizedOnly;

  /// 按最近收听排序；false = 沿用书架默认的自然排序。
  final bool sortByRecent;

  /// 有任一筛选/排序激活：筛选按钮高亮、摘要可清空的依据。
  bool get isActive =>
      status != ShelfFilterStatus.all ||
      category != null ||
      uncategorizedOnly ||
      sortByRecent;

  /// copyWith 的哨兵：区分「保持原值」与「显式置 null」（清除分类）。
  static const Object _keep = Object();

  ShelfFilterState copyWith({
    ShelfFilterStatus? status,
    Object? category = _keep,
    bool? uncategorizedOnly,
    bool? sortByRecent,
  }) {
    return ShelfFilterState(
      status: status ?? this.status,
      category: identical(category, _keep) ? this.category : category as String?,
      uncategorizedOnly: uncategorizedOnly ?? this.uncategorizedOnly,
      sortByRecent: sortByRecent ?? this.sortByRecent,
    );
  }

  /// 重置为「无筛选」。
  ShelfFilterState cleared() => const ShelfFilterState();

  @override
  bool operator ==(Object other) =>
      other is ShelfFilterState &&
      other.status == status &&
      other.category == category &&
      other.uncategorizedOnly == uncategorizedOnly &&
      other.sortByRecent == sortByRecent;

  @override
  int get hashCode => Object.hash(status, category, uncategorizedOnly, sortByRecent);
}

/// 继续收听行的一张卡片数据：在听的书 + 它的最新进度。
class ContinueListeningEntry {
  const ContinueListeningEntry({required this.progress, required this.book});

  final WebDavProgress progress;
  final ShelfBook book;

  /// 整本收听比例 0~1（角标与进度条共用）。
  double get fraction => progress.fraction;
}

/// 分节书架的一节：一级目录名 + 节内的书。
class ShelfSection {
  const ShelfSection({required this.section, required this.books});

  /// 一级目录名。展示标题由页面决定（单本「书」的节标题跟随书名）。
  final String section;
  final List<ShelfBook> books;
}

int _updatedAtMs(WebDavProgress progress) =>
    DateTime.tryParse(progress.updatedAt)?.millisecondsSinceEpoch ?? 0;

/// 组装「继续收听」行：最近在听、还没听完、且仍在书架上的书。
///
/// [allProgress] 通常是 `WebDavStore.loadAllProgress()` 的结果，这里不依赖
/// 调用方排序，自行按更新时间降序重排，保证纯函数行为稳定、可测试。
/// 听完的（isFinished）与不在书架上的进度都被过滤掉；上限 [limit] 张。
List<ContinueListeningEntry> buildContinueListening(
  List<WebDavProgress> allProgress,
  List<ShelfBook> shelfBooks, {
  int limit = 10,
}) {
  if (shelfBooks.isEmpty || limit <= 0) return const [];
  final byPath = <String, ShelfBook>{for (final book in shelfBooks) book.path: book};
  final sorted = [...allProgress]..sort((a, b) => _updatedAtMs(b).compareTo(_updatedAtMs(a)));
  final entries = <ContinueListeningEntry>[];
  for (final progress in sorted) {
    if (entries.length >= limit) break;
    if (progress.isFinished) continue;
    final book = byPath[progress.bookPath];
    if (book == null) continue;
    entries.add(ContinueListeningEntry(progress: progress, book: book));
  }
  return entries;
}

/// 筛选条件是否命中某本书。
///
/// 进度 / 整本离线 / 分类都来自页面行缓存或 SharedPreferences，由调用方以
/// 查表回调注入——本文件保持纯函数、不读存储，测试无需 mock prefs。
bool shelfFilterMatches(
  ShelfBook book,
  ShelfFilterState filter, {
  WebDavProgress? Function(String bookPath)? progressOf,
  bool Function(String bookPath)? offlineOf,
  String? Function(String bookPath)? categoryOf,
}) {
  switch (filter.status) {
    case ShelfFilterStatus.all:
      break;
    case ShelfFilterStatus.listening:
      final progress = progressOf?.call(book.path);
      if (progress == null || progress.isFinished) return false;
    case ShelfFilterStatus.finished:
      if (progressOf?.call(book.path)?.isFinished != true) return false;
    case ShelfFilterStatus.offline:
      if (offlineOf?.call(book.path) != true) return false;
  }
  if (filter.uncategorizedOnly) {
    if (categoryOf?.call(book.path) != null) return false;
  } else if (filter.category != null) {
    if (categoryOf?.call(book.path) != filter.category) return false;
  }
  return true;
}

/// 按一级目录（[ShelfBook.section]）分节。
///
/// 给了 [filter] 时先按筛选过滤节内书籍，空节自动剔除；节与节内书的顺序
/// 都保持输入顺序（页面传入的书已按自然排序排好）。查表回调含义同
/// [shelfFilterMatches]。
List<ShelfSection> groupShelfBySection(
  List<ShelfBook> books, {
  ShelfFilterState? filter,
  WebDavProgress? Function(String bookPath)? progressOf,
  bool Function(String bookPath)? offlineOf,
  String? Function(String bookPath)? categoryOf,
}) {
  final sections = <String, List<ShelfBook>>{};
  for (final book in books) {
    if (filter != null &&
        !shelfFilterMatches(
          book,
          filter,
          progressOf: progressOf,
          offlineOf: offlineOf,
          categoryOf: categoryOf,
        )) {
      continue;
    }
    sections.putIfAbsent(book.section, () => <ShelfBook>[]).add(book);
  }
  return [
    for (final entry in sections.entries) ShelfSection(section: entry.key, books: entry.value),
  ];
}

/// 书架顶部的「继续收听」横向卡片行。
///
/// 数据由 [buildContinueListening] 预先组装好传入：封面带进度角标，右下角
/// 圆形播放钮直接续播（[onPlay]），点卡片其余区域进详情页（[onOpen]）。
/// 没有在听的书时整行不占位。
class ContinueListeningRow extends StatelessWidget {
  const ContinueListeningRow({
    super.key,
    required this.config,
    required this.entries,
    required this.onPlay,
    required this.onOpen,
    this.titleOf,
  });

  final WebDavConfig? config;

  /// 已按最近收听排好序的卡片数据（上限由组装函数决定）。
  final List<ContinueListeningEntry> entries;

  /// 点封面右下角播放圆钮：直接从上次位置续播。
  final void Function(ContinueListeningEntry entry) onPlay;

  /// 点卡片主体：进书籍详情页。
  final void Function(ContinueListeningEntry entry) onOpen;

  /// 书名展示回调：书架页传入「刮削标题优先」的版本；不传用目录名。
  final String Function(ShelfBook book)? titleOf;

  static const double _cardWidth = 116;
  static const double _coverHeight = _cardWidth * 4 / 3;

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 16, AppUi.gutter, 0),
          child: AppSectionTitle('webdav.continue_title'.tr(), trailing: '${entries.length}'),
        ),
        SizedBox(
          // 封面 + 间距 + 两行书名 + 百分比行，固定高度供横向 ListView 摆放。
          // 文本行高随系统字号缩放，避免 1.3 倍字号时书名/百分比被裁切。
          height: _coverHeight + 6 + MediaQuery.textScalerOf(context).scale(34) + 4 + MediaQuery.textScalerOf(context).scale(17),
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(width: 14),
            itemBuilder: (context, index) => _card(context, entries[index]),
          ),
        ),
      ],
    );
  }

  Widget _card(BuildContext context, ContinueListeningEntry entry) {
    final book = entry.book;
    final fraction = entry.fraction;
    final title = titleOf?.call(book) ?? book.name;
    return GestureDetector(
      onTap: () => onOpen(entry),
      child: SizedBox(
        width: _cardWidth,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: _coverHeight,
              child: Stack(
                children: [
                  Positioned.fill(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: BookCover(
                        bookPath: book.path,
                        config: config,
                        // 继续收听卡片和书架书格必须用同一份刮削封面：
                        // 只传 bookPath 时，没有本地/目录封面、只有豆瓣图的
                        // 书会显示占位符。
                        metaCoverUrl: WebDavMetadata.display(book.path, book.name).coverUrl,
                        label: title,
                        radius: 10,
                        progressFraction: fraction > 0 ? fraction : null,
                        cacheWidth: 360,
                      ),
                    ),
                  ),
                  Positioned(
                    right: 6,
                    bottom: 6,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onPlay(entry),
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(color: AppUi.primary(context), shape: BoxShape.circle),
                            child: const Icon(Icons.play_arrow_rounded, size: 22, color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, height: 1.25, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
            ),
            const SizedBox(height: 4),
            Text(
              fraction <= 0 ? 'webdav.continue_play'.tr() : '${(fraction * 100).round()}%',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppUi.primary(context)),
            ),
          ],
        ),
      ),
    );
  }
}
