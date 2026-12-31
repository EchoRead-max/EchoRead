import 'package:echoread/business/webdav/webdav_apple.dart';
import 'package:echoread/business/webdav/webdav_baike.dart';
import 'package:flutter_test/flutter_test.dart';

/// 刮削链扩容回归：Apple 播客 / 百度百科两个新源的解析纯函数。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Apple 播客 parseResults：正常解析/大图替换/过滤坏条目', () {
    final list = ApplePodcastApi.parseResults({
      'results': [
        {
          'collectionId': 123,
          'collectionName': '三体（广播剧）',
          'artistName': '某工作室',
          'artworkUrl100': 'https://is1.mzstatic.com/100x100bb.jpg',
          'primaryGenreName': '小说',
        },
        {'collectionId': 'not-int', 'collectionName': ''},
      ],
    });
    expect(list, hasLength(1));
    expect(list.first.title, '三体（广播剧）');
    expect(list.first.author, '某工作室');
    expect(list.first.bigArtworkUrl, contains('600x600'));
    expect(list.first.bigArtworkUrl, isNot(contains('100x100')));
  });

  test('Apple 播客 parseResults：非 JSON/缺 results/空列表 → 空不抛', () {
    expect(ApplePodcastApi.parseResults('not a map'), isEmpty);
    expect(ApplePodcastApi.parseResults({'no-results': 1}), isEmpty);
    expect(ApplePodcastApi.parseResults({'results': []}), isEmpty);
  });

  test('百度百科 parseEntry：命中解析 abstract/photo；异常形态返回 null', () {
    final hit = BaikeApi.parseEntry({
      'errno': 0,
      'lemmaTitle': '三体',
      'abstract': '《三体》是刘慈欣创作的长篇科幻小说。',
      'photo': 'https://baike/cover.jpg',
    });
    expect(hit, isNotNull);
    expect(hit!.title, '三体');
    expect(hit.abstract, contains('刘慈欣'));
    expect(hit.photoUrl, 'https://baike/cover.jpg');

    expect(BaikeApi.parseEntry({'errno': -1}), isNull);
    expect(BaikeApi.parseEntry({'errno': 0, 'lemmaTitle': 'x'}), isNull,
        reason: '缺 abstract 的词条对补简介没用，按未命中处理');
    expect(BaikeApi.parseEntry('not a map'), isNull);
  });
}
