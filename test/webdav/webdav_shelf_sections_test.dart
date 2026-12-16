import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_shelf_sections.dart';
import 'package:flutter_test/flutter_test.dart';

/// 书架组装纯函数（T002）的安全网：
/// * 继续收听行 `buildContinueListening`：最近收听排序、上限 10、过滤听完、
///   跳过不在书架上的进度；
/// * 分类分节 `groupShelfBySection`：按一级目录分组、筛选叠加、空节剔除；
/// * `ShelfFilterState` 的哨兵 copyWith / cleared / ==。
///
/// 全部纯函数：不 mock SharedPreferences、不起 widget，任何改动跑得飞快。
void main() {
  WebDavProgress progressOf(
    String bookPath, {
    String updatedAt = '2026-12-15T10:00:00.000',
    int fileIndex = 1,
    double position = 120,
    int fileCount = 10,
    double duration = 600,
    bool partial = false,
  }) =>
      WebDavProgress(
        bookPath: bookPath,
        fileIndex: fileIndex,
        fileName: '02.mp3',
        positionInFile: position,
        fileDuration: duration,
        fileCount: fileCount,
        partialList: partial,
        updatedAt: updatedAt,
      );

  ShelfBook bookOf(String path, String name, {String? section}) =>
      ShelfBook(path: path, name: name, section: section ?? name);

  group('继续收听 buildContinueListening', () {
    test('按最近收听排序（updatedAt 降序），与传入顺序无关', () {
      final progress = [
        progressOf('/b', updatedAt: '2026-12-15T08:00:00.000'),
        progressOf('/a', updatedAt: '2026-12-15T09:00:00.000'),
        progressOf('/c', updatedAt: '2026-12-15T07:00:00.000'),
      ];
      final shelf = [bookOf('/a', '甲'), bookOf('/b', '乙'), bookOf('/c', '丙')];
      final entries = buildContinueListening(progress, shelf);
      expect(entries.map((e) => e.book.path).toList(), ['/a', '/b', '/c']);
    });

    test('听完的书（isFinished）不进继续收听行', () {
      final progress = [
        // 最后一集播到末尾且是完整清单：isFinished。
        progressOf('/done', fileIndex: 9, position: 600, fileCount: 10),
        progressOf('/doing', fileIndex: 3, position: 100, fileCount: 10),
        // 离线子集播到末尾不算听完：照常进继续收听。
        progressOf('/partial', fileIndex: 5, position: 600, fileCount: 6, partial: true),
      ];
      final shelf = [bookOf('/done', '听完'), bookOf('/doing', '在听'), bookOf('/partial', '离线')];
      final entries = buildContinueListening(progress, shelf);
      expect(entries.map((e) => e.book.path).toSet(), {'/doing', '/partial'});
    });

    test('不在书架上的进度跳过（书被删了/换目录了）', () {
      final progress = [
        progressOf('/gone', updatedAt: '2026-12-15T12:00:00.000'),
        progressOf('/here', updatedAt: '2026-12-15T09:00:00.000'),
      ];
      final shelf = [bookOf('/here', '在架')];
      final entries = buildContinueListening(progress, shelf);
      expect(entries.map((e) => e.book.path).toList(), ['/here']);
    });

    test('上限 10 张：多出的丢掉（FR：横向滚动查看，不无限铺）', () {
      final progress = [
        for (var i = 0; i < 12; i++)
          progressOf('/b$i', updatedAt: '2026-12-15T${(12 - i).toString().padLeft(2, '0')}:00:00.000'),
      ];
      final shelf = [for (var i = 0; i < 12; i++) bookOf('/b$i', '书$i')];
      expect(buildContinueListening(progress, shelf).length, 10);
      // 排最前面的 10 本进来，垫底的两本（b10/b11）被挤掉。
      final paths = buildContinueListening(progress, shelf).map((e) => e.book.path).toSet();
      expect(paths.contains('/b10'), isFalse);
      expect(paths.contains('/b9'), isTrue);
    });

    test('显式 limit 与非法 limit：受控', () {
      final progress = [progressOf('/a'), progressOf('/b')];
      final shelf = [bookOf('/a', '甲'), bookOf('/b', '乙')];
      expect(buildContinueListening(progress, shelf, limit: 1).length, 1);
      expect(buildContinueListening(progress, shelf, limit: 0), isEmpty);
      expect(buildContinueListening(progress, shelf, limit: -3), isEmpty);
    });

    test('空书架 / 无进度：返回空（整行不占位）', () {
      expect(buildContinueListening([progressOf('/a')], const []), isEmpty);
      expect(buildContinueListening(const [], [bookOf('/a', '甲')]), isEmpty);
    });
  });

  group('分类分节 groupShelfBySection', () {
    test('按一级目录分组；节与节内书的顺序保持输入顺序', () {
      final books = [
        bookOf('/x/1', '书1', section: '修仙'),
        bookOf('/y/1', '书A', section: '科幻'),
        bookOf('/x/2', '书2', section: '修仙'),
      ];
      final sections = groupShelfBySection(books);
      expect(sections.map((s) => s.section).toList(), ['修仙', '科幻']);
      expect(sections.first.books.map((b) => b.path).toList(), ['/x/1', '/x/2']);
      expect(sections.last.books.map((b) => b.path).toList(), ['/y/1']);
    });

    test('筛选叠加：状态筛选在节内生效', () {
      final books = [
        bookOf('/x/1', '在听', section: '修仙'),
        bookOf('/x/2', '没听过', section: '修仙'),
        bookOf('/y/1', '听完', section: '科幻'),
      ];
      final progressByPath = <String, WebDavProgress>{
        '/x/1': progressOf('/x/1', fileIndex: 2, position: 100, fileCount: 10),
        '/y/1': progressOf('/y/1', fileIndex: 9, position: 600, fileCount: 10),
      };
      final sections = groupShelfBySection(
        books,
        filter: const ShelfFilterState(status: ShelfFilterStatus.listening),
        progressOf: (path) => progressByPath[path],
      );
      // 「在听」只命中 /x/1；科幻节唯一的书听完了，整节被剔除。
      expect(sections.length, 1);
      expect(sections.first.section, '修仙');
      expect(sections.first.books.map((b) => b.path).toList(), ['/x/1']);
    });

    test('分类筛选：命中分类的书所在节保留，其余节剔除', () {
      final books = [
        bookOf('/x/1', '书1', section: '修仙'),
        bookOf('/y/1', '书A', section: '科幻'),
      ];
      final sections = groupShelfBySection(
        books,
        filter: const ShelfFilterState(category: '修仙'),
        categoryOf: (path) => path.startsWith('/x/') ? '修仙' : '科幻',
      );
      expect(sections.map((s) => s.section).toList(), ['修仙']);
    });

    test('未分类筛选（uncategorizedOnly）：只留没设分类的书', () {
      final books = [
        bookOf('/x/1', '有分类', section: '修仙'),
        bookOf('/y/1', '没分类', section: '科幻'),
      ];
      final sections = groupShelfBySection(
        books,
        filter: const ShelfFilterState(uncategorizedOnly: true),
        categoryOf: (path) => path.startsWith('/x/') ? '修仙' : null,
      );
      expect(sections.map((s) => s.section).toList(), ['科幻']);
    });

    test('筛选把所有书筛光：返回空列表（书架显示空态）', () {
      final books = [bookOf('/x/1', '书1', section: '修仙')];
      final sections = groupShelfBySection(
        books,
        filter: const ShelfFilterState(status: ShelfFilterStatus.finished),
        progressOf: (_) => null,
      );
      expect(sections, isEmpty);
    });

    test('无筛选（filter 为 null）：全部保留', () {
      final books = [bookOf('/x/1', '书1', section: '修仙'), bookOf('/y/1', '书A', section: '科幻')];
      expect(groupShelfBySection(books).length, 2);
    });
  });

  group('ShelfFilterState：哨兵 copyWith 与重置', () {
    test('copyWith 不传 category 时保持原值；显式传 null 才清除', () {
      const state = ShelfFilterState(category: '修仙');
      expect(state.copyWith(sortByRecent: true).category, '修仙');
      expect(state.copyWith(category: null).category, isNull);
    });

    test('uncategorizedOnly 与 category 互斥语义由调用方维护，copyWith 各自生效', () {
      const state = ShelfFilterState(uncategorizedOnly: true);
      expect(state.copyWith(category: '科幻').uncategorizedOnly, isTrue);
      expect(state.copyWith(uncategorizedOnly: false).uncategorizedOnly, isFalse);
    });

    test('cleared 重置为无筛选；isActive 与 == / hashCode 对齐', () {
      const state = ShelfFilterState(status: ShelfFilterStatus.listening, sortByRecent: true);
      final cleared = state.cleared();
      expect(cleared.isActive, isFalse);
      expect(cleared, const ShelfFilterState());
      expect(cleared.hashCode, const ShelfFilterState().hashCode);
      expect(const ShelfFilterState().isActive, isFalse);
      expect(state.isActive, isTrue);
    });
  });
}
