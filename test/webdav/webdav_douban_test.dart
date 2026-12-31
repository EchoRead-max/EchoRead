import 'package:echoread/business/webdav/webdav_douban.dart';
import 'package:flutter_test/flutter_test.dart';

/// 封面 Referer 只发给豆瓣图床的可信域名，避免被恶意域名或子串骗走。
void main() {
  test('只对 doubanio.com / *.doubanio.com 的 HTTPS 图片带 Referer', () {
    expect(DoubanApi.headersForCover('https://img1.doubanio.com/a.jpg'), isNotNull);
    expect(DoubanApi.headersForCover('https://doubanio.com/a.jpg'), isNotNull);
    expect(DoubanApi.headersForCover('https://img1.doubanio.com:8443/a.jpg'), isNotNull);
  });

  test('子串伪装、相似域名、非 HTTPS 一律不带头', () {
    expect(DoubanApi.headersForCover('https://doubanio.com.evil.com/a.jpg'), isNull);
    expect(DoubanApi.headersForCover('https://evil.com/?x=doubanio.com'), isNull);
    expect(DoubanApi.headersForCover('https://evil-doubanio.com/a.jpg'), isNull);
    expect(DoubanApi.headersForCover('http://img1.doubanio.com/a.jpg'), isNull);
    expect(DoubanApi.headersForCover('not a url'), isNull);
    expect(DoubanApi.headersForCover(''), isNull);
  });
}
