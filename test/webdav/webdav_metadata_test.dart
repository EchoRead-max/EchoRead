import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_ximalaya.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 刮削：文件夹名解析、展示优先级、豆瓣 / 喜马拉雅接口解析、自动匹配口径。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  group('从文件夹名认书名 / 作者 / 演播', () {
    test('整理过的格式：首字母 + 书名_作者_演播_多人_完结', () {
      final meta = WebDavMetadata.guessFromName('A奥术神座_爱潜水的乌贼_北冥有声_多人_完结');
      expect(meta!.title, '奥术神座');
      expect(meta.author, '爱潜水的乌贼');
      expect(meta.narrator, '北冥有声');
      expect(meta.genres, ['多人', '完结']);
    });

    test('没有演播的：书名_作者_单播_完结', () {
      final meta = WebDavMetadata.guessFromName('B半生缘_张爱玲_单播_完结');
      expect(meta!.title, '半生缘');
      expect(meta.author, '张爱玲');
      expect(meta.narrator, '');
    });

    test('尾巴上的各种状态写法都认：三季 / 第一季完结 / 完结(1) / 双播', () {
      expect(WebDavMetadata.guessFromName('C从前有座灵剑山_国王陛下_声娱文化_多人_三季')!.genres, ['多人', '三季']);
      expect(WebDavMetadata.guessFromName('X书名_作者_演播_第一季完结')!.genres, ['第一季完结']);
      expect(WebDavMetadata.guessFromName('X书名_作者_演播_完结(1)')!.author, '作者');
      expect(WebDavMetadata.guessFromName('Z在七扇门当差的日子_三观犹在_喜道公子_双播_完结')!.genres, ['双播', '完结']);
    });

    test('连续的下划线、多余的「作者」两个字', () {
      final meta = WebDavMetadata.guessFromName('Z贞观大闲人_贼眉鼠眼_幻樱空__多人_完结');
      expect(meta!.title, '贞观大闲人');
      expect(meta.narrator, '幻樱空');
      expect(WebDavMetadata.guessFromName('602杀人公寓作者_无意归_大斌_单播_完结')!.title, '602杀人公寓');
    });

    test('带点的前缀不是拼音首字母，不动它', () {
      final meta = WebDavMetadata.guessFromName('S.7Truth之1尸亿_月下桑_有声的紫襟_单播_完结');
      expect(meta!.title, 'S.7Truth之1尸亿');
    });

    test('没有状态标记的就不拆：整个名字当书名，不猜作者', () {
      expect(WebDavMetadata.guessFromName('某本书_某个人'), isNull);
      final meta = WebDavMetadata.display('/dav/某本书_某个人', '某本书_某个人');
      expect(meta.title, '某本书_某个人');
      expect(meta.author, '');
    });

    test('《书名》著：作者 播：演播 这种写法', () {
      final meta = WebDavMetadata.guessFromName('《官居一品》著：三戒大师 播：血凝 1381集完');
      expect(meta!.title, '官居一品');
      expect(meta.author, '三戒大师');
      expect(meta.narrator, '血凝');
    });

    test('纯书名：去掉首字母和「有声小说」尾巴；没东西可去就返回 null', () {
      expect(WebDavMetadata.guessFromName('J金庸全集有声小说')!.title, '金庸全集');
      expect(WebDavMetadata.guessFromName('茅山后裔（有声小说）')!.title, '茅山后裔');
      expect(WebDavMetadata.guessFromName('有声小说《东北往事之黑道风云20年 (全五部) 》')!.title, '东北往事之黑道风云20年');
      expect(WebDavMetadata.guessFromName('全职高手'), isNull);
      expect(WebDavMetadata.guessFromName('   '), isNull);
    });

    test('书名本身的括注不动：上册不是整理时加的标记，原样当书名', () {
      expect(WebDavMetadata.guessFromName('某书（上册）'), isNull);
      expect(WebDavMetadata.display('/dav/某书（上册）', '某书（上册）').title, '某书（上册）');
    });
  });

  group('展示用的元数据', () {
    test('没匹配过：用文件夹名认出来的', () {
      final meta = WebDavMetadata.display('/dav/A奥术神座_爱潜水的乌贼_北冥有声_多人_完结', 'A奥术神座_爱潜水的乌贼_北冥有声_多人_完结');
      expect(meta.title, '奥术神座');
      expect(meta.author, '爱潜水的乌贼');
    });

    test('认不出来：文件夹名就是书名', () {
      final meta = WebDavMetadata.display('/dav/全职高手', '全职高手');
      expect(meta.title, '全职高手');
      expect(meta.author, '');
    });

    test('用户匹配过的优先，存取往返不丢字段', () {
      const path = '/dav/A奥术神座_爱潜水的乌贼_北冥有声_多人_完结';
      WebDavMetadata.save(
        path,
        WebDavMetadata.fromDouban(
          const DoubanBook(title: '奥术神座Ⅰ', subjectId: '1', author: '爱潜水的乌贼', year: '2014', coverUrl: 'https://img3.doubanio.com/view/subject/l/public/s1.jpg'),
          fallback: WebDavMetadata.guessFromName('A奥术神座_爱潜水的乌贼_北冥有声_多人_完结'),
        ),
      );
      final meta = WebDavMetadata.display(path, 'A奥术神座_爱潜水的乌贼_北冥有声_多人_完结');
      expect(meta.title, '奥术神座Ⅰ');
      expect(meta.year, '2014');
      // 文件夹名里认出来的演播和标签带过来
      expect(meta.narrator, '北冥有声');
      expect(meta.genres, ['多人', '完结']);
      WebDavMetadata.clear(path);
      expect(WebDavMetadata.load(path), isNull);
      expect(WebDavMetadata.display(path, 'A奥术神座_爱潜水的乌贼_北冥有声_多人_完结').title, '奥术神座');
    });

    test('老版本存的数据（artist 字段、没有演播/年份）照样读得出来', () {
      final meta = WebDavMeta.fromJson({'title': '书', 'artist': '作者', 'description': '', 'coverUrl': '', 'genres': ['a']});
      expect(meta!.author, '作者');
      expect(meta.narrator, '');
      expect(meta.year, '');
    });

    test('豆瓣的封面要带 Referer，别的不带', () {
      expect(WebDavMetadata.coverHeaders('https://img3.doubanio.com/view/subject/l/public/s1.jpg'),
          containsPair('Referer', 'https://book.douban.com/'));
      expect(WebDavMetadata.coverHeaders('https://image.ximalaya.com/x.jpg'), isNull);
    });
  });

  group('豆瓣接口', () {
    test('搜索结果：小图换大图，多作者拼起来，完全同名的排前面', () async {
      final client = MockClient(
        (request) async {
          expect(request.url.host, 'book.douban.com');
          expect(request.url.path, '/j/subject_suggest');
          expect(request.url.queryParameters['q'], '三体');
          return http.Response(
            jsonEncode([
              {'title': '三体Ⅱ', 'id': '2', 'author_name': '刘慈欣', 'year': '2008', 'pic': 'https://img3.doubanio.com/view/subject/s/public/s2.jpg'},
              {'title': '三体', 'id': '1', 'author_name': ['刘慈欣', '某某'], 'year': '2006', 'pic': 'https://img9.doubanio.com/view/subject/s/public/s1.jpg'},
              {'title': '', 'id': '3'},
            ]),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        },
      );
      final books = await DoubanApi.search('三体', client: client);
      expect(books.map((b) => b.title), ['三体', '三体Ⅱ']);
      expect(books.first.coverUrl, 'https://img9.doubanio.com/view/subject/l/public/s1.jpg');
      expect(books.first.author, '刘慈欣 / 某某');
      expect(books.first.year, '2006');
    });

    test('接口没正常响应（限流/验证页）抛出，不当成「没搜到」；回的不是列表才是空结果', () async {
      await expectLater(DoubanApi.search('x', client: MockClient((_) async => http.Response('nope', 503))), throwsA(isA<DoubanUnavailable>()));
      expect(await DoubanApi.search('x', client: MockClient((_) async => http.Response('{}', 200))), isEmpty);
      expect(await DoubanApi.search('   '), isEmpty);
    });

    test('网络异常原样抛出（面板要提示失败），不吞成「没搜到」', () async {
      final client = MockClient((_) async => throw http.ClientException('down'));
      await expectLater(DoubanApi.search('x', client: client), throwsA(isA<http.ClientException>()));
    });

    test('从详情页 HTML 里取第一段简介，去掉标签和转义，连续空格并成一个', () {
      const html = '<div class="intro">\n    <p>\n    他和曼桢认识，已经是多年前的事了。&nbsp;&amp; &lt;b&gt;\n    </p>\n   </div>'
          '<div class="intro">作者简介，不要这段</div>';
      expect(DoubanApi.descriptionFromHtml(html), '他和曼桢认识，已经是多年前的事了。 & <b>');
      // 段首的缩排空格
      expect(DoubanApi.descriptionFromHtml('<div class="intro"><p>　　第一段&nbsp;&nbsp;&nbsp;&nbsp;第二段</p></div>'), '第一段 第二段');
      expect(DoubanApi.descriptionFromHtml('<html>没有简介</html>'), '');
    });

    test('简介取不到就回空串', () async {
      final client = MockClient((_) async => http.Response('blocked', 403));
      expect(await DoubanApi.fetchDescription('1', client: client), '');
      expect(await DoubanApi.fetchDescription('', client: client), '');
    });
  });

  group('打开书时自动匹配', () {
    const cover = 'https://img3.doubanio.com/view/subject/l/public/s1.jpg';
    DoubanBook book(String title, String author, {bool withCover = true}) => DoubanBook(
          title: title,
          subjectId: title,
          author: author,
          coverUrl: withCover ? cover : '',
        );

    /// 豆瓣只有这一条时，自动匹配会不会用它。
    DoubanBook? pick(String candidate, String candidateAuthor, {required String title, required String mine}) =>
        WebDavMetadata.pickAutoMatch([book(candidate, candidateAuthor)], title: title, author: mine);

    test('书名一样、作者一样：直接用（作者写法略有出入、大小写不同也算）', () {
      expect(pick('九转神龙诀', '贪吃的地主', title: '九转神龙诀', mine: '贪吃的地主')?.title, '九转神龙诀');
      expect(pick('无限恐怖', 'ZHTTTY', title: '无限恐怖', mine: 'zhttty')?.title, '无限恐怖');
      expect(pick('三体Ⅱ', '刘慈欣', title: '三体2', mine: '刘慈欣')?.title, '三体Ⅱ');
    });

    test('出的是一卷：带卷数标记的 —— 作者对得上就用', () {
      const cases = [
        ('求魔1', '求魔', '耳根'),
        ('将夜（全十册）', '将夜', '猫腻'),
        ('长夜余火 1', '长夜余火', '爱潜水的乌贼'),
        ('这游戏也太真实了1-2', '这游戏也太真实了', '晨星LL'),
        ('我的治愈系游戏·壹·幸福小区', '我的治愈系游戏', '我会修空调'),
        ('采珠勿惊龙：鬼雨法螺', '采珠勿惊龙', '二郎神犬马'),
        ('唐砖1：初入大唐', '唐砖', '孑与2'),
        ('三体 Ⅱ', '三体', '刘慈欣'),
        ('半缘修仙半缘君（共四册）', '半缘修仙半缘君', '穆丹枫'),
      ];
      for (final (candidate, title, author) in cases) {
        expect(pick(candidate, author, title: title, mine: author)?.title, candidate, reason: candidate);
      }
    });

    test('书名一样但作者对不上：同名的另一部书，不乱贴', () {
      // 书架上真实遇到的情况：「造神 | 苍天白鹤」搜到的是 (美) 埃里克·拉森 的《造神》
      expect(pick('造神', '(美) 埃里克·J.拉森', title: '造神', mine: '苍天白鹤'), isNull);
      expect(pick('求魔1', '别人', title: '求魔', mine: '耳根'), isNull);
    });

    test('同一作者的另一部（外传、后传、之…）不算同一本书', () {
      expect(pick('造神外传', '苍天白鹤', title: '造神', mine: '苍天白鹤'), isNull);
      expect(pick('斗罗大陆-龙王传说', '唐家三少', title: '斗罗大陆', mine: '唐家三少'), isNull);
      expect(pick('斗破苍穹之大主宰', '天蚕土豆', title: '斗破苍穹', mine: '天蚕土豆'), isNull);
      expect(pick('一品仵作', '饭团桃子控', title: '一品女仵作', mine: '饭团桃子控'), isNull);
    });

    test('文件夹名里没认出作者：只认书名一模一样、或者结尾只多了个卷号的', () {
      expect(pick('唐砖', '孑与2', title: '唐砖', mine: '')?.title, '唐砖');
      expect(pick('唐砖1', '孑与2', title: '唐砖', mine: '')?.title, '唐砖1');
      expect(pick('唐砖1：初入大唐', '孑与2', title: '唐砖', mine: ''), isNull);
      expect(pick('唐砖之争霸天下', '某某', title: '唐砖', mine: ''), isNull);
    });

    test('没封面的不自动用；没搜到返回空；一个字的书名不自动匹配', () {
      expect(pick('将夜', '猫腻', title: '将夜', mine: '猫腻')?.title, '将夜');
      expect(WebDavMetadata.pickAutoMatch([book('将夜', '猫腻', withCover: false)], title: '将夜', author: '猫腻'), isNull);
      expect(WebDavMetadata.pickAutoMatch(const [], title: '将夜', author: '猫腻'), isNull);
      expect(WebDavMetadata.pickAutoMatch([book('将', '猫腻')], title: '将', author: '猫腻'), isNull);
    });

    test('书名比较不看空格、标点和大小写；全角数字、罗马数字换成普通数字', () {
      expect(WebDavMetadata.normalizeTitle(' 我的属性 修行人生（上）'), equals(WebDavMetadata.normalizeTitle('我的属性修行人生(上)')));
      expect(WebDavMetadata.normalizeTitle('Priest'), 'priest');
      expect(WebDavMetadata.normalizeTitle('求魔１'), '求魔1');
      expect(WebDavMetadata.normalizeTitle('三体Ⅱ'), '三体2');
      expect(WebDavMetadata.normalizeTitle('\u{20000}一书'), '\u{20000}一书');
    });

    test('去掉卷数标记；书名本身就是数字的不动', () {
      expect(WebDavMetadata.stripVolumeMarks('将夜（全十册）'), '将夜');
      expect(WebDavMetadata.stripVolumeMarks('唐砖1：初入大唐'), '唐砖');
      expect(WebDavMetadata.stripVolumeMarks('1984'), '1984');
      expect(WebDavMetadata.stripVolumeMarks('全职高手'), '全职高手');
    });

    test('找过没找着的记一笔；清掉元数据以后重新找', () {
      const path = '/dav/A造神_苍天白鹤_某某_多人_完结';
      expect(WebDavMetadata.autoChecked(path), isFalse);
      WebDavMetadata.markAutoChecked(path);
      expect(WebDavMetadata.autoChecked(path), isTrue);
      WebDavMetadata.clear(path);
      expect(WebDavMetadata.autoChecked(path), isFalse);
    });

    test('autoMatch：按认出来的书名搜（不是整个文件夹名），对上了给那一条', () async {
      final seen = <String>[];
      Future<List<DoubanBook>> fake(String keyword) async {
        seen.add(keyword);
        return [book('奥术神座', '别人'), book('奥术神座Ⅰ', '爱潜水的乌贼')];
      }

      final hit = await WebDavMetadata.autoMatch('A奥术神座_爱潜水的乌贼_北冥有声_多人_完结', search: fake);
      expect(hit?.title, '奥术神座Ⅰ');
      expect(seen, ['奥术神座']);
    });

    test('autoMatch：认不出书名的就拿文件夹名搜；对不上给空', () async {
      expect(await WebDavMetadata.autoMatch('唐砖', search: (kw) async => [book('唐砖', '孑与2')]), isNotNull);
      expect(await WebDavMetadata.autoMatch('唐砖', search: (kw) async => [book('唐砖1', '孑与2')]), isNotNull);
      expect(await WebDavMetadata.autoMatch('圣墟', search: (kw) async => [book('圣墟之人', '别人')]), isNull);
    });

    test('autoMatch：书名不到两个字的不搜', () async {
      var called = 0;
      final hit = await WebDavMetadata.autoMatch('将', search: (kw) async {
        called++;
        return [];
      });
      expect(hit, isNull);
      expect(called, 0);
    });

    test('只去明写的卷 / 部 / 季标记：结尾的裸数字要有作者把关才去', () {
      expect(WebDavMetadata.stripSequelMarks('二号首长第一部'), '二号首长');
      expect(WebDavMetadata.stripSequelMarks('庆余年 第二季'), '庆余年');
      expect(WebDavMetadata.stripSequelMarks('雪中悍刀行 上册'), '雪中悍刀行');
      expect(WebDavMetadata.stripSequelMarks('凡人修仙传大结局'), '凡人修仙传');
      expect(WebDavMetadata.stripSequelMarks('将夜（全十册）'), '将夜');
      expect(WebDavMetadata.stripSequelMarks('唐砖1'), '唐砖1', reason: '裸数字可能就是书名的一部分（大明1566）');
      expect(WebDavMetadata.stripSequelMarks('大明1566'), '大明1566');
      expect(WebDavMetadata.stripSequelMarks('第一部'), '第一部', reason: '去掉以后空了就原样返回');
      expect(WebDavMetadata.stripSequelMarks('1984'), '1984');

      expect(WebDavMetadata.relaxedTitles('唐砖1'), ['唐砖1']);
      expect(WebDavMetadata.relaxedTitles('唐砖1', guardedByAuthor: true), ['唐砖1', '唐砖']);
      expect(WebDavMetadata.relaxedTitles('唐砖1：初入大唐', guardedByAuthor: true), ['唐砖1：初入大唐', '唐砖1', '唐砖']);
      expect(WebDavMetadata.relaxedTitles('全职高手'), ['全职高手']);
      expect(WebDavMetadata.relaxedTitles('全职高手', guardedByAuthor: true), ['全职高手']);
    });

    test('书名写法是不是一样：不看空格、标点、全角半角', () {
      expect(WebDavMetadata.sameTitle('三体 Ⅱ', '三体2'), isTrue);
      expect(WebDavMetadata.sameTitle('二号首长', '二号首长'), isTrue);
      expect(WebDavMetadata.sameTitle('二号首长', '二号首长第一部'), isFalse, reason: '放宽一级才对上的不算一样');
      expect(WebDavMetadata.sameTitle('', ''), isFalse);
    });

    test('autoMatch：整名搜不到、书名带「第一部」这类卷 / 部 / 季标记，去掉标记再搜一次', () async {
      final seen = <String>[];
      Future<List<DoubanBook>> fake(String keyword) async {
        seen.add(keyword);
        // 豆瓣的真实表现：搜「二号首长第一部」一个结果都不给，搜「二号首长」才有。
        return keyword == '二号首长' ? [book('二号首长', '黄晓阳')] : [];
      }

      expect((await WebDavMetadata.autoMatch('二号首长第一部', search: fake))?.title, '二号首长');
      expect(seen, ['二号首长第一部', '二号首长']);
    });

    test('autoMatch：放宽以后作者照样把关；有作者时裸数字也放宽；没标记的只搜一次', () async {
      final seen = <String>[];
      Future<List<DoubanBook>> fake(String keyword) async {
        seen.add(keyword);
        return [book('二号首长', '别人')];
      }

      expect(
        await WebDavMetadata.autoMatch('X二号首长第一部_黄晓阳_某某_多人_完结', search: fake),
        isNull,
        reason: '同名另一人的书不贴',
      );
      expect(seen, ['二号首长第一部', '二号首长']);

      seen.clear();
      expect(
        await WebDavMetadata.autoMatch('A唐砖1_孑与2_某某_单播_完结', search: (kw) async {
          seen.add(kw);
          return kw == '唐砖' ? [book('唐砖', '孑与2')] : [];
        }),
        isNotNull,
      );
      expect(seen, ['唐砖1', '唐砖']);

      seen.clear();
      expect(await WebDavMetadata.autoMatch('全职高手', search: (kw) async {
        seen.add(kw);
        return [];
      }), isNull);
      expect(seen, ['全职高手']);
    });

    test('面板里搜书：整名搜不到就去掉卷 / 部 / 季标记再搜一次；有结果就不放宽', () async {
      final seen = <String>[];
      Future<List<DoubanBook>> fake(String keyword) async {
        seen.add(keyword);
        return keyword == '二号首长' ? [book('二号首长', '黄晓阳')] : [];
      }

      expect((await WebDavMetadata.search('二号首长第一部', lookup: fake)).single.title, '二号首长');
      expect(seen, ['二号首长第一部', '二号首长']);
      seen.clear();
      await WebDavMetadata.search('三体', lookup: (kw) async {
        seen.add(kw);
        return [book('三体', '刘慈欣')];
      });
      expect(seen, ['三体']);
      expect(await WebDavMetadata.search('  ', lookup: fake), isEmpty);
    });
  });

  group('豆瓣对不上时找喜马拉雅的同名专辑', () {
    const cover = 'https://imagev2.xmcdn.com/a.jpeg!op_type=3&columns=480&rows=480';
    XimalayaAlbum album(
      String title, {
      String id = '1',
      String anchor = '',
      String intro = '',
      bool withCover = true,
    }) =>
        XimalayaAlbum(albumId: id, title: title, coverUrl: withCover ? cover : '', anchor: anchor, intro: intro);

    test('专辑标题里有一段正好是书名才算同一张专辑；只是提到书名的不算，没封面的不用', () {
      expect(
        WebDavMetadata.pickAutoAlbum([album('【神作全集】二号首长｜官场｜第一季｜骆驼｜首席医官')], title: '二号首长第一部')
            ?.albumId,
        '1',
      );
      expect(WebDavMetadata.pickAutoAlbum([album('【官场神作】二号首长全集|精品多播权谋大戏', id: '2')], title: '二号首长第一部')?.albumId, '2');
      expect(WebDavMetadata.pickAutoAlbum([album('二号首长 第一部', id: '3')], title: '二号首长第一部')?.albumId, '3');
      expect(
        WebDavMetadata.pickAutoAlbum(
          [album('首长红人|仕途升迁|二号首长大秘'), album('走向深渊的秘书：二号首长的轨迹')],
          title: '二号首长',
        ),
        isNull,
        reason: '这两张是别的书，标题里捎带了书名',
      );
      expect(WebDavMetadata.pickAutoAlbum([album('二号首长', withCover: false)], title: '二号首长'), isNull);
      expect(WebDavMetadata.pickAutoAlbum([album('将')], title: '将'), isNull, reason: '一个字的书名不自动用');
      expect(WebDavMetadata.pickAutoAlbum(const [], title: '二号首长'), isNull);
    });

    test('autoMatchAlbum：整名搜不到就去掉卷 / 部 / 季标记再搜；都对不上给空；不到两个字不搜', () async {
      final seen = <String>[];
      Future<List<XimalayaAlbum>> fake(String keyword) async {
        seen.add(keyword);
        // 喜马拉雅这个接口匹配很死板：搜「二号首长第一部」是空的。
        return keyword == '二号首长'
            ? [album('【神作全集】二号首长｜官场｜第一季｜骆驼｜首席医官', id: '119155685', anchor: '有声的骆驼_骆驼')]
            : [];
      }

      expect((await WebDavMetadata.autoMatchAlbum('二号首长第一部', search: fake))?.albumId, '119155685');
      expect(seen, ['二号首长第一部', '二号首长']);
      expect(await WebDavMetadata.autoMatchAlbum('全职高手', search: (kw) async => [album('全职高手异世崛起')]), isNull);
      expect(await WebDavMetadata.autoMatchAlbum('将', search: fake), isNull);
      expect(seen, hasLength(2), reason: '一个字的书名不发请求');
    });

    test('面板里搜专辑：整名有结果就只搜一次，没有才放宽；结果不做取舍', () async {
      final seen = <String>[];
      Future<List<XimalayaAlbum>> fake(String keyword) async {
        seen.add(keyword);
        return keyword == '二号首长' ? [album('首长红人|仕途升迁|二号首长大秘', id: '9')] : [];
      }

      expect((await WebDavMetadata.searchAlbums('二号首长第一部', lookup: fake)).single.albumId, '9');
      expect(seen, ['二号首长第一部', '二号首长']);
      seen.clear();
      await WebDavMetadata.searchAlbums('全职高手', lookup: fake);
      expect(seen, ['全职高手']);
      expect(await WebDavMetadata.searchAlbums('  ', lookup: fake), isEmpty);
    });

    test('专辑 → 元数据：书名 / 作者 / 标签沿用原来的，换封面补简介；自动匹配不拿主播当演播', () async {
      const fallback = WebDavMeta(
        title: '二号首长第一部',
        author: '',
        description: '',
        coverUrl: 'https://img3.doubanio.com/old.jpg',
        narrator: '北冥有声',
        genres: ['多人'],
      );
      final meta = await WebDavMetadata.fromXimalaya(
        album('【神作全集】二号首长', anchor: '有声的骆驼_骆驼', intro: '截断的一小段'),
        fallback: fallback,
        fetchIntro: (albumId) async => '完整简介。',
      );
      expect(meta.title, '二号首长第一部');
      expect(meta.author, '');
      expect(meta.coverUrl, cover);
      expect(meta.description, '完整简介。');
      expect(meta.narrator, '北冥有声');
      expect(meta.genres, ['多人']);
    });

    test('详情没给简介就退回搜索结果里那段；亲手挑的才把主播当演播；专辑没封面保留原封面', () async {
      const fallback = WebDavMeta(title: '书', author: '', description: '', coverUrl: 'https://img3.doubanio.com/old.jpg');
      final picked = await WebDavMetadata.fromXimalaya(
        album('专辑', id: '5', anchor: '某某', intro: '截断的一小段', withCover: false),
        fallback: fallback,
        withNarrator: true,
        fetchIntro: (albumId) async {
          expect(albumId, '5');
          return '';
        },
      );
      expect(picked.description, '截断的一小段');
      expect(picked.narrator, '某某');
      expect(picked.coverUrl, 'https://img3.doubanio.com/old.jpg');

      final noAnchor = await WebDavMetadata.fromXimalaya(
        album('专辑', anchor: '', intro: ''),
        fallback: fallback,
        withNarrator: true,
        fetchIntro: (_) async => '完整简介。',
      );
      expect(noAnchor.narrator, '');
      expect(noAnchor.description, '完整简介。');
    });
  });

  test('计时模块认的来源标识和播放模块的一致', () {
    // 见 webdav_listen_log_test.dart 里对 sourceType 的使用；这里只保证两边常量相同。
    expect(WebDavPlayback.sourceType, 'webdav');
  });
}
