import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_rate_limit.dart';
import 'package:echoread/business/webdav/webdav_sort.dart' as name_sort;

/// 百度网盘开放平台 REST API 客户端（只做网盘侧需要的三个动作）：
/// 列目录、取下载直链、配额。全部需要 access_token。
///
/// 文档: https://pan.baidu.com/union/doc
/// * 列目录:   `GET /rest/2.0/xpan/file?method=list&dir=<目录>&limit=1000&start=<起>`
/// * 下载直链: `GET /rest/2.0/xpan/multimedia?method=filemetas&fsids=[<fsid>]&dlink=1`
///             （返回 list[0].dlink；请求 dlink 需附带 access_token 并带
///               `User-Agent: pan.baidu.com`，302 到下载节点，支持 Range 断点/拖动）
/// * 配额:     GET /api/quota
///
/// 网关行为约定：HTTP 401 / body errno=111（token 失效）→ [_getWithRetry]
/// 先回调 [onTokenExpired] 丢掉本地缓存的 access_token，再重新取 token 重试一次；
/// 重试后仍是 111 → 抛 [BaiduAuthRequired]（只能重新走授权页）。
class BaiduPanApi {
  BaiduPanApi({required this.tokenProvider});

  /// 返回当前可用的 access_token（上层负责过期刷新）。
  final Future<String> Function() tokenProvider;

  /// token 被服务端拒绝（errno=111/401）时回调：丢缓存、促刷新。
  /// 参数是**被拒绝的那个 token**，供 [BaiduStore.forgetAccessToken] 核对——
  /// 并发请求先后遇 111 时，避免晚到的回调把别人刚刷出来的新 token 删掉。
  /// 由接入层（BaiduHttp.init）接到 BaiduStore.forgetAccessToken；单测可不接。
  static Future<void> Function([String? rejectedToken])? onTokenExpired;

  /// GET 可注入实现（返回 body 解析后的 JSON 或原始字节由调用方决定；
  /// 这里统一 JSON）。真机由接入层注入 dio/http；单测注入假响应。
  /// ❗默认实现的消息不带 URL：query 里有 access_token。
  static Future<Map<String, dynamic>> Function(String url) httpGetJson =
      (url) async => throw UnimplementedError('httpGetJson 需由接入层注入');

  /// 进程级共享的限频熔断器：所有 API 实例共用一个冷却状态，防止列目录、
  /// 取直链、配额查询同时撞 31034 后各自为战把风控推高。
  static BaiduRateLimiter rateLimiter = BaiduRateLimiter();

  static void resetRateLimiterForTesting() => rateLimiter.reset();

  /// 网盘根目录。
  static const String rootPath = '/';

  /// list 单页条数上限（百度硬限制）。
  static const int _pageLimit = 1000;

  /// 分页拉全的保险丝：防异常响应（每页都一样等）造成死循环。
  static const int _maxPages = 30;

  /// 带 token 失效重试与限频退避的 GET：111/401 → 忘掉 access_token → 重新取 token →
  /// 重试一次；还是 111 → [BaiduAuthRequired]。errno=31034 / HTTP 429 由
  /// [rateLimiter] 做指数退避 + 抖动 + 半开单探测，不消耗 token 重试预算。
  Future<Map<String, dynamic>> _getWithRetry(String Function(String token) urlOf) async {
    var tokenAttempts = 0;
    for (;;) {
      final token = await tokenProvider();
      Map<String, dynamic> json;
      try {
        json = await rateLimiter.guard(() => httpGetJson(urlOf(token)));
      } on BaiduTokenExpired {
        // 网关 401 不一定是 JSON body（可能是登录跳转 HTML）：BaiduHttp 会抛
        // BaiduTokenExpired，这里必须和 errno=111 一样走「忘 token → 刷新 → 重试」。
        tokenAttempts++;
        if (tokenAttempts >= 2) throw const BaiduAuthRequired();
        await onTokenExpired?.call(token);
        continue;
      }
      if (!_isTokenError(json)) return json;
      tokenAttempts++;
      if (tokenAttempts >= 2) throw const BaiduAuthRequired();
      await onTokenExpired?.call(token);
    }
  }

  /// 列目录：返回该目录下的**全部**文件/子目录条目（不含递归）。
  ///
  /// 单页最多 1000 条，这里用 start 参数翻页拉全；返回不足一页即到尾。
  /// 长篇有声书目录超 1000 集不再被静默截断。
  Future<List<BaiduEntry>> list(String dir) async {
    final entries = <BaiduEntry>[];
    final seenFsIds = <int>{};
    var start = 0;
    for (var page = 0; page < _maxPages; page++) {
      final pageStart = start;
      final json = await _getWithRetry((token) => 'https://pan.baidu.com/rest/2.0/xpan/file'
          '?method=list&access_token=${Uri.encodeQueryComponent(token)}'
          '&dir=${Uri.encodeComponent(dir)}'
          '&limit=$_pageLimit&web=1&start=$pageStart');
      final errno = json['errno'];
      if (errno != 0) throw BaiduApiError(_describe(json));
      final list = json['list'];
      if (list is! List) break;
      final pageEntries = [
        for (final item in list)
          if (item is Map) BaiduEntry.fromMap(Map<String, dynamic>.from(item)),
      ];
      var added = 0;
      for (final entry in pageEntries) {
        if (entry.fsId <= 0) continue;
        // 跨页去重：服务器翻页偶发重复条目不能进播放列表；整页都没新条目说明
        // 服务端无视 start 反复回同一批，按到尾处理。
        if (!seenFsIds.add(entry.fsId)) continue;
        entries.add(entry);
        added++;
      }
      if (page > 0 && added == 0) break;
      if (pageEntries.length < _pageLimit) break;
      start += _pageLimit;
    }
    entries.sort(_byNameNatural);
    return entries;
  }

  /// 取某文件的下载直链（dlink，已附带 access_token）。
  ///
  /// 注意：
  /// 1. 百度网盘开放平台官方取直链接口是 `/rest/2.0/xpan/multimedia?method=filemetas`
  ///    （`fsids=[fsId]&dlink=1`），`dlink` 位于响应的 `list[0].dlink`；
  /// 2. 直接请求 `dlink` 时必须同时带 `access_token` query 参数与
  ///    `User-Agent: pan.baidu.com` 请求头，否则会被拒绝返回 403/31326。
  Future<String> downloadLink(int fsId) async {
    var usedToken = '';
    final json = await _getWithRetry((token) {
      usedToken = token;
      final fsids = Uri.encodeQueryComponent('[$fsId]');
      return 'https://pan.baidu.com/rest/2.0/xpan/multimedia'
          '?method=filemetas&access_token=${Uri.encodeQueryComponent(token)}'
          '&fsids=$fsids&dlink=1';
    });
    final errno = json['errno'];
    if (errno != 0) throw BaiduApiError(_describe(json));
    final list = json['list'];
    Map<String, dynamic>? meta;
    if (list is List) {
      for (final item in list) {
        if (item is! Map) continue;
        final map = Map<String, dynamic>.from(item);
        final itemFsId = map['fs_id'];
        final parsedId = itemFsId is int ? itemFsId : int.tryParse('$itemFsId');
        if (parsedId == fsId) {
          meta = map;
          break;
        }
      }
      if (meta == null && list.length == 1 && list.first is Map) {
        meta = Map<String, dynamic>.from(list.first as Map);
      }
    }
    final dlink = meta?['dlink'];
    if (dlink is! String || dlink.isEmpty) {
      throw BaiduApiError('filemetas 响应缺少 dlink: ${_describe(json)}');
    }
    // 百度官方明确提示 dlink「注意 unicode 解码处理」：部分网关会把 `&` 等
    // 转义成字面 `\u0026`，若不还原，Uri.parse 会把整串 query 当成一个参数，
    // dlink 鉴权必失败（403/400），音频直接播不了。
    return _withAccessToken(_unescapeDlink(dlink), usedToken);
  }

  /// 把 dlink 中残留的字面 `\uXXXX` 转义还原成真实字符（只处理 ASCII 可见字符，
  /// 不动百分号编码，后者由 Uri 负责）。
  static String _unescapeDlink(String raw) {
    if (!raw.contains(r'\u')) return raw;
    return raw.replaceAllMapped(RegExp(r'\\u([0-9a-fA-F]{4})'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      if (code == null || code < 0x20 || code > 0x7e) return m.group(0)!;
      return String.fromCharCode(code);
    });
  }

  static String _withAccessToken(String dlink, String token) {
    if (token.isEmpty) return dlink;
    final uri = Uri.tryParse(dlink);
    if (uri != null && uri.queryParameters.containsKey('access_token')) {
      return dlink;
    }
    final sep = dlink.contains('?') ? '&' : '?';
    return '$dlink${sep}access_token=${Uri.encodeQueryComponent(token)}';
  }

  /// 配额：总容量 / 已用（字节）。
  Future<({int total, int used})> quota() async {
    final json = await _getWithRetry(
        (token) => 'https://pan.baidu.com/api/quota?access_token=${Uri.encodeQueryComponent(token)}');
    final total = json['total'];
    final used = json['used'];
    return (total: total is int ? total : 0, used: used is int ? used : 0);
  }

  static bool _isTokenError(Map<String, dynamic> json) {
    // 110/111 = token 无效/失效；-6 = Invalid Bduss（实测失效 token 的 HTTP 400
    // 返回体）；HTTP 401 在网关层已映射成 BaiduTokenExpired。
    final errno = json['errno'];
    final errorCode = json['error_code'];
    return errno == 111 || errno == 110 || errno == -6 ||
        errorCode == 111 || errorCode == 110 || errorCode == -6;
  }

  static String _describe(Map<String, dynamic> json) => BaiduOAuth.describeError(json);

  static int _byNameNatural(BaiduEntry a, BaiduEntry b) {
    // 文件夹永远排在文件前面；组内按「人读顺序」，第2集排在 第10集/10.mp3 前。
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    return name_sort.compareNames(a.name, b.name);
  }
}

class BaiduEntry {
  const BaiduEntry({
    required this.fsId,
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    this.md5,
  });

  /// 文件/目录唯一 id：下载直链用它请求。
  final int fsId;

  /// 全路径（以 / 开头），如 `/有声书/某书/01.mp3`。
  final String path;

  /// 显示名（server_filename）。
  final String name;
  final bool isDirectory;

  /// 字节数；目录为 0。
  final int size;

  /// 文件 MD5（百度自带，将来做 L4 深度校验可直接用，不用自己算）。
  final String? md5;

  static BaiduEntry fromMap(Map<String, dynamic> m) {
    final fsId = m['fs_id'];
    final path = m['path'];
    return BaiduEntry(
      fsId: fsId is int ? fsId : int.tryParse('$fsId') ?? 0,
      path: path is String ? path : '',
      name: m['server_filename'] is String ? m['server_filename'] as String : '',
      isDirectory: m['isdir'] == 1,
      size: m['size'] is int ? m['size'] as int : 0,
      md5: m['md5'] is String ? m['md5'] as String : null,
    );
  }
}

class BaiduApiError implements Exception {
  BaiduApiError(this.message);
  final String message;
  @override
  String toString() => 'BaiduApiError: $message';
}

class BaiduTokenExpired extends BaiduApiError {
  BaiduTokenExpired(super.message);
}

/// 百度未授权/授权过期（需要重新走授权页）。
/// 放在 API 层定义：111 重试两次仍失败、以及本地无任何凭据，都归到这个出口。
class BaiduAuthRequired implements Exception {
  const BaiduAuthRequired();
  @override
  String toString() => 'BaiduAuthRequired';
}
