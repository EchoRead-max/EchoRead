import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_apple.dart';
import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:echoread/business/webdav/webdav_match_sheet.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/webdav/webdav_ximalaya.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「匹配元数据」面板：豆瓣（纸质书）和喜马拉雅（有声书专辑）一起搜，专辑排在小标题
/// 后面；挑专辑后带封面 / 简介 / 演播保存。联网搜索全部注入假的，不产生真实请求。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const book = '/dav/二号首长第一部';
  const doubanCover = 'https://img3.doubanio.com/view/subject/l/public/s1.jpg';
  const albumCover = 'https://imagev2.xmcdn.com/a.jpeg!op_type=3&columns=480&rows=480';
  const albumTitle = '【神作全集】二号首长｜官场｜第一季｜骆驼｜首席医官';

  final doubanHit = [const DoubanBook(title: '二号首长', subjectId: '6085181', author: '黄晓阳', year: '2011', coverUrl: doubanCover)];
  final albumHit = [
    XimalayaAlbum(albumId: '119155685', title: albumTitle, coverUrl: albumCover, anchor: '有声的骆驼_骆驼', intro: '截断的一小段', tracks: 1181),
  ];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  /// 打开面板。豆瓣的真实表现是搜「二号首长第一部」为空——面板会放宽一级再搜，
  /// 所以假搜索对「二号首长」也给结果，模拟放宽后搜到。
  Future<void> openSheet(
    WidgetTester tester, {
    required Future<List<DoubanBook>> Function(String keyword) bookSearch,
    required Future<List<XimalayaAlbum>> Function(String keyword) albumSearch,
    Future<List<ApplePodcast>> Function(String keyword)? podcastSearch,
    Future<String> Function(String albumId)? introSearch,
    void Function(WebDavMeta meta, String? subjectId)? onSaved,
  }) async {
    // 每次都换一棵全新的组件树：不然上一个场景的面板还开着，挡住这次的「open」。
    await tester.pumpWidget(MaterialApp(
      key: UniqueKey(),
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAppSheet<void>(
              context,
              isScrollControlled: true,
              builder: (_) => WebDavMatchSheet(
                bookPath: book,
                bookName: '二号首长第一部',
                hasSaved: false,
                onSaved: onSaved ?? (_, _) {},
                onCleared: () {},
                bookSearch: bookSearch,
                albumSearch: albumSearch,
                podcastSearch: podcastSearch ?? (keyword) async => const [],
                introSearch: introSearch,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('豆瓣和喜马拉雅一起搜：豆瓣排前面，专辑在小标题后面；挑专辑后带封面 / 简介 / 演播保存', (tester) async {
    final saved = <(WebDavMeta, String?)>[];
    final askedAlbums = <String>[];
    await openSheet(
      tester,
      bookSearch: (keyword) async => keyword == '二号首长' ? doubanHit : [],
      albumSearch: (keyword) async => keyword == '二号首长' ? albumHit : [],
      introSearch: (albumId) async {
        askedAlbums.add(albumId);
        return '完整简介。';
      },
      onSaved: (meta, subjectId) => saved.add((meta, subjectId)),
    );

    // 两边都搜到了；整名「二号首长第一部」为空时各自放宽到「二号首长」再搜了一次。
    expect(find.text('二号首长'), findsOneWidget, reason: '豆瓣的结果');
    expect(find.text('webdav.match_albums'), findsOneWidget, reason: '专辑小标题');
    expect(find.text(albumTitle), findsOneWidget);
    expect(find.textContaining('webdav.album_tracks'), findsOneWidget);
    expect(tester.getTopLeft(find.text('二号首长')).dy, lessThan(tester.getTopLeft(find.text('webdav.match_albums')).dy),
        reason: '豆瓣的结果排在专辑前面');
    expect(find.text('webdav.match_failed'), findsNothing);
    expect(saved, isEmpty);

    await tester.tap(find.text(albumTitle));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(askedAlbums, ['119155685'], reason: '点专辑才去取它的完整简介');
    expect(saved, hasLength(1));
    final (meta, subjectId) = saved.single;
    expect(subjectId, isNull, reason: '专辑的简介已经在面板里取全，不用再去豆瓣取');
    expect(meta.title, '二号首长第一部', reason: '专辑标题带着宣传词，书名用输入框里的');
    expect(meta.author, '');
    expect(meta.coverUrl, albumCover);
    expect(meta.description, '完整简介。');
    expect(meta.narrator, '有声的骆驼_骆驼', reason: '亲手挑的就是这个版本，主播当演播');
  });

  testWidgets('一边失败不影响另一边；两边都没搜到才提示没搜到，两边都失败才提示失败', (tester) async {
    Future<List<DoubanBook>> down(String keyword) async => throw StateError('douban down');
    Future<List<XimalayaAlbum>> noAlbums(String keyword) async => [];
    Future<List<DoubanBook>> noBooks(String keyword) async => [];

    await openSheet(tester, bookSearch: down, albumSearch: (keyword) async => albumHit);
    expect(find.text(albumTitle), findsOneWidget, reason: '豆瓣挂了，喜马拉雅的结果照常显示');
    expect(find.text('webdav.match_failed'), findsNothing);

    await openSheet(tester, bookSearch: noBooks, albumSearch: noAlbums);
    expect(find.text('webdav.match_empty'), findsOneWidget);
    expect(find.text('webdav.match_albums'), findsNothing, reason: '没有专辑就不出小标题');

    await openSheet(tester, bookSearch: down, albumSearch: (keyword) async => throw StateError('ximalaya down'));
    expect(find.text('webdav.match_failed'), findsOneWidget);
    expect(find.text('webdav.match_empty'), findsNothing);
  });

  testWidgets('一个源失败、另一个源为空：提示失败可重试，不能误报「没搜到」', (tester) async {
    Future<List<DoubanBook>> down(String keyword) async => throw StateError('douban down');
    Future<List<XimalayaAlbum>> empty(String keyword) async => [];

    await openSheet(tester, bookSearch: down, albumSearch: empty);
    expect(find.text('webdav.match_failed'), findsOneWidget);
    expect(find.text('webdav.match_empty'), findsNothing,
        reason: '失败源里可能正好有这本书，不能告诉用户「没有」');
  });
}
