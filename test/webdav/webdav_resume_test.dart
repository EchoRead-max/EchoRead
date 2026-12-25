import 'dart:convert';

import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_resume.dart';
import 'package:flutter_test/flutter_test.dart';

/// 「播放中断后的恢复」里纯逻辑的两步：
/// * 由保存的进度找到该从哪一集的什么位置接着播；
/// * 启动续播时用缓存里的清单还是联网取。
void main() {
  const book = '/book';

  WebDavEntry file(String relPath) => WebDavEntry.under(book, relPath, size: 100);
  final files = [file('CD1/01.mp3'), file('CD1/02.mp3'), file('CD2/01.mp3'), file('CD2/02.mp3')];

  WebDavProgress progress({
    String filePath = '',
    String fileName = '',
    int index = 0,
    double position = 0,
    int count = 4,
    double duration = 600,
  }) =>
      WebDavProgress(
        bookPath: book,
        fileIndex: index,
        fileName: fileName,
        filePath: filePath,
        positionInFile: position,
        fileDuration: duration,
        fileCount: count,
        updatedAt: '2026-12-12T10:00:00.000',
      );

  group('从保存的进度找到从哪里开始', () {
    test('多碟的书按相对路径认文件：每张碟都有 01.mp3，不会认到别的碟上', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: 'CD2/01.mp3', fileName: '01.mp3', index: 1, position: 123.5),
        files,
        book,
      );
      expect(start.index, 2);
      expect(start.position, 123.5);
    });

    test('文件被挪进了别的子文件夹：名字在整本书里只有一个才算认上', () {
      final start = WebDavProgress.resolveStart(
        progress(filePath: '旧文件夹/第12回.mp3', fileName: '第12回.mp3', index: 5, position: 40),
        [file('CD1/第12回.mp3'), file('CD1/第13回.mp3')],
        book,
      );
      expect(start.index, 0);
      expect(start.position, 40);
    });

    test('原路径找不到：名字在几个文件夹里都有（01.mp3）时不能靠名字认', () {
      // CD3 没了；「01.mp3」在 CD1 和 CD2 里各有一个，按名字认会认错。
      final saved = progress(filePath: 'CD3/01.mp3', fileName: '01.mp3', index: 3, position: 5);
      final strict = WebDavProgress.resolveStart(saved, files, book, allowIndexFallback: false);
      expect(strict, (index: 0, position: 0));
      // 清单完整时退回当时的下标。
      final loose = WebDavProgress.resolveStart(saved, files, book);
      expect(loose, (index: 3, position: 5));
    });

    test('清单只是已缓存的那一部分时不用下标去猜；完整清单可以退回当时的下标', () {
      // 当时装的是完整列表的第 3 集（CD2/01）；离线时缓存里只有第 1、2、4 集。
      final saved = progress(filePath: 'CD2/01.mp3', fileName: '01.mp3', index: 2, position: 30);
      final cached = [file('CD1/01.mp3'), file('CD1/02.mp3'), file('CD2/02.mp3')];
      final strict = WebDavProgress.resolveStart(saved, cached, book, allowIndexFallback: false);
      expect(strict.index, 0);
      expect(strict.position, 0);
      // 要是允许「猜」：缓存里只有一个 01.mp3（CD1 的），会被认成它——其实是 CD2 的那一集。
      final loose = WebDavProgress.resolveStart(saved, cached, book);
      expect(cached[loose.index].relPathUnder(book), 'CD1/01.mp3');
      expect(loose.position, 30);
    });

    test('原路径找不到、下标还在范围内：完整清单按当时的下标接着播', () {
      final saved = progress(filePath: 'CD9/01.mp3', fileName: '01.mp3', index: 3, position: 77);
      final start = WebDavProgress.resolveStart(saved, files, book);
      expect(start.index, 3);
      expect(start.position, 77);
    });

    test('旧版进度只存了文件名（那时音频都直接放在书目录里）', () {
      final flat = [file('01.mp3'), file('02.mp3'), file('03.mp3')];
      final start = WebDavProgress.resolveStart(progress(fileName: '02.mp3', position: 12), flat, book);
      expect(start.index, 1);
      expect(start.position, 12);
      // 离线只缓存了后两集：文件名照样认得上，不受「清单不完整」影响。
      final partial = [file('02.mp3'), file('03.mp3')];
      final offline = WebDavProgress.resolveStart(progress(fileName: '02.mp3', position: 12), partial, book, allowIndexFallback: false);
      expect(offline.index, 0);
    });

    test('整本听完的书从头开始；没有进度也从第 1 集开始', () {
      final finished = progress(filePath: 'CD2/02.mp3', index: 3, position: 600);
      final start = WebDavProgress.resolveStart(finished, files, book);
      expect(start.index, 0);
      expect(start.position, 0);
      expect(WebDavProgress.resolveStart(null, files, book), (index: 0, position: 0));
      expect(WebDavProgress.resolveStart(finished, const [], book), (index: 0, position: 0));
    });

    test('离线时的部分清单不算「听完」：只是播到了缓存里最后一集的末尾', () {
      final partial = WebDavProgress(
        bookPath: book,
        fileIndex: 1,
        fileName: '02.mp3',
        filePath: 'CD1/02.mp3',
        positionInFile: 600,
        fileDuration: 600,
        fileCount: 2,
        partialList: true,
        updatedAt: '',
      );
      expect(partial.isFinished, isFalse);
      final full = WebDavProgress(
        bookPath: book,
        fileIndex: 1,
        fileName: '02.mp3',
        filePath: 'CD1/02.mp3',
        positionInFile: 600,
        fileDuration: 600,
        fileCount: 2,
        updatedAt: '',
      );
      expect(full.isFinished, isTrue);
    });

    test('手动缓存从当前集往后：听完的书停在最后一集，不回到开头', () {
      final finished = progress(filePath: 'CD2/02.mp3', index: 3, position: 600);
      expect(WebDavProgress.cacheStartIndex(finished, files, book), 3);
      final midway = progress(filePath: 'CD2/01.mp3', index: 2, position: 10);
      expect(WebDavProgress.cacheStartIndex(midway, files, book), 2);
      expect(WebDavProgress.cacheStartIndex(null, files, book), 0);
      expect(WebDavProgress.cacheStartIndex(midway, const [], book), 0);
      final partial = WebDavProgress(
        bookPath: book,
        fileIndex: 2,
        fileName: '',
        filePath: '',
        positionInFile: 0,
        fileDuration: 600,
        fileCount: 2,
        partialList: true,
        updatedAt: '',
      );
      expect(WebDavProgress.cacheStartIndex(partial, files, book), 0,
          reason: 'partial 进度的下标是缓存子集里的位置，不能套完整清单');
    });
  });

  group('启动续播用哪份清单', () {
    final cached = [file('CD1/01.mp3'), file('CD1/02.mp3')];

    test('缓存已经是整本：直接用缓存，不用等网络', () {
      final plan = planLaunch(progress: null, cached: files, cacheTotal: 4, offline: false);
      expect(plan.useCache, isTrue);
      expect(plan.partial, isFalse);
    });

    test('没网：只能用缓存里有的那几集', () {
      final plan = planLaunch(progress: null, cached: cached, cacheTotal: 4, offline: true);
      expect(plan.useCache, isTrue);
      expect(plan.partial, isTrue);
    });

    test('缓存不全、有网：联网取完整清单', () {
      final plan = planLaunch(progress: null, cached: cached, cacheTotal: 4, offline: false);
      expect(plan.useCache, isFalse);
    });

    test('什么都没缓存、或者清单里没记过总数：联网取', () {
      expect(planLaunch(progress: null, cached: const [], cacheTotal: null, offline: false).useCache, isFalse);
      expect(planLaunch(progress: null, cached: const [], cacheTotal: 4, offline: false).useCache, isFalse);
      // 旧版缓存没记总数，不知道全不全，不能当成整本
      expect(planLaunch(progress: null, cached: cached, cacheTotal: null, offline: false).useCache, isFalse);
    });

    test('期望集合判定不完整时，数量够了也要联网取完整清单', () {
      final wrong = planLaunch(
        progress: null,
        cached: files,
        cacheTotal: 4,
        cacheComplete: false,
        offline: false,
      );
      expect(wrong.useCache, isFalse);
      final right = planLaunch(
        progress: null,
        cached: files,
        cacheTotal: 4,
        cacheComplete: true,
        offline: false,
      );
      expect(right.useCache, isTrue);
      expect(right.partial, isFalse);
      // 不盲信 complete=true：本地条目数和总对不上时仍要联网取完整清单。
      final lying = planLaunch(
        progress: null,
        cached: cached,
        cacheTotal: 4,
        cacheComplete: true,
        offline: false,
      );
      expect(lying.useCache, isFalse);
    });

    test('没网又什么都没缓存：让调用方去试网络，试不通就没得播', () {
      final plan = planLaunch(progress: null, cached: const [], cacheTotal: null, offline: true);
      expect(plan.useCache, isTrue);
      expect(plan.partial, isTrue);
    });
  });

  test('进度存成 JSON 再读回来，相对路径不丢；旧数据没有相对路径也能读', () {
    final saved = progress(filePath: 'CD2/01.mp3', fileName: '01.mp3', index: 2, position: 88.5);
    final restored = WebDavProgress.fromJson(jsonDecode(jsonEncode(saved.toJson())) as Map<String, dynamic>);
    expect(restored.filePath, 'CD2/01.mp3');
    expect(WebDavProgress.resolveStart(restored, files, book), (index: 2, position: 88.5));

    final legacy = WebDavProgress.fromJson({'bookPath': book, 'fileIndex': 1, 'fileName': '02.mp3', 'positionInFile': 5, 'fileCount': 4});
    expect(legacy.filePath, '');
    expect(WebDavProgress.resolveStart(legacy, files, book).index, 1);
  });

  test('睡眠定时停下的现场存取一致', () {
    final stop = WebDavSleepStop(
      bookPath: book,
      bookName: '红楼梦',
      startFilePath: 'CD1/03.mp3',
      startPosition: 120,
      stopFilePath: 'CD1/05.mp3',
      stopPosition: 45.5,
      mode: 'timer',
      stoppedAt: '2026-12-12T23:35:00.000',
    );
    final restored = WebDavSleepStop.fromJson(jsonDecode(jsonEncode(stop.toJson())))!;
    expect(restored.startFilePath, 'CD1/03.mp3');
    expect(restored.stopFilePath, 'CD1/05.mp3');
    expect(restored.stopPosition, 45.5);
    expect(restored.mode, 'timer');
    expect(restored.stoppedTime, DateTime.tryParse('2026-12-12T23:35:00.000'));
    expect(WebDavSleepStop.fromJson('not a map'), isNull);
    expect(WebDavSleepStop.fromJson({'bookName': '没有路径'}), isNull);
  });
}
