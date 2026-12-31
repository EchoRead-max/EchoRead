import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/log_utils.dart';

/// 百度 HTTP 真实现：main() 启动时调 [init] 注入到 OAuth/API 两层。
///
/// 隐私红线：异常消息**不得包含完整 URL**——令牌交换/带 access_token 的请求
/// 一旦异常被日志落盘，secret 就跟着进日志了。这里只报状态码+路径，不报 query。
class BaiduHttp {
  BaiduHttp._();

  static bool _inited = false;

  static void init() {
    if (_inited) return;
    _inited = true;
    BaiduOAuth.httpGetJson = _getJson;
    BaiduPanApi.httpGetJson = _getJson;
    // xpan 报 errno=111 时由 API 层回调：丢掉本地缓存的 access_token，
    // 下一次 tokenProvider() 走 refresh 拿新的（重试契约的刷新侧）。
    BaiduPanApi.onTokenExpired = BaiduStore.forgetAccessToken;
  }

  /// 百度下载链路的硬性要求：每一跳（含 302 重定向到 CDN 节点）都必须带这个 UA，
  /// 否则直接 403/31326。
  static const String userAgent = 'pan.baidu.com';

  /// 百度网盘 API / CDN 节点同时校验来源页：缺 Referer 时部分账号/节点会
  /// 直接拒绝媒体请求，表现为文件列表可见但点播 403。
  static const String referer = 'https://pan.baidu.com/';

  /// 最大重定向跳数。
  static const int _maxRedirects = 5;

  /// 重定向时不得跨主机带走的敏感 query（dlink 的 access_token、token 端点的
  /// client_secret / refresh_token 等）。
  static const Set<String> sensitiveQueryKeys = <String>{
    'access_token',
    'refresh_token',
    'client_secret',
    'client_id',
    'code',
  };

  /// 跨主机（或跨端口）跳转时剥离敏感 query；同主机跳转保留原样。
  /// dlink 跳到 CDN 后由 CDN 自己的签名参数鉴权，不需要再带 access_token。
  static Uri safeRedirect(Uri current, Uri next) {
    if (current.host == next.host && current.port == next.port) return next;
    final clean = Map<String, String>.from(next.queryParameters)
      ..removeWhere((key, _) => sensitiveQueryKeys.contains(key));
    return next.replace(queryParameters: clean.isEmpty ? <String, String>{} : clean);
  }

  /// 手动跟随重定向的 GET 请求：
  /// dart:io 的 `HttpClient` 自动跟随 302 时会把自定义 `User-Agent` 重置回
  /// `Dart/<ver> (dart:io)`，导致百度 CDN 节点拒绝请求（403/31326）。
  /// 这里显式关闭 `followRedirects`，每一跳都重新带上 `User-Agent: pan.baidu.com`、
  /// `Accept-Encoding: identity` 与 `Range`。
  static Future<http.StreamedResponse> sendWithRedirects(
    http.Client client,
    Uri initialUri, {
    String? range,
    Duration timeout = const Duration(seconds: 30),
    // 多跳各等 30s 叠加起来最坏会卡 3 分钟以上；给「响应头阶段」加一个
    // 总耗时上限（默认 45s），不影响后续音频正文流按自己的活性超时读取。
    Duration totalTimeout = const Duration(seconds: 45),
  }) async {
    var currentUri = initialUri;
    final stopwatch = Stopwatch()..start();
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final remaining = totalTimeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('dlink 重定向响应头总耗时超限');
      }
      final hopTimeout = remaining < timeout ? remaining : timeout;
      final request = http.Request('GET', currentUri)..followRedirects = false;
      request.headers['User-Agent'] = userAgent;
      request.headers['Referer'] = referer;
      // 音频不能被代理 gzip：Content-Length/Content-Range 必须和字节数一致。
      request.headers['Accept-Encoding'] = 'identity';
      if (range != null) request.headers['Range'] = range;
      final response = await client.send(request).timeout(hopTimeout);
      final status = response.statusCode;
      if (status != 301 && status != 302 && status != 303 && status != 307 && status != 308) {
        return response;
      }
      final location = response.headers['location'];
      await response.stream.drain<void>().catchError((_) {});
      if (location == null || location.trim().isEmpty) {
        throw BaiduApiError('dlink 重定向($status)缺少 Location');
      }
      if (hop == _maxRedirects) {
        throw BaiduApiError('dlink 重定向次数过多');
      }
      final nextUri = currentUri.resolve(location.trim());
      if (nextUri.scheme != 'http' && nextUri.scheme != 'https') {
        throw BaiduApiError('dlink 重定向协议不受支持: ${nextUri.scheme}');
      }
      // 不允许 https → http 降级（音频字节会被中间人看到），也不接受带账号
      // 信息的跳转（会把 Basic 凭据发给第三方主机）。
      if (currentUri.scheme == 'https' && nextUri.scheme != 'https') {
        throw BaiduApiError('dlink 重定向禁止降级到 ${nextUri.scheme}');
      }
      if (nextUri.userInfo.isNotEmpty) {
        throw BaiduApiError('dlink 重定向目标带账号信息');
      }
      currentUri = safeRedirect(currentUri, nextUri);
    }
    throw BaiduApiError('dlink 重定向次数过多');
  }

  /// 手动跟随重定向的 API GET：默认的 `http.get` 会自动跳到任意主机，把 query
  /// 里的 access_token 一起带过去。这里每一跳都校验协议（不允许 https→http
  /// 降级）与账号信息，跨主机跳转剥离敏感 query；异常消息只带 host+path，
  /// 绝不带 query。响应头阶段同样有总耗时上限，避免多跳慢响应叠加卡住登录/列表。
  static Future<http.Response> _getFollowingRedirects(
    Uri initialUri, {
    Duration timeout = const Duration(seconds: 20),
    Duration totalTimeout = const Duration(seconds: 45),
  }) async {
    final client = http.Client();
    final stopwatch = Stopwatch()..start();
    try {
      var current = initialUri;
      for (var hop = 0; hop <= _maxRedirects; hop++) {
        final remaining = totalTimeout - stopwatch.elapsed;
        if (remaining <= Duration.zero) {
          throw TimeoutException('API 重定向响应头总耗时超限');
        }
        final hopTimeout = remaining < timeout ? remaining : timeout;
        final request = http.Request('GET', current)
          ..followRedirects = false
          ..headers['User-Agent'] = userAgent
          ..headers['Referer'] = referer;
        final streamed = await client.send(request).timeout(hopTimeout);
        final status = streamed.statusCode;
        if (status != 301 && status != 302 && status != 303 && status != 307 && status != 308) {
          // 必须 await 读完响应体再走 finally 的 client.close()，否则连接会被提前关掉。
          return await http.Response.fromStream(streamed);
        }
        final location = streamed.headers['location'];
        await streamed.stream.drain<void>().catchError((_) {});
        if (location == null || location.trim().isEmpty) {
          throw BaiduHttpError('HTTP $status, 重定向缺少 Location (${current.host}${current.path})');
        }
        final next = current.resolve(location.trim());
        if (next.scheme != 'http' && next.scheme != 'https') {
          throw BaiduHttpError('重定向协议不受支持 (${current.host}${current.path})');
        }
        if (current.scheme == 'https' && next.scheme != 'https') {
          throw BaiduHttpError('重定向禁止降级 (${current.host}${current.path})');
        }
        if (next.userInfo.isNotEmpty) {
          throw BaiduHttpError('重定向目标带账号信息 (${current.host}${current.path})');
        }
        current = safeRedirect(current, next);
      }
      throw BaiduHttpError('重定向次数过多 (${initialUri.host}${initialUri.path})');
    } finally {
      client.close();
    }
  }

  static Future<Map<String, dynamic>> _getJson(String url) async {
    final uri = Uri.parse(url);
    try {
      final response = await _getFollowingRedirects(uri);
      // 网关错误页未必是 UTF-8：宽松解码，别让 FormatException 把状态码盖掉。
      final body = utf8.decode(response.bodyBytes, allowMalformed: true);
      Map<String, dynamic>? json;
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          json = decoded;
        }
      } on FormatException {
        // 非 JSON（HTML 登录跳转/网关错误页）：按可读错误抛，不把 body 全文带出来。
        json = null;
      }
      if (response.statusCode != 200) {
        // 401 统一视为 token 失效（即便 body 是 HTML 登录跳转）：交给 API 层
        // 忘 token → 刷新 → 重试，而不是当成不可重试的 HTTP 错误。
        if (response.statusCode == 401) {
          throw BaiduTokenExpired('HTTP 401 ${uri.host}${uri.path}');
        }
        if (json == null) {
          throw BaiduHttpError(
            'HTTP ${response.statusCode}, 非 JSON 响应 (${uri.host}${uri.path})',
            statusCode: response.statusCode,
          );
        }
        // 消息只带 host+path 与 errno/errmsg，绝不带 query（query 里有 token/secret）。
        final described = json.containsKey('errno') ? BaiduOAuth.describeError(json) : '';
        // 百度 xpan API 失效 token 常返回 HTTP 400 + errno=111/110/-6（Invalid Bduss），
        // 而不是 401；必须映射成 BaiduTokenExpired 才能走「忘 token→刷新→重试」契约，
        // 否则 access_token 一过期所有播放/列目录都永久失败。token 端点走的是
        // {"error": "invalid_grant"}（不带 errno），不受影响，仍由 OAuth 层升格处理。
        final errno = json['errno'] ?? json['error_code'];
        if (errno == 111 || errno == 110 || errno == -6) {
          throw BaiduTokenExpired('HTTP ${response.statusCode} ${uri.host}${uri.path} $described');
        }
        throw BaiduHttpError(
          'HTTP ${response.statusCode} ${uri.host}${uri.path} $described',
          body: json,
          statusCode: response.statusCode,
        );
      }
      if (json == null) {
        throw BaiduHttpError('HTTP 200, 非 JSON 响应 (${uri.host}${uri.path})', statusCode: 200);
      }
      return json;
    } catch (e) {
      if (e is BaiduHttpError || e is BaiduTokenExpired) rethrow;
      // 网络异常（超时/断网）：同样只报 host+path，不报完整 URL。
      // 不打印异常对象：http.ClientException.toString() 可能带完整 URI
      // （含 access_token / client_secret 的 query）。
      LogUtils.loge('BAIDU', 'GET ${uri.host}${uri.path} failed: ${e.runtimeType}');
      throw BaiduHttpError('GET ${uri.host}${uri.path} failed');
    }
  }
}
