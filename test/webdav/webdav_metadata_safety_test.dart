import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_ximalaya.dart';
import 'package:flutter_test/flutter_test.dart';

/// 书名放宽重搜的安全边界：只放宽真正的卷 / 部 / 季标记，不能把正标题里的
/// 冒号副标题砍掉——「重生：我的1979」砍成「重生」会贴到另一本书上。
void main() {
  test('relaxedTitles 只放宽卷 / 部 / 季标记，不砍正标题里的冒号', () {
    expect(WebDavMetadata.relaxedTitles('重生：我的1979'), ['重生：我的1979']);
    expect(WebDavMetadata.relaxedTitles('唐砖1：初入大唐'), ['唐砖1：初入大唐'],
        reason: '没有作者把关时不搜「唐砖」，避免撞到同名书');
    expect(WebDavMetadata.relaxedTitles('唐砖1：初入大唐', guardedByAuthor: true),
        ['唐砖1：初入大唐', '唐砖1', '唐砖']);
    expect(WebDavMetadata.relaxedTitles('重生：我的1979', guardedByAuthor: true), ['重生：我的1979'],
        reason: '普通冒号副标题即使有作者也不放宽，避免同作者另一本书误贴');
    expect(WebDavMetadata.relaxedTitles('重生：我的1979', guardedByAuthor: true), isNot(contains('重生：我的')),
        reason: '结尾的 1979 是年份，不能当卷号砍掉');
    expect(WebDavMetadata.relaxedTitles('1984', guardedByAuthor: true), ['1984']);
    expect(WebDavMetadata.relaxedTitles('二号首长第一部'), ['二号首长第一部', '二号首长']);
    expect(WebDavMetadata.relaxedTitles('二号首长第一部：官场笔记'), ['二号首长第一部：官场笔记', '二号首长']);
  });

  test('豆瓣自动匹配：冒号标题不会砍成短名后贴错书', () async {
    final asked = <String>[];
    final hit = await WebDavMetadata.autoMatch(
      '重生：我的1979',
      search: (keyword) async {
        asked.add(keyword);
        return const [
          DoubanBook(title: '重生', subjectId: '1', author: '', coverUrl: 'https://img.example.com/a.jpg'),
        ];
      },
    );
    expect(hit, isNull);
    expect(asked, ['重生：我的1979'], reason: '不能再用「重生」去搜并接受同名结果');
  });

  test('喜马拉雅自动匹配：冒号标题不会和短名专辑对上', () {
    const albums = [
      XimalayaAlbum(albumId: '1', title: '重生', coverUrl: 'https://imagev2.xmcdn.com/a.jpg'),
    ];
    expect(WebDavMetadata.pickAutoAlbum(albums, title: '重生：我的1979'), isNull);
  });

  test('专辑标题里的续作分隔不能被当成第一部', () {
    const cover = 'https://imagev2.xmcdn.com/a.jpg';
    for (final sequel in ['三体-黑暗森林', '三体：黑暗森林', '三体/黑暗森林', '三体 黑暗森林']) {
      expect(
        WebDavMetadata.pickAutoAlbum(
          [XimalayaAlbum(albumId: 'x', title: sequel, coverUrl: cover)],
          title: '三体',
        ),
        isNull,
        reason: '$sequel 是第二部，不能给《三体》第一部当元数据',
      );
    }
    expect(
      WebDavMetadata.pickAutoAlbum(
        [const XimalayaAlbum(albumId: 'ok', title: '【神作全集】三体｜刘慈欣', coverUrl: cover)],
        title: '三体',
      )?.albumId,
      'ok',
    );
  });

  test('豆瓣挂了也要继续试喜马拉雅；只有两个源都明确没有才可标记已搜', () async {
    const album = XimalayaAlbum(albumId: 'a1', title: '二号首长', coverUrl: 'https://imagev2.xmcdn.com/a.jpg');
    var albumAsked = 0;
    final fallback = await WebDavMetadata.autoMatchAny(
      '二号首长',
      doubanMatch: (_) async => throw StateError('douban down'),
      albumMatch: (_) async {
        albumAsked++;
        return album;
      },
      podcastSearch: (_) async => const [],
      baikeLookup: (_) async => null,
    );
    expect(albumAsked, 1, reason: '豆瓣挂了不能把整条链断掉');
    expect(fallback.album?.albumId, 'a1');
    expect(fallback.failed, isTrue, reason: '有源失败，不能记「搜过没找到」');

    final bothNone = await WebDavMetadata.autoMatchAny(
      '没有这本书',
      doubanMatch: (_) async => null,
      albumMatch: (_) async => null,
      podcastSearch: (_) async => const [],
      baikeLookup: (_) async => null,
    );
    expect(bothNone.album, isNull);
    expect(bothNone.failed, isFalse);

    final albumDown = await WebDavMetadata.autoMatchAny(
      '没有这本书',
      doubanMatch: (_) async => null,
      albumMatch: (_) async => throw StateError('ximalaya down'),
      podcastSearch: (_) async => const [],
      baikeLookup: (_) async => null,
    );
    expect(albumDown.album, isNull);
    expect(albumDown.failed, isTrue);
  });
}
