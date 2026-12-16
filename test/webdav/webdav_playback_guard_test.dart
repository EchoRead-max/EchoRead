import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 崩溃防御（US1/US2）的回归安全网：
/// * `resolveStart` 吃下越界/损坏的进度不抛异常、回退安全值；
/// * `fraction` / `isFinished` 对损坏数据的归一化；
/// * 载入起点 `clampStart` 的纯逻辑收口。
///
/// 正常路径的用例见 `webdav_resume_test.dart`，这里只补越界与损坏数据。
void main() {
  const book = '/book';

  WebDavEntry file(String relPath) => WebDavEntry.under(book, relPath, size: 100);
  final files = [file('01.mp3'), file('02.mp3'), file('03.mp3'), file('04.mp3')];

  WebDavProgress progress({
    String filePath = '',
    String fileName = '',
    int index = 0,
    double position = 0,
    int count = 4,
    double duration = 600,
    bool partial = false,
  }) =>
      WebDavProgress(
        bookPath: book,
        fileIndex: index,
        fileName: fileName,
        filePath: filePath,
        positionInFile: position,
        fileDuration: duration,
        fileCount: count,
        partialList: partial,
        updatedAt: '2026-12-15T10:00:00.000',
      );

  group('resolveStart 越界回归：损坏进度回退安全值，不抛异常', () {
    test('保存的 fileIndex 超出清单长度：不用它去猜，从头开始', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: 'CD9/01.mp3', fileName: '不存在.mp3', index: 99, position: 30),
        files,
        book,
      );
      expect(start, (index: 0, position: 0));
    });

    test('保存的 fileIndex 是负数：不用它去猜，从头开始', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: 'CD9/01.mp3', fileName: '不存在.mp3', index: -3, position: 30),
        files,
        book,
      );
      expect(start, (index: 0, position: 0));
    });

    test('fileCount 损坏为 0：按相对路径认文件不受影响，照常续播', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: '03.mp3', fileName: '03.mp3', index: 2, position: 45, count: 0),
        files,
        book,
      );
      expect(start, (index: 2, position: 45));
    });

    test('positionInFile 损坏为负数：位置归 0，集数照旧', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: '03.mp3', fileName: '03.mp3', index: 2, position: -128.5),
        files,
        book,
      );
      expect(start, (index: 2, position: 0));
    });

    test('空清单 / 空进度 / 听完的书：都回到第一集开头', () {
      expect(WebDavProgress.resolveStart(null, files, book), (index: 0, position: 0));
      expect(
        WebDavProgress.resolveStart(progress(filePath: '03.mp3'), const [], book),
        (index: 0, position: 0),
      );
      expect(
        WebDavProgress.resolveStart(progress(filePath: '04.mp3', index: 3, position: 600), files, book),
        (index: 0, position: 0),
      );
    });
  });

  group('进度归一化：fraction / isFinished 对损坏数据不越界、不失真', () {
    test('fileCount <= 0 的损坏进度：fraction 为 0、不算听完', () {
      final broken = progress(index: 3, position: 600, count: 0);
      expect(broken.fraction, 0);
      expect(broken.isFinished, isFalse);
    });

    test('fileIndex 超过 fileCount：比例收口到 1，不爆出 >1', () {
      final overflow = progress(index: 9, position: 600, count: 4);
      expect(overflow.fraction, 1);
      expect(overflow.isFinished, isTrue);
    });

    test('fileIndex 为负数：当作 0 个已完文件计，只剩文件内比例', () {
      final negative = progress(index: -2, position: 300, count: 4);
      expect(negative.fraction, closeTo(0.125, 1e-9));
      expect(negative.isFinished, isFalse);
    });

    test('位置越过文件时长：文件内比例收口到 1；负数位置归 0', () {
      expect(progress(index: 2, position: 99999, count: 4).fraction, closeTo(0.75, 1e-9));
      expect(progress(index: 0, position: -50, count: 4).fraction, 0);
    });

    test('常规进度：第 3 集听到一半，比例 0.625', () {
      final normal = progress(index: 2, position: 300, count: 4);
      expect(normal.fraction, closeTo(0.625, 1e-9));
      expect(normal.isFinished, isFalse);
    });
  });

  group('载入起点 clampStart：越界下标与非法位置都收口到安全值', () {
    test('下标在范围内：原样通过', () {
      expect(WebDavProgress.clampStart(2, 45.5, 4), (index: 2, position: 45.5));
      expect(WebDavProgress.clampStart(0, 0, 4), (index: 0, position: 0));
    });

    test('下标越界（负数 / 等于长度 / 超出长度）：回到 0', () {
      expect(WebDavProgress.clampStart(-1, 10, 4).index, 0);
      expect(WebDavProgress.clampStart(4, 10, 4).index, 0);
      expect(WebDavProgress.clampStart(99, 10, 4).index, 0);
    });

    test('位置非法（负数 / NaN / ∞）：归 0，不让 Duration 构造抛异常', () {
      expect(WebDavProgress.clampStart(1, -0.1, 4).position, 0);
      expect(WebDavProgress.clampStart(1, double.nan, 4).position, 0);
      expect(WebDavProgress.clampStart(1, double.infinity, 4).position, 0);
    });

    test('清单为空（fileCount <= 0）：起点整体回 0', () {
      expect(WebDavProgress.clampStart(3, 100, 0), (index: 0, position: 0));
      expect(WebDavProgress.clampStart(0, 0, -1), (index: 0, position: 0));
    });
  });
}
