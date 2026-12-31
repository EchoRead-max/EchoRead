import 'dart:convert';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// 喜马拉雅的一个专辑（有声书、广播剧……）。这里只取它的元数据：封面、主播、简介。
class XimalayaAlbum {
  const XimalayaAlbum({
    required this.albumId,
    required this.title,
    this.coverUrl = '',
    this.anchor = '',
    this.intro = '',
    this.finished = false,
    this.tracks = 0,
  });

  final String albumId;
  final String title;

  /// 已经处理过的封面地址：https、去掉原有尺寸参数、换成固定尺寸。
  final String coverUrl;

  /// 主播 / 上传者的昵称。
  final String anchor;

  /// 简介。搜索接口给的只有一小段，完整的要另外取 [XimalayaApi.fetchIntro]。
  final String intro;
  final bool finished;
  final int tracks;

  bool get hasCover => coverUrl.isNotEmpty;

  /// 搜索接口 `docs` 里的一条。
  factory XimalayaAlbum.fromJson(Map json) => XimalayaAlbum(
        albumId: (json['id'] ?? json['albumId'] ?? '').toString().trim(),
        title: (json['title'] ?? '').toString().trim(),
        coverUrl: XimalayaApi.normalizeCover((json['cover_path'] ?? json['cover'] ?? '').toString()),
        anchor: (json['nickname'] ?? '').toString().trim(),
        intro: XimalayaApi.plainIntro((json['intro'] ?? '').toString()),
        finished: '${json['is_finished']}' == '2',
        tracks: int.tryParse('${json['tracks']}') ?? 0,
      );
}

/// 喜马拉雅没正常响应（风控、维护）。
///
/// 和「搜到了、但没有这本书」不是一回事：前者不该记成「这本书没有」。
class XimalayaUnavailable implements Exception {
  const XimalayaUnavailable(this.statusCode);

  final int statusCode;

  @override
  String toString() => 'XimalayaUnavailable(status=$statusCode)';
}

/// 喜马拉雅的公开检索接口（老版客户端用的那个），不用登录。
///
/// 只用来给本地有声书补元数据：按书名搜专辑，取封面、主播和简介。网页版的检索
/// 有风控，这里不碰。打开一本没匹配过的书时请求一两次，搜不到不再重试。
class XimalayaApi {
  XimalayaApi._();

  static const Duration timeout = Duration(seconds: 15);

  static const String _searchHost = 'search.ximalaya.com';
  static const String _searchPath = '/front/v1';
  static const String _detailHost = 'www.ximalaya.com';
  static const String _detailPath = '/revision/album/v1/simple';

  static const String _userAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.3 Mobile/15E148 Safari/604.1';

  static const Map<String, String> _headers = {
    'User-Agent': _userAgent,
    'Accept-Language': 'zh-CN,zh;q=0.9',
  };

  /// 按关键词搜专辑。网络等异常原样抛出，没正常响应抛 [XimalayaUnavailable]。
  static Future<List<XimalayaAlbum>> search(String keyword, {http.Client? client}) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    final http.Client httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(
            Uri.https(_searchHost, _searchPath, {
              'core': 'album',
              'kw': kw,
              'page': '1',
              'rows': '20',
              'spellchecker': 'true',
              'condition': 'relation',
              'device': 'android',
              'version': '9.0.75',
              // 不带这个参数接口会把付费 / 会员专辑全滤掉。
              'paidFilter': 'false',
            }),
            headers: _headers,
          )
          .timeout(timeout);
      if (response.statusCode != 200) {
        LogUtils.loge('WEBDAV', 'ximalaya search status=${response.statusCode}');
        throw XimalayaUnavailable(response.statusCode);
      }
      return albumsFromJson(_decode(response, response.statusCode));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'ximalaya search failed: $e');
      rethrow;
    } finally {
      if (client == null) httpClient.close();
    }
  }

  /// 专辑详情里的完整简介（搜索结果里那段是截断的）。拿不到就回空串，不影响其它信息。
  static Future<String> fetchIntro(String albumId, {http.Client? client}) async {
    if (albumId.isEmpty) return '';
    final http.Client httpClient = client ?? http.Client();
    try {
      final response = await httpClient
          .get(Uri.https(_detailHost, _detailPath, {'albumId': albumId}), headers: _headers)
          .timeout(timeout);
      if (response.statusCode != 200) return '';
      return introFromJson(_decodeOrNull(response));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'ximalaya intro failed: $e');
      return '';
    } finally {
      if (client == null) httpClient.close();
    }
  }

  static Object? _decodeOrNull(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } catch (_) {
      return null;
    }
  }

  /// 回的不是 JSON（风控页之类）也算没正常响应。
  static Object? _decode(http.Response response, int statusCode) =>
      _decodeOrNull(response) ?? (throw XimalayaUnavailable(statusCode));

  /// 搜索接口的返回：`response.docs` 是专辑列表。
  @visibleForTesting
  static List<XimalayaAlbum> albumsFromJson(Object? body) {
    if (body is! Map) return const [];
    final response = body['response'];
    if (response is! Map) return const [];
    return (response['docs'] as List? ?? const [])
        .whereType<Map>()
        .map(XimalayaAlbum.fromJson)
        .where((album) => album.albumId.isNotEmpty && album.title.isNotEmpty)
        .toList();
  }

  /// 专辑详情接口的返回：`data.albumPageMainInfo.richIntro` 是完整简介。
  @visibleForTesting
  static String introFromJson(Object? body) {
    if (body is! Map) return '';
    final data = body['data'];
    final info = data is Map ? data['albumPageMainInfo'] : null;
    if (info is! Map) return '';
    final rich = (info['richIntro'] ?? '').toString();
    return plainIntro(rich.isNotEmpty ? rich : (info['shortIntro'] ?? '').toString());
  }

  /// 封面地址统一成可以直接加载的样子：`//imagev2.xmcdn.com/a.jpg!op_type=…` →
  /// `https://imagev2.xmcdn.com/a.jpg!op_type=3&columns=480&rows=480`。
  ///
  /// 只认喜马拉雅自家图床；原地址带着的尺寸参数先去掉（搜索接口给的很小），换成
  /// 详情页够用的大小（120×160 @3x）。别的域名一律不要。
  @visibleForTesting
  static String normalizeCover(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';
    if (url.startsWith('//')) url = 'https:$url';
    url = url.replaceFirst(RegExp(r'^http://', caseSensitive: false), 'https://');
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme.toLowerCase() != 'https') return '';
    final host = uri.host.toLowerCase();
    final own = host == 'xmcdn.com' ||
        host.endsWith('.xmcdn.com') ||
        host == 'ximalaya.com' ||
        host.endsWith('.ximalaya.com');
    if (!own) return '';
    return '${url.split('!').first}!op_type=3&columns=480&rows=480';
  }

  static final RegExp _tag = RegExp(r'<[^>]+>');
  static final RegExp _break = RegExp(r'<(?:br|/p|/div)\s*/?>', caseSensitive: false);
  static final RegExp _spaces = RegExp(r'[ \t\u00a0\u3000]+');

  /// 专辑简介是一小段 HTML：去掉标签，段落换成换行，还原转义字符。
  @visibleForTesting
  static String introFromHtml(String html) {
    final text = html.replaceAll(_break, '\n').replaceAll(_tag, '');
    final lines = const LineSplitter()
        .convert(_unescape(text).replaceAll('\r', ''))
        .map((line) => line.replaceAll(_spaces, ' ').trim());
    return lines.where((line) => line.isNotEmpty).join('\n');
  }

  // 「内容简介」之前是宣传语。
  static final RegExp _contentStart = RegExp(
    r'[【\[]\s*(?:内容简介|内容介绍|内容简述|作品简介|简介)\s*[】\]]\s*[:：]?|内(?:容)?简介\s*[:：]',
  );

  // 简介正文后面的营销小标题：「【购买须知】」「【版权申明】」「【社群福利】」。
  static final RegExp _promo = RegExp(
    r'[【\[][^】\]]*(?:须知|版权|声明|申明|提示|福利|社群|加群|微信|催更|活动|新书|推荐|订阅|关注|合作|专辑|更新)[^】\]]*[】\]]',
  );

  /// 接口给的简介原样是带标签的、或者夹着宣传语的，整理成能直接显示的正文。
  @visibleForTesting
  static String plainIntro(String raw) {
    var body = introFromHtml(raw);
    final start = _contentStart.firstMatch(body);
    if (start != null) body = body.substring(start.end);
    final promo = _promo.firstMatch(body);
    if (promo != null) body = body.substring(0, promo.start);
    return body.trim();
  }

  static final RegExp _entity = RegExp(r'&(#[xX]?[0-9a-fA-F]+|[a-zA-Z][a-zA-Z0-9]*);');

  static const Map<String, String> _namedEntities = {
    'nbsp': ' ',
    'ensp': ' ',
    'emsp': ' ',
    'amp': '&',
    'lt': '<',
    'gt': '>',
    'quot': '"',
    'apos': "'",
    'ldquo': '“',
    'rdquo': '”',
    'lsquo': '‘',
    'rsquo': '’',
    'hellip': '…',
    'mdash': '—',
    'ndash': '–',
    'middot': '·',
    'copy': '©',
  };

  static String _unescape(String text) => text.replaceAllMapped(_entity, (match) {
        final body = match.group(1)!;
        if (body.startsWith('#')) {
          final hex = body[1] == 'x' || body[1] == 'X';
          final code = int.tryParse(hex ? body.substring(2) : body.substring(1), radix: hex ? 16 : 10);
          // 排除码位越界与 UTF-16 孤立代理区（0xD800~0xDFFF）：否则
          // &#xD800; 这类畸形实体会生成非法 Unicode，污染元数据/JSON。
          if (code == null || code < 0 || code > 0x10FFFF ||
              (code >= 0xD800 && code <= 0xDFFF) || code == 0xFFFE || code == 0xFFFF) {
            return match.group(0)!;
          }
          return String.fromCharCode(code);
        }
        return _namedEntities[body] ?? match.group(0)!;
      });
}
