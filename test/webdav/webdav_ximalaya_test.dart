import 'dart:convert';

import 'package:echoread/business/webdav/webdav_ximalaya.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 喜马拉雅公开检索接口（只取元数据：封面、主播、简介）。
void main() {
  group('搜索接口', () {
    test('请求老版客户端的检索接口，不带登录；docs 解析成专辑，封面换成 https 固定尺寸', () async {
      final client = MockClient((request) async {
        expect(request.url.host, 'search.ximalaya.com');
        expect(request.url.path, '/front/v1');
        expect(request.url.queryParameters['kw'], '二号首长');
        // 不带这个参数接口会把付费 / 会员专辑全滤掉。
        expect(request.url.queryParameters['paidFilter'], 'false');
        expect(request.headers['Authorization'], isNull);
        expect(request.headers['Cookie'], isNull);
        return http.Response(
          jsonEncode({
            'response': {
              'totalPage': 1,
              'numFound': 2,
              'docs': [
                {
                  'id': 119155685,
                  'title': '【神作全集】二号首长｜官场｜第一季｜骆驼｜首席医官',
                  'nickname': '有声的骆驼_骆驼',
                  'cover_path':
                      'http://imagev2.xmcdn.com/storages/8bf6/1A/26/GAqh.jpg!op_type=3&columns=290&rows=290&magick=png',
                  'intro': '《二号首长：当官是一门技术活》讲述传媒王子唐小舟……',
                  'is_finished': '0',
                  'tracks': '1181',
                },
                {
                  'id': 127594543,
                  'title': '【官场神作】二号首长全集',
                  'nickname': '锦文传媒',
                  'cover': '//imagev2.xmcdn.com/storages/x.jpeg',
                  'is_finished': '2',
                  'tracks': 851,
                },
                {'title': '没有编号的条目不要'},
              ],
            },
          }),
          200,
          headers: {'content-type': 'text/plain; charset=UTF-8'},
        );
      });
      final albums = await XimalayaApi.search('二号首长', client: client);
      expect(albums, hasLength(2));
      expect(albums.first.albumId, '119155685');
      expect(albums.first.title, '【神作全集】二号首长｜官场｜第一季｜骆驼｜首席医官');
      expect(albums.first.anchor, '有声的骆驼_骆驼');
      expect(albums.first.finished, isFalse);
      expect(albums.first.tracks, 1181);
      expect(albums.first.intro, '《二号首长：当官是一门技术活》讲述传媒王子唐小舟……');
      expect(albums.first.coverUrl, 'https://imagev2.xmcdn.com/storages/8bf6/1A/26/GAqh.jpg!op_type=3&columns=480&rows=480');
      expect(albums[1].finished, isTrue);
      expect(albums[1].tracks, 851);
      expect(albums[1].coverUrl, 'https://imagev2.xmcdn.com/storages/x.jpeg!op_type=3&columns=480&rows=480');
    });

    test('没正常响应（风控 / 限流）抛出，不当成「没搜到」；回的不是 JSON 也一样', () async {
      await expectLater(
        XimalayaApi.search('x', client: MockClient((_) async => http.Response('blocked', 403))),
        throwsA(isA<XimalayaUnavailable>()),
      );
      await expectLater(
        XimalayaApi.search('x', client: MockClient((_) async => http.Response('<html>verify</html>', 200))),
        throwsA(isA<XimalayaUnavailable>()),
      );
    });

    test('网络异常原样抛出；空关键词不搜；回的结构不对才是空结果', () async {
      await expectLater(
        XimalayaApi.search('x', client: MockClient((_) async => throw http.ClientException('down'))),
        throwsA(isA<http.ClientException>()),
      );
      expect(await XimalayaApi.search('   ', client: MockClient((_) async => throw StateError('不该发请求'))), isEmpty);
      expect(await XimalayaApi.search('x', client: MockClient((_) async => http.Response('{}', 200))), isEmpty);
      expect(await XimalayaApi.search('x', client: MockClient((_) async => http.Response('[]', 200))), isEmpty);
    });
  });

  group('专辑简介', () {
    test('详情接口取 richIntro：去标签、段落换行、还原转义', () async {
      final client = MockClient((request) async {
        expect(request.url.host, 'www.ximalaya.com');
        expect(request.url.path, '/revision/album/v1/simple');
        expect(request.url.queryParameters['albumId'], '127594543');
        expect(request.headers['Cookie'], isNull);
        return http.Response(
          jsonEncode({
            'ret': 200,
            'data': {
              'albumPageMainInfo': {
                'albumTitle': 'x',
                'richIntro':
                    '<p style="color:#333">传媒王子唐小舟，&nbsp;在报社受到总编辑的无情打压。<br /></p><p>第二段 &amp; 结尾&#20013;</p>',
                'shortIntro': '短简介',
              },
            },
          }),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });
      expect(
        await XimalayaApi.fetchIntro('127594543', client: client),
        '传媒王子唐小舟， 在报社受到总编辑的无情打压。\n第二段 & 结尾中',
      );
    });

    test('详情拿不到就回空串；richIntro 空时退回 shortIntro', () async {
      expect(await XimalayaApi.fetchIntro('1', client: MockClient((_) async => http.Response('x', 500))), '');
      expect(await XimalayaApi.fetchIntro('', client: MockClient((_) async => throw StateError('不该发请求'))), '');
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'data': {
              'albumPageMainInfo': {'richIntro': '', 'shortIntro': '短简介'},
            },
          }),
          200,
          // 假响应里带中文：要声明 UTF-8（http.Response 默认按 latin1 编码）。
          headers: const {'content-type': 'application/json; charset=utf-8'},
        ),
      );
      expect(await XimalayaApi.fetchIntro('1', client: client), '短简介');
      expect(await XimalayaApi.fetchIntro('1', client: MockClient((_) async => http.Response('not json', 200))), '');
    });

    test('宣传语和「购买须知」之类不要：从「内容简介」起，到营销小标题止', () {
      const raw = '新书速递：某书已上线，点击书名一键直达！！！【内容简介】叶兴盛是教育局公认的劳模。【购买须知】1、本作品为付费专辑。2、版权归';
      expect(XimalayaApi.plainIntro(raw), '叶兴盛是教育局公认的劳模。');
      expect(XimalayaApi.plainIntro('【内容简介】\n Dry long text with space'), 'Dry long text with space');
      expect(XimalayaApi.plainIntro('干干净净的一段简介。'), '干干净净的一段简介。');
      expect(XimalayaApi.plainIntro('<p>带标签的简介<br></p>'), '带标签的简介');
      expect(XimalayaApi.plainIntro(''), '');
    });
  });

  group('封面地址', () {
    test('协议相对 / http 统一成 https，去掉原尺寸参数换成固定尺寸', () {
      expect(
        XimalayaApi.normalizeCover('//imagev2.xmcdn.com/a/b.jpeg'),
        'https://imagev2.xmcdn.com/a/b.jpeg!op_type=3&columns=480&rows=480',
      );
      expect(
        XimalayaApi.normalizeCover('http://fdfs.xmcdn.com/group84/M08/40/E1/wKg5.jpg!op_type=3&columns=290&rows=290&magick=png'),
        'https://fdfs.xmcdn.com/group84/M08/40/E1/wKg5.jpg!op_type=3&columns=480&rows=480',
      );
      expect(
        XimalayaApi.normalizeCover('  https://image.ximalaya.com/x.png  '),
        'https://image.ximalaya.com/x.png!op_type=3&columns=480&rows=480',
      );
    });

    test('只认自家图床：别的域名、非 http、空值一律不要', () {
      expect(XimalayaApi.normalizeCover('https://evil.com/a.jpg'), '');
      expect(XimalayaApi.normalizeCover('https://xmcdn.com.evil.com/a.jpg'), '');
      expect(XimalayaApi.normalizeCover('https://evil-xmcdn.com/a.jpg'), '');
      expect(XimalayaApi.normalizeCover('ftp://imagev2.xmcdn.com/a.jpg'), '');
      expect(XimalayaApi.normalizeCover('javascript:alert(1)'), '');
      expect(XimalayaApi.normalizeCover(''), '');
    });
  });
}
