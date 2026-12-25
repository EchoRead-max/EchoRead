import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:flutter_test/flutter_test.dart';

/// 播放列表顺序。这些名字都是从真实有声书文件夹里常见的命名里挑的。
void main() {
  List<String> sorted(List<String> names) => [...names]..sort(compareNames);

  test('阿拉伯数字按数值排', () {
    expect(
      sorted(['第10回.mp3', '第2回.mp3', '第1回.mp3', '第100回.mp3', '第21回.mp3']),
      ['第1回.mp3', '第2回.mp3', '第10回.mp3', '第21回.mp3', '第100回.mp3'],
    );
    expect(
      sorted(['10.mp3', '9.mp3', '1.mp3', '2.mp3', '001.mp3', '010.mp3']),
      ['1.mp3', '001.mp3', '2.mp3', '9.mp3', '10.mp3', '010.mp3'],
    );
    expect(
      sorted(['Track 12.mp3', 'Track 2.mp3', 'track 1.mp3', 'TRACK 100.mp3']),
      ['track 1.mp3', 'Track 2.mp3', 'Track 12.mp3', 'TRACK 100.mp3'],
    );
  });

  test('数值相同只差补零时，补零少的排前面，且顺序稳定', () {
    final names = ['1.mp3', '001.mp3', '01.mp3'];
    final first = sorted(names);
    expect(first, ['1.mp3', '01.mp3', '001.mp3']);
    // 打乱输入顺序，结果不变
    expect(sorted(names.reversed.toList()), first);
  });

  test('中文数字按数值排', () {
    expect(
      sorted([
        '第十一回.mp3', '第二十回.mp3', '第三回.mp3', '第十回.mp3', '第一百零三回.mp3',
        '第一回.mp3', '第二回.mp3', '第十五回.mp3', '第二十一回.mp3',
      ]),
      [
        '第一回.mp3', '第二回.mp3', '第三回.mp3', '第十回.mp3', '第十一回.mp3',
        '第十五回.mp3', '第二十回.mp3', '第二十一回.mp3', '第一百零三回.mp3',
      ],
    );
    expect(sorted(['十二.mp3', '十.mp3', '二十一.mp3', '九.mp3', '二.mp3']), ['二.mp3', '九.mp3', '十.mp3', '十二.mp3', '二十一.mp3']);
    expect(sorted(['一千年零五.mp3', '一千.mp3', '九百九十九.mp3']), ['九百九十九.mp3', '一千.mp3', '一千年零五.mp3']);
  });

  test('中文数字和阿拉伯数字混用时按数值互排', () {
    expect(sorted(['第10回.mp3', '第九回.mp3', '第8回.mp3']), ['第8回.mp3', '第九回.mp3', '第10回.mp3']);
    expect(sorted(['第十二集.mp3', '第7集.mp3', '第20集.mp3']), ['第7集.mp3', '第十二集.mp3', '第20集.mp3']);
  });

  test('大写中文数字同样按数值', () {
    expect(sorted(['贰.mp3', '拾.mp3', '壹.mp3']), ['壹.mp3', '贰.mp3', '拾.mp3']);
  });

  test('全角数字和圈码按数值排', () {
    expect(sorted(['１０.mp3', '２.mp3', '１.mp3']), ['１.mp3', '２.mp3', '１０.mp3']);
    expect(sorted(['③.mp3', '①.mp3', '⑫.mp3', '②.mp3']), ['①.mp3', '②.mp3', '③.mp3', '⑫.mp3']);
  });

  test('常见命名风格各自内部有序', () {
    expect(
      sorted(['EP10.mp3', 'EP2.mp3', 'EP1.mp3']),
      ['EP1.mp3', 'EP2.mp3', 'EP10.mp3'],
    );
    expect(
      sorted(['0101 第一讲.mp3', '0102 第二讲.mp3', '0101 第十讲.mp3']),
      ['0101 第一讲.mp3', '0101 第十讲.mp3', '0102 第二讲.mp3'],
    );
    expect(
      sorted(['2019-10-05 第2期.mp3', '2019-10-05 第10期.mp3', '2019-09-30 第3期.mp3']),
      ['2019-09-30 第3期.mp3', '2019-10-05 第2期.mp3', '2019-10-05 第10期.mp3'],
    );
    expect(
      sorted(['上册 第12章.mp3', '上册 第3章.mp3', '下册 第1章.mp3']),
      ['上册 第3章.mp3', '上册 第12章.mp3', '下册 第1章.mp3'],
    );
    // 文件夹名：碟/卷
    expect(sorted(['Disk 10', 'Disk 2', 'Disk 1']), ['Disk 1', 'Disk 2', 'Disk 10']);
    expect(sorted(['下卷', '中卷', '上卷']), ['上卷', '中卷', '下卷']);
    expect(sorted(['第二部', '第三部', '第一部']), ['第一部', '第二部', '第三部']);
    expect(sorted(['下册', '中册', '上册']), ['上册', '中册', '下册']);
    expect(sorted(['后传', '前传']), ['前传', '后传']);
    // 只有一边是序数字时不特殊处理，按字典序
    expect(sorted(['上海往事', '上册']), ['上册', '上海往事']);
  });

  test('逐位写的年份式数字', () {
    expect(sorted(['二〇二五年十月.mp3', '二〇二四年十二月.mp3']), ['二〇二四年十二月.mp3', '二〇二五年十月.mp3']);
  });

  test('名字完全一样时相等，比较结果是全序', () {
    expect(compareNames('abc', 'abc'), 0);
    expect(compareNames('第5回', '第五回'), 0);
    for (final a in ['a', 'B', '10', '第2回', 'cd1', '第三集', '', ' x']) {
      for (final b in ['a', 'B', '10', '第2回', 'cd1', '第三集', '', ' x']) {
        final ab = compareNames(a, b);
        expect(ab == 0, compareNames(b, a) == 0, reason: '$a vs $b');
        expect(ab < 0, compareNames(b, a) > 0, reason: '$a vs $b');
      }
    }
  });

  test('比较结果是严格全序：任意三个名字之间不会互相矛盾', () {
    // 故意混进生僻字：它的码位夹在「三」和「二」之间，而数值上 二 < 三。
    const names = ['一', '二', '三', '九', '十', '十二', '1', '2', '10', 'a', 'b', '丐', '第2回', '第五回', 'x'];
    for (final a in names) {
      expect(compareNames(a, a), 0, reason: 'self $a');
      for (final b in names) {
        expect(compareNames(a, b) == 0, compareNames(b, a) == 0, reason: '$a vs $b');
        expect(compareNames(a, b) < 0, compareNames(b, a) > 0, reason: '$a vs $b');
        for (final c in names) {
          final ab = compareNames(a, b) < 0;
          final bc = compareNames(b, c) < 0;
          final ac = compareNames(a, c) < 0;
          expect(ab && bc && !ac, false, reason: 'intransitive: $a < $b < $c');
        }
      }
    }
  });

  test('超长中文数字用 BigInt 比较，不溢出 int', () {
    const shortZh = '一二三四五六七八九';
    const longZh = '一二三四五六七八九一二三四五六七八九一二三四五六七八九';
    final names = ['$longZh.mp3', '$shortZh.mp3', '第2回.mp3', '第10回.mp3'];
    // 数字片段排在文字片段前；9 位 < 27 位，BigInt 比较不溢出 int。
    expect(sorted(names), ['$shortZh.mp3', '$longZh.mp3', '第2回.mp3', '第10回.mp3']);
    expect(compareNames('$shortZh.mp3', '$longZh.mp3') < 0, isTrue);
  });

  test('排序结果与输入顺序无关', () {
    final names = [
      '第2回.mp3', '第10回.mp3', '第一回.mp3', '第十一回.mp3', '03.mp3', 'CD2/05.mp3', 'CD10/01.mp3', 'CD1/3.mp3',
    ];
    final first = sorted(names);
    for (var shift = 1; shift < names.length; shift++) {
      final rotated = [...names.sublist(shift), ...names.sublist(0, shift)];
      expect(sorted(rotated), first);
    }
  });
}
