import 'package:echoread/business/webdav/webdav_book_files.dart' show WebDavBookGroup;
import 'package:echoread/business/webdav/webdav_episode_order.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:flutter_test/flutter_test.dart';

/// 集号体检：文件名里认集号，查缺集、重号、乱序。纯函数，不碰网络。
void main() {
  const book = '/books/雪中悍刀行';

  /// 一个文件夹（或 [folder] 这个子文件夹）里的文件，顺序就是播放顺序。
  List<WebDavEntry> files(List<String> names, {String folder = ''}) => [
        for (final name in names) WebDavEntry.under(book, folder.isEmpty ? name : '$folder/$name', size: 1),
      ];

  group('认集号', () {
    test('带字号的：第 N 集 / 回 / 讲，中文数字也认', () {
      for (final (name, value) in const [
        ('第12集 道士下山.mp3', 12),
        ('第十二回.mp3', 12),
        ('第二十一回.mp3', 21),
        ('第一百零三讲.mp3', 103),
        ('第１２集.mp3', 12), // 全角数字
        ('第 3 期.mp3', 3),
        ('EP05 雪中.mp3', 5),
        ('E05.mp3', 5),
        ('Episode 7.mp3', 7),
        ('Track 3.mp3', 3),
      ]) {
        expect(episodeNumberOf(name)?.value, value, reason: name);
      }
    });

    test('开头的数字', () {
      for (final (name, value) in const [
        ('001.mp3', 1),
        ('01 标题.mp3', 1),
        ('12-标题.mp3', 12),
        ('3.标题.mp3', 3),
        ('01雪中悍刀行.mp3', 1),
      ]) {
        expect(episodeNumberOf(name)?.value, value, reason: name);
      }
      expect(episodeNumberOf('001.mp3')?.text, '001', reason: '文件名里怎么写就怎么显示');
      for (final name in const ['2024 新年特辑.mp3', '1999 年回顾.mp3', '2024.mp3']) {
        expect(episodeNumberOf(name), isNull, reason: '$name 开头是年份，不是集号');
      }
    });

    test('结尾的数字；年份、分辨率、码率不算', () {
      for (final (name, value) in const [
        ('标题 07.mp3', 7),
        ('标题-07.mp3', 7),
        ('雪中悍刀行01.mp3', 1),
      ]) {
        expect(episodeNumberOf(name)?.value, value, reason: name);
      }
      for (final name in const ['三体 2008.mp3', '访谈 2024.mp3', '试听 1920x1080.mp3', '128kbps 试听.mp3', '320k.mp3', 'the100.mp3']) {
        expect(episodeNumberOf(name), isNull, reason: name);
      }
    });

    test('带碟号的：集号和碟号一起认', () {
      final discTrack = episodeNumberOf('CD2-03.mp3')!;
      expect(discTrack.value, 3);
      expect(discTrack.disc, '2');
      expect(episodeNumberOf('cd1_01.mp3')?.disc, '1');
      expect(episodeNumberOf('1-01.mp3')?.value, 1);
      expect(episodeNumberOf('1-01.mp3')?.disc, '1');
      final volume = episodeNumberOf('第2卷第5集.mp3')!;
      expect(volume.value, 5);
      expect(volume.disc, '2');
      // 一集一个文件、每集叫一部的：部号就是集号。
      expect(episodeNumberOf('第二部.mp3')?.value, 2);
    });

    test('中文数字解析：不是数字的字夹杂着就不算', () {
      expect(parseZhNumeral('二十一'), 21);
      expect(parseZhNumeral('二〇二四'), 2024);
      expect(parseZhNumeral('十'), 10);
      expect(parseZhNumeral('十二集'), isNull);
      expect(parseZhNumeral(''), isNull);
    });
  });

  group('体检', () {
    test('缺集', () {
      final order = analyzeEpisodes(files(['01.mp3', '02.mp3', '04.mp3', '05.mp3']), book);
      expect(order.numbered, isTrue);
      expect([for (final number in order.numbers) number?.value], [1, 2, 4, 5]);
      expect(order.missing, [3]);
      expect(order.duplicates, isEmpty);
      expect(order.outOfOrder, isEmpty);
      expect(order.hasAnomaly, isTrue);
    });

    test('重号：同一个集号两个文件（比如修过音的）', () {
      final order = analyzeEpisodes(files(['第1集.mp3', '第2集.mp3', '第2集 修复.mp3', '第3集.mp3']), book);
      expect(order.duplicates, [2]);
      expect(order.missing, isEmpty);
    });

    test('乱序：播放顺序里第 2 集排到了第 10 集后面', () {
      final order = analyzeEpisodes(files(['EP01.mp3', 'EP10.mp3', 'EP2.mp3']), book);
      expect(order.outOfOrder, [2]);
    });

    test('整整齐齐的什么都不报', () {
      final order = analyzeEpisodes(files(['第1集.mp3', '第2集.mp3', '第3集.mp3']), book);
      expect(order.numbered, isTrue);
      expect(order.hasAnomaly, isFalse);
      expect([for (final number in order.numbers) number?.text], ['1', '2', '3']);
    });

    test('换碟重排的编号（101…105、201…205）不当成缺集', () {
      final order = analyzeEpisodes(files(['101.mp3', '102.mp3', '103.mp3', '104.mp3', '105.mp3', '201.mp3', '202.mp3', '203.mp3']), book);
      expect(order.missing, isEmpty);
      expect(order.hasAnomaly, isFalse);
    });

    test('只报 50 号以内的空档', () {
      expect(analyzeEpisodes(files(['01.mp3', '02.mp3', '60.mp3', '61.mp3']), book).missing, isEmpty);
      expect(analyzeEpisodes(files(['01.mp3', '30.mp3']), book).missing, hasLength(28));
    });

    test('不是从 1 开始的不报缺集（只看最小和最大之间的空档）', () {
      expect(analyzeEpisodes(files(['101.mp3', '102.mp3', '103.mp3']), book).missing, isEmpty);
    });

    test('多碟的书：每个文件夹各算各的，不会都成了重号', () {
      final order = analyzeEpisodes(
        [...files(['01.mp3', '02.mp3', '03.mp3'], folder: 'CD1'), ...files(['01.mp3', '02.mp3', '04.mp3'], folder: 'CD2')],
        book,
      );
      expect(order.duplicates, isEmpty);
      expect(order.missing, [3], reason: '第二张碟缺第 3 集');
    });

    test('同一个文件夹里带碟号写法的，按碟分开算', () {
      final order = analyzeEpisodes(files(['CD1-01.mp3', 'CD1-02.mp3', 'CD2-01.mp3', 'CD2-02.mp3']), book);
      expect(order.hasAnomaly, isFalse);
    });

    test('文件名没规律的（没写集号）：不下结论，行首照旧按顺序编', () {
      final order = analyzeEpisodes(files(['序章.mp3', '风起.mp3', '云涌.mp3']), book);
      expect(order.numbered, isFalse);
      expect(order.hasAnomaly, isFalse);
      expect(order.numbers, everyElement(isNull));
    });

    test('大多数写了集号就算数，个别没写的行首留空', () {
      final order = analyzeEpisodes(files(['01.mp3', '02.mp3', '03.mp3', '04.mp3', '花絮.mp3', '05.mp3']), book);
      expect(order.numbered, isTrue);
      expect(order.numbers[4], isNull);
      expect(order.missing, isEmpty);
    });

    test('写得杂的也算：`第3集` 和 `03 标题` 混着用', () {
      final order = analyzeEpisodes(files(['第1集.mp3', '第2集.mp3', '03 标题.mp3', '第4集.mp3']), book);
      expect(order.missing, isEmpty);
      expect([for (final number in order.numbers) number?.value], [1, 2, 3, 4]);
    });
  });

  group('按集号重排', () {
    test('组内乱序的排正：第 1、2、10；组先后不变', () {
      final list = files(['A 第1集.mp3', 'B 第10集.mp3', 'C 第2集.mp3'], folder: 'CD1');
      final groups = [const WebDavBookGroup(title: 'CD1', startIndex: 0, count: 3)];
      final out = resortFilesByEpisode(list, groups);
      expect(out.map((entry) => entry.name), ['A 第1集.mp3', 'C 第2集.mp3', 'B 第10集.mp3']);
    });

    test('两个组各排各的，互不串', () {
      final list = [
        ...files(['A 第1集.mp3', 'B 第2集.mp3'], folder: 'CD1'),
        ...files(['A 第1集.mp3', 'B 第2集.mp3'], folder: 'CD2'),
      ];
      final groups = [
        const WebDavBookGroup(title: 'CD1', startIndex: 0, count: 2),
        const WebDavBookGroup(title: 'CD2', startIndex: 2, count: 2),
      ];
      final out = resortFilesByEpisode(list, groups);
      expect(out.map((entry) => entry.hrefPath), [
        '/books/雪中悍刀行/CD1/A 第1集.mp3',
        '/books/雪中悍刀行/CD1/B 第2集.mp3',
        '/books/雪中悍刀行/CD2/A 第1集.mp3',
        '/books/雪中悍刀行/CD2/B 第2集.mp3',
      ]);
    });

    test('没认出集号的排在本组末尾，按名字排', () {
      final list = files(['第2集.mp3', '花絮.mp3', '第1集.mp3']);
      final out = resortFilesByEpisode(list, [const WebDavBookGroup(title: '', startIndex: 0, count: 3)]);
      expect(out.map((entry) => entry.name), ['第1集.mp3', '第2集.mp3', '花絮.mp3']);
    });

    test('组切片越界时不抛 RangeError：全部失效回退按目录切片，部分失效跳过坏片', () {
      final list = files(['第2集.mp3', '第1集.mp3', '第4集.mp3', '第3集.mp3']);
      final fallback = resortFilesByEpisode(list, [
        const WebDavBookGroup(title: '坏片', startIndex: 2, count: 5),
        const WebDavBookGroup(title: '负起点', startIndex: -1, count: 2),
      ]);
      expect(fallback.map((entry) => entry.name), ['第1集.mp3', '第2集.mp3', '第3集.mp3', '第4集.mp3']);
      final partial = resortFilesByEpisode(list, [
        const WebDavBookGroup(title: '好片', startIndex: 2, count: 2),
        const WebDavBookGroup(title: '越界', startIndex: 3, count: 4),
      ]);
      expect(partial.map((entry) => entry.name), ['第2集.mp3', '第1集.mp3', '第3集.mp3', '第4集.mp3']);
    });

    test('不给组：相邻同目录的各自成片', () {
      final list = [
        WebDavEntry.under(book, 'CD1/第2集.mp3', size: 1),
        WebDavEntry.under(book, 'CD1/第1集.mp3', size: 1),
        WebDavEntry.under(book, 'CD2/第1集.mp3', size: 1),
      ];
      final out = resortFilesByEpisode(list, null);
      expect(out.map((entry) => entry.hrefPath), [
        '/books/雪中悍刀行/CD1/第1集.mp3',
        '/books/雪中悍刀行/CD1/第2集.mp3',
        '/books/雪中悍刀行/CD2/第1集.mp3',
      ]);
    });
  });

  group('畸形超长数字防御', () {
    test('几十位数字不会把集号体检打崩，正常集号仍可识别', () {
      const huge = '123456789012345678901234567890';
      for (final name in [
        '$huge.mp3',
        '第$huge集.mp3',
        'CD2-$huge.mp3',
        '1-$huge.mp3',
        '第$huge部.mp3',
        '第100000000000000000000000000000集.mp3',
      ]) {
        expect(() => episodeNumberOf(name), returnsNormally, reason: name);
      }
      expect(episodeNumberOf('第12集.mp3')?.value, 12);
      expect(episodeNumberOf('12.mp3')?.value, 12);
    });

    test('超长中文数字不当集号，不溢出 int', () {
      expect(parseZhNumeral('一二三四五六七八九一二三四五六七八九一二三四五六七八九'), isNull,
          reason: '27 位中文数字超出 9 位集号上限，不能溢出成负数');
      expect(parseZhNumeral('二十一'), 21);
    });
  });

  group('写给人看的集号', () {
    test('连着的并成一段；最多列几段', () {
      expect(formatEpisodeNumbers([3, 4, 5, 7, 9, 10, 20]), '3-5、7、9-10、20');
      expect(formatEpisodeNumbers([2]), '2');
      expect(formatEpisodeNumbers([]), '');
      expect(formatEpisodeNumbers([1, 3, 5, 7, 9, 11, 13, 15, 17, 19]), '1、3、5、7、9、11、13、15…');
    });
  });
}
