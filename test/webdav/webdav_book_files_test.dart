import 'dart:math';

import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:flutter_test/flutter_test.dart';

/// 一本书的播放列表怎么排：多文件夹的书按文件夹顺序连起来，离线重建的顺序和在线一致。
void main() {
  const book = '/有声书/红楼梦';

  WebDavEntry dirAt(String folder, String name) =>
      WebDavEntry(hrefPath: folder.isEmpty ? '$book/$name' : '$book/$folder/$name', name: name, isCollection: true);
  WebDavEntry dir(String name) => dirAt('', name);
  WebDavEntry file(String name, [String folder = '']) => WebDavEntry(
        hrefPath: folder.isEmpty ? '$book/$name' : '$book/$folder/$name',
        name: name.split('/').last,
        isCollection: false,
        contentLength: 100,
      );

  /// 用一棵「目录 → 条目」的树当假服务器。列目录时故意把顺序打乱，验证排序不靠服务器。
  Map<String, List<WebDavEntry>> server = {};
  Set<String> failing = {};
  Future<List<WebDavEntry>> list(String path) async {
    if (failing.contains(path)) throw StateError('boom');
    // 假服务器上没有的目录按 404 处理
    if (!server.containsKey(path)) throw StateError('404 $path');
    final entries = [...?server[path]];
    // 反序返回：服务器给什么顺序都不该影响结果
    return entries.reversed.toList();
  }

  List<String> relPaths(WebDavBookPlaylist playlist) =>
      playlist.files.map((entry) => entry.relPathUnder(book)).toList();

  setUp(() {
    server = {};
    failing = {};
  });

  test('书目录里直接有音频：只有这些音频，按名字排', () async {
    final top = [
      file('封面.jpg'),
      file('第10回.mp3'),
      file('第2回.mp3'),
      file('第1回.mp3'),
      file('简介.txt'),
    ];
    final playlist = await buildWebDavPlaylist(list: list, bookPath: book, topEntries: top, ios: true);
    expect(playlist.files.map((e) => e.name), ['第1回.mp3', '第2回.mp3', '第10回.mp3']);
    expect(playlist.isMultiFolder, false);
    expect(playlist.groups.single.title, '');
    expect(playlist.groups.single.count, 3);
  });

  test('根目录音频 + 子文件夹：两边都收，根目录在前（混合目录不漏集）', () async {
    server['$book/CD2'] = [
      file('第003回.mp3', 'CD2'),
      file('第004回.mp3', 'CD2'),
    ];
    final top = [
      file('第002回.mp3'),
      dir('CD2'),
      file('第001回.mp3'),
      file('封面.jpg'),
    ];
    final playlist = await buildWebDavPlaylist(list: list, bookPath: book, topEntries: top, ios: true);
    expect(relPaths(playlist), [
      '第001回.mp3',
      '第002回.mp3',
      'CD2/第003回.mp3',
      'CD2/第004回.mp3',
    ]);
    expect(playlist.groups.map((g) => '${g.title}:${g.startIndex}+${g.count}'), [':0+2', 'CD2:2+2']);
    expect(playlist.isMultiFolder, isTrue);
    expect(playlist.failedFolders, 0);
    // 和离线重建同一套顺序：在线列表重新走一遍离线排序必须保持不变。
    expect(orderRelPaths(relPaths(playlist)), relPaths(playlist));
  });

  test('多碟：按文件夹顺序连成一张列表，并记住每碟的范围', () async {
    server['$book/CD1'] = [file('03.mp3', 'CD1'), file('01.mp3', 'CD1'), file('02.mp3', 'CD1')];
    server['$book/CD2'] = [file('02.mp3', 'CD2'), file('01.mp3', 'CD2')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('CD2'), dir('CD1')],
      ios: true,
    );
    expect(relPaths(playlist), [
      'CD1/01.mp3',
      'CD1/02.mp3',
      'CD1/03.mp3',
      'CD2/01.mp3',
      'CD2/02.mp3',
    ]);
    expect(playlist.isMultiFolder, true);
    expect(playlist.groups.map((g) => '${g.title}:${g.startIndex}+${g.count}'), ['CD1:0+3', 'CD2:3+2']);
    // 每个文件的路径都是完整路径，同名文件（两个 01.mp3）不会混
    expect(playlist.files[0].hrefPath, '$book/CD1/01.mp3');
    expect(playlist.files[3].hrefPath, '$book/CD2/01.mp3');
    expect(playlist.files[0].relPathUnder(book), 'CD1/01.mp3');
    expect(playlist.files[3].relPathUnder(book), 'CD2/01.mp3');
  });

  test('碟数按数值排：CD2 在 CD10 前面；中文数字也对', () async {
    for (final cd in ['CD1', 'CD2', 'CD10', '第十一碟']) {
      server['$book/$cd'] = [file('01.mp3', cd)];
    }
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('第十一碟'), dir('CD10'), dir('CD2'), dir('CD1')],
      ios: true,
    );
    expect(playlist.groups.map((g) => g.title), ['CD1', 'CD2', 'CD10', '第十一碟']);
  });

  test('更深一层（上册/下册 各自再分章节文件夹）：深度优先', () async {
    server['$book/下册'] = [file('001.mp3', '下册')];
    server['$book/上册'] = [file('000.mp3', '上册'), dirAt('上册', '第二部分'), dirAt('上册', '第一部分')];
    server['$book/上册/第一部分'] = [file('02.mp3', '上册/第一部分'), file('01.mp3', '上册/第一部分')];
    server['$book/上册/第二部分'] = [file('01.mp3', '上册/第二部分')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('下册'), dir('上册')],
      ios: true,
    );
    expect(relPaths(playlist), [
      '上册/000.mp3',
      '上册/第一部分/01.mp3',
      '上册/第一部分/02.mp3',
      '上册/第二部分/01.mp3',
      '下册/001.mp3',
    ]);
    // 分组按第一层子文件夹算，上册这一组包含它下面所有的文件
    expect(playlist.groups.map((g) => '${g.title}:${g.startIndex}+${g.count}'), ['上册:0+4', '下册:4+1']);
  });

  test('iOS 播不了的格式不进列表', () async {
    server['$book/CD1'] = [file('01.ogg', 'CD1'), file('02.mp3', 'CD1')];
    final top = [dir('CD1')];
    final onIos = await buildWebDavPlaylist(list: list, bookPath: book, topEntries: top, ios: true);
    final elsewhere = await buildWebDavPlaylist(list: list, bookPath: book, topEntries: top, ios: false);
    expect(relPaths(onIos), ['CD1/02.mp3']);
    expect(relPaths(elsewhere), ['CD1/01.ogg', 'CD1/02.mp3']);
  });

  test('到底了但下面还有文件夹：如实标记截断，不能装作整本书都在', () async {
    // 展开深度只有 1：上册还能再展开，上册/更多 里还有音频就到不了了。
    server['$book/上册'] = [dirAt('上册', '更多')];
    server['$book/上册/更多'] = [file('第1回.mp3', '上册/更多')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('上册')],
      ios: true,
      maxDepth: 1,
    );
    expect(playlist.truncated, isTrue, reason: '深度不够且下面还有子目录时必须标记截断');
    expect(relPaths(playlist), isEmpty, reason: '没展开到的文件不该出现在列表里');

    // 对照：同样深度，但下面没有子目录了，不算截断。
    server['$book/上册'] = [file('第1回.mp3', '上册')];
    final plain = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('上册')],
      ios: true,
      maxDepth: 1,
    );
    expect(plain.truncated, isFalse);
    expect(relPaths(plain), ['上册/第1回.mp3']);
  });

  test('某个子文件夹列不出来：其余照常，并报告失败数', () async {
    server['$book/CD1'] = [file('01.mp3', 'CD1')];
    failing.add('$book/CD2');
    server['$book/CD3'] = [file('01.mp3', 'CD3')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('CD1'), dir('CD2'), dir('CD3')],
      ios: true,
    );
    expect(relPaths(playlist), ['CD1/01.mp3', 'CD3/01.mp3']);
    expect(playlist.failedFolders, 1);
  });

  test('子文件夹太多就停下来，不把一个大分类整个铺开', () async {
    for (var i = 1; i <= 30; i++) {
      server['$book/第$i集'] = [file('01.mp3', '第$i集')];
    }
    final top = [for (var i = 1; i <= 30; i++) dir('第$i集')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: top,
      ios: true,
      maxFolders: 10,
    );
    expect(playlist.files.length, 10);
    expect(playlist.truncated, true);
    expect(playlist.files.first.relPathUnder(book), '第1集/01.mp3');
  });

  test('没有音频：空列表', () async {
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [file('简介.txt'), file('封面.jpg')],
      ios: true,
    );
    expect(playlist.isEmpty, true);
  });

  test('离线重建的顺序和在线展开逐项一致', () async {
    server['$book/CD1'] = [
      file('03.mp3', 'CD1'),
      file('01.mp3', 'CD1'),
      file('第2集.mp3', 'CD1'),
      file('第10集.mp3', 'CD1'),
    ];
    server['$book/CD2'] = [dirAt('CD2', '花絮'), file('02.mp3', 'CD2'), file('01.mp3', 'CD2')];
    server['$book/CD2/花絮'] = [file('b.mp3', 'CD2/花絮'), file('a.mp3', 'CD2/花絮')];
    server['$book/CD10'] = [file('001.mp3', 'CD10'), file('010.mp3', 'CD10'), file('100.mp3', 'CD10')];
    final top = [dir('CD10'), dir('CD2'), dir('CD1')];

    final online = await buildWebDavPlaylist(list: list, bookPath: book, topEntries: top, ios: true);
    final onlineOrder = relPaths(online);

    // 离线时手里只有一堆乱序的相对路径
    final shuffled = onlineOrder.reversed.toList()..shuffle(Random(7));
    final offline = orderRelPaths(shuffled);
    expect(offline, onlineOrder);

    // 在线展开的结果本身也要符合「先文件、后子文件夹、按名字」的规则
    expect(onlineOrder, [
      'CD1/01.mp3',
      'CD1/03.mp3',
      'CD1/第2集.mp3',
      'CD1/第10集.mp3',
      'CD2/01.mp3',
      'CD2/02.mp3',
      'CD2/花絮/a.mp3',
      'CD2/花絮/b.mp3',
      'CD10/001.mp3',
      'CD10/010.mp3',
      'CD10/100.mp3',
    ]);
  });

  test('并发不会超过上限，嵌套很深也能跑完（不会互相等死）', () async {
    var inFlight = 0;
    var peak = 0;
    // 三层，每层 6 个文件夹，最底层各放 1 个文件
    for (var a = 1; a <= 6; a++) {
      for (var b = 1; b <= 6; b++) {
        for (var c = 1; c <= 6; c++) {
          server['$book/A$a/B$b/C$c'] = [file('01.mp3', 'A$a/B$b/C$c')];
        }
        server['$book/A$a/B$b'] = [for (var c = 1; c <= 6; c++) dirAt('A$a/B$b', 'C$c')];
      }
      server['$book/A$a'] = [for (var b = 1; b <= 6; b++) dirAt('A$a', 'B$b')];
    }
    Future<List<WebDavEntry>> counted(String path) async {
      inFlight++;
      if (inFlight > peak) peak = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 2));
      inFlight--;
      return [...?server[path]];
    }

    final playlist = await buildWebDavPlaylist(
      list: counted,
      bookPath: book,
      topEntries: [for (var a = 1; a <= 6; a++) dir('A$a')],
      ios: true,
      concurrency: 3,
      maxFolders: 400,
    );
    expect(playlist.files.length, 216);
    expect(peak, lessThanOrEqualTo(3));
    expect(playlist.failedFolders, 0);
    final offline = orderRelPaths(playlist.files.map((e) => e.relPathUnder(book)));
    expect(offline, relPaths(playlist));

    // 同一棵目录树再扫一遍（服务器返回顺序仍然相反）：结果必须逐项一致。
    final again = await buildWebDavPlaylist(
      list: counted,
      bookPath: book,
      topEntries: [for (var a = 1; a <= 6; a++) dir('A$a')],
      ios: true,
      concurrency: 3,
      maxFolders: 400,
    );
    expect(relPaths(again), relPaths(playlist));
    expect(again.groups.map((g) => '${g.title}:${g.startIndex}+${g.count}'),
        playlist.groups.map((g) => '${g.title}:${g.startIndex}+${g.count}'));
  });

  test('complete：截断、列目录失败、重复路径都不算完整', () async {
    server['$book/A'] = [dirAt('A', 'B')];
    server['$book/A/B'] = [file('01.mp3', 'A/B')];
    final truncated = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('A')],
      ios: true,
      maxDepth: 1,
    );
    expect(truncated.truncated, isTrue);
    expect(truncated.complete, isFalse);

    final failed = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [dir('missing')],
      ios: true,
    );
    expect(failed.failedFolders, 1);
    expect(failed.complete, isFalse);

    final normal = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: [file('01.mp3')],
      ios: true,
    );
    expect(normal.complete, isTrue);

    final duplicate = WebDavBookPlaylist(
      files: [file('01.mp3'), file('01.mp3')],
      groups: const [],
    );
    expect(duplicate.complete, isFalse, reason: '重复路径说明服务器/遍历有问题');
  });

  test('decidePartialUpgrade：按实际路径比较，不看长度', () {
    final a = file('a.mp3');
    final b = file('b.mp3');
    final c = file('c.mp3');

    expect(
      decidePartialUpgrade(current: [a, b], next: [a, b], bookPath: book),
      PartialUpgrade.markComplete,
    );
    expect(
      decidePartialUpgrade(current: [a, b], next: [a, b, c], bookPath: book),
      PartialUpgrade.reload,
    );
    expect(
      decidePartialUpgrade(current: [a, b], next: [a, c], bookPath: book),
      PartialUpgrade.none,
      reason: '同样长度但换了集数，不能当完整书',
    );
    expect(
      decidePartialUpgrade(current: [a, b], next: [a], bookPath: book),
      PartialUpgrade.none,
    );
    expect(
      decidePartialUpgrade(current: [a, a], next: [a], bookPath: book),
      PartialUpgrade.none,
      reason: '当前队列有重复路径，不能升级',
    );
    expect(
      decidePartialUpgrade(current: [a, b], next: [a, c], bookPath: book, playingPath: 'a.mp3'),
      PartialUpgrade.reload,
      reason: '服务器删掉旧集但当前正在播的集还在新清单里：可以换到新队列',
    );
    expect(
      decidePartialUpgrade(current: [a, b], next: [a, c], bookPath: book, playingPath: 'b.mp3'),
      PartialUpgrade.none,
      reason: '正在播的集已经被服务器删除：先保持现状，别把播放位置跳到别的集',
    );
  });

  test('iOS 大小写同名路径：标记 unsafeNames，不能当完整缓存', () async {
    final top = [file('A.mp3'), file('a.mp3')];
    final ios = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: top,
      ios: true,
    );
    expect(ios.unsafeNames, isTrue);
    expect(ios.complete, isFalse);

    final android = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: top,
      ios: false,
    );
    expect(android.unsafeNames, isFalse);
    expect(android.complete, isTrue, reason: 'Android 文件系统区分大小写，不应误判');
  });

  test('1000 集：自然排序连续、无重复、离线顺序一致', () async {
    final top = [for (var i = 1; i <= 1000; i++) file('第$i回.mp3')];
    final playlist = await buildWebDavPlaylist(
      list: list,
      bookPath: book,
      topEntries: top.reversed.toList(),
      ios: true,
    );
    expect(playlist.files, hasLength(1000));
    expect(playlist.files.first.name, '第1回.mp3');
    expect(playlist.files.last.name, '第1000回.mp3');
    final rels = relPaths(playlist);
    expect(rels.toSet(), hasLength(1000), reason: '不能有重复集');
    expect(orderRelPaths(rels), rels, reason: '离线重建顺序必须一致');
    expect(playlist.complete, isTrue);
  });

  test('compareNames：同一切片不论输入顺序结果都一样', () {
    final names = [
      '第2回.mp3',
      '第10回.mp3',
      '第一回.mp3',
      '第十一回.mp3',
      '03.mp3',
      'CD2/05.mp3',
      'CD10/01.mp3',
      'CD1/3.mp3',
    ];
    final first = [...names]..sort(compareNames);
    final reversed = [...names.reversed]..sort(compareNames);
    expect(reversed, first);
  });
}
