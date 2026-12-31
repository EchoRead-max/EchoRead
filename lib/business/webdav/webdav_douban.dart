import 'dart:convert';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// 豆瓣读书的一条搜索结果。
class DoubanBook {
  const DoubanBook({
    required this.title,
    required this.subjectId,
    this.author = '',
    this.year = '',
    this.coverUrl = '',
  });

  final String title;
  final String subjectId;
  final String author;
  final String year;

  /// 大图地址（接口给的是小图 `/view/subject/s/`，同一个文件号换成 `/l/` 就是大的）。
  final String coverUrl;

  bool get hasCover => coverUrl.isNotEmpty;

  factory DoubanBook.fromJson(Map<String, dynamic> json) {
    var pic = (json['pic'] ?? '').toString().trim();
    // 接口有时回 http:// 图床地址：统一升 https——既避开 iOS ATS 明文拦截，
    // 也让 headersForCover 正常带上防盗链 Referer（http 下它直接返回 null）。
    if (pic.startsWith('http://')) pic = 'https://${pic.substring('http://'.length)}';
    return DoubanBook(
      title: (json['title'] ?? '').toString().trim(),
      subjectId: (json['id'] ?? '').toString().trim(),
      author: _authorOf(json['author_name']),
      year: (json['year'] ?? '').toString().trim(),
      coverUrl: pic.startsWith('https://') ? pic.replaceFirst('/view/subject/s/', '/view/subject/l/') : pic,
    );
  }

  /// 多作者时接口回的是数组。
  static String _authorOf(Object? raw) {
    if (raw is List) return raw.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).join(' / ');
    return (raw ?? '').toString().trim();
  }
}

/// 豆瓣没正常响应（限流、维护、跳去验证页）。
///
/// 这和「搜到了、但没有这本书」不是一回事：前者不该记成「这本书没有」。
class DoubanUnavailable implements Exception {
  const DoubanUnavailable(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'DoubanUnavailable(status=$statusCode)';
}

/// 豆瓣读书的公开检索接口（不用登录）。
///
/// 喜马拉雅的检索现在要登录、网页接口又有风控，所以刮削换到这里。
/// 两个接口都是给浏览器用的普通页面/接口，打开一本书时各请求一次，搜不到不再重试。
class DoubanApi {
  DoubanApi._();

  static const Duration timeout = Duration(seconds: 15);

  /// 豆瓣的封面有防盗链：不带 Referer 会 403。
  static const Map<String, String> coverHeaders = {'Referer': 'https://book.douban.com/'};

  static const String _host = 'book.douban.com';
  static const String _searchPath = '/j/subject_suggest';
  // 手机版页面里没有简介，桌面版才有。
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36';

  static const Map<String, String> _headers = {
    'User-Agent': _userAgent,
    'Accept-Language': 'zh-CN,zh;q=0.9',
  };

  /// 豆瓣图床的图片要带 Referer；别的来源（喜马拉雅等）不带头，原样加载。
  ///
  /// 按 host 精确匹配，不能用子串：`doubanio.com.evil.com`、
  /// `https://evil.com/?doubanio.com` 这类地址不能拿到豆瓣 Referer。
  /// 非 HTTPS 图片也不带，避免明文请求里泄露来源。
  static Map<String, String>? headersForCover(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') return null;
    final host = uri.host.toLowerCase();
    if (host == 'doubanio.com' || host.endsWith('.doubanio.com')) return coverHeaders;
    return null;
  }

  /// 按关键词搜图书。完全同名的排在最前面，最多返回 [limit] 条。
  static Future<List<DoubanBook>> search(String keyword, {http.Client? client, int limit = 8}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final http.Client httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(Uri.https(_host, _searchPath, {'q': kw}), headers: _headers)
          .timeout(timeout);
      if (response.statusCode != 200) {
        LogUtils.loge('WEBDAV', 'douban search status=${response.statusCode}');
        throw DoubanUnavailable(response.statusCode);
      }
      final body = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      if (body is! List) return const [];
      final books = body
          .whereType<Map>()
          .map((e) => DoubanBook.fromJson(Map<String, dynamic>.from(e)))
          .where((book) => book.title.isNotEmpty)
          .toList();
      // 完全同名的排前面，其余保持接口给的顺序（List.sort 不保证稳定，这里手动分两段）。
      final key = kw.toLowerCase();
      final exact = books.where((book) => book.title.toLowerCase() == key).toList();
      final rest = books.where((book) => book.title.toLowerCase() != key).toList();
      return [...exact, ...rest].take(limit).toList();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'douban search failed: $e');
      rethrow;
    } finally {
      if (client == null) httpClient.close();
    }
  }

  /// 图书详情页的简介（页面里第一个 intro 段）。拿不到就回空串，不影响其它信息。
  static Future<String> fetchDescription(String subjectId, {http.Client? client}) async {
    if (subjectId.isEmpty) return '';
    final http.Client httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(Uri.https(_host, '/subject/$subjectId/'), headers: _headers)
          .timeout(timeout);
      if (response.statusCode != 200) return '';
      return descriptionFromHtml(utf8.decode(response.bodyBytes, allowMalformed: true));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'douban description failed: $e');
      return '';
    } finally {
      if (client == null) httpClient.close();
    }
  }

  static final RegExp _introBlock = RegExp(r'<div class="intro">([\s\S]*?)</div>');
  static final RegExp _tag = RegExp(r'<[^>]+>');

  /// 从图书详情页的 HTML 里取简介正文。
  @visibleForTesting
  static String descriptionFromHtml(String html) {
    final match = _introBlock.firstMatch(html);
    if (match == null) return '';
    final text = (match.group(1) ?? '').replaceAll(_tag, '').replaceAll('\r', '');
    final lines = const LineSplitter().convert(text).map((line) => _collapse(_unescape(line).trim()));
    return lines.where((line) => line.isNotEmpty).join('\n');
  }

  /// 段首缩排留下的连续空格并成一个。
  static final RegExp _spaces = RegExp(r'[ \t\u00a0\u3000]+');

  static String _collapse(String text) => text.replaceAll(_spaces, ' ');

  static String _unescape(String text) => text
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&ldquo;', '“')
      .replaceAll('&rdquo;', '”')
      .replaceAll('&hellip;', '…')
      .replaceAll('&mdash;', '—');
}
