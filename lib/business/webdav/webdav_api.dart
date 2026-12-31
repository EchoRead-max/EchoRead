import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart' as book_files;
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

/// WebDAV 请求失败。文案已经本地化，可以直接展示给用户。
class WebDavException implements Exception {
  final String message;

  /// HTTP 状态码；网络层失败、解析失败时为 null。
  final int? statusCode;

  /// 是否为连接层面的失败（断网、超时、DNS）。调用方据此决定走离线兜底。
  final bool isNetworkError;

  const WebDavException(
    this.message, {
    this.statusCode,
    this.isNetworkError = false,
  });

  @override
  String toString() => message;
}

/// WebDAV 客户端：Basic Auth + PROPFIND(Depth:1) 列目录。
///
/// 全 App 共用一个 HTTP 连接池（[sharedClient]），书架扫描、封面、下载都走它。
/// 每次请求新建连接的话，几百个目录各握一次 TLS 手会明显拖慢首屏。
class WebDavApi {
  static const Duration timeout = Duration(seconds: 20);

  /// 目录（PROPFIND 207）响应的体积上限。异常服务器返回超大/流不完的正文时，
  /// 不能把整份 XML 拉进内存再解析：几百 MB 的响应会直接把 App 撑爆。
  static const int maxListingBytes = 32 * 1024 * 1024;

  /// App 生命周期内复用，不关闭。
  static final http.Client sharedClient = http.Client();

  static const String _propfindBody = '<?xml version="1.0" encoding="utf-8"?>\n'
      '<d:propfind xmlns:d="DAV:">\n'
      '  <d:prop>\n'
      '    <d:displayname/>\n'
      '    <d:resourcetype/>\n'
      '    <d:getcontentlength/>\n'
      '    <d:getlastmodified/>\n'
      '    <d:getetag/>\n'
      '  </d:prop>\n'
      '</d:propfind>\n';

  final WebDavConfig config;

  WebDavApi(this.config);

  /// 播放、封面、下载都要带的认证头。
  Map<String, String> get authHeaders => {
        'Authorization': basicAuthHeader(config.username, config.password),
      };

  static String basicAuthHeader(String username, String password) {
    return 'Basic ${base64Encode(utf8.encode('$username:$password'))}';
  }

  /// djb2 哈希。Dart 的 String.hashCode 每次启动都不同，持久化用的 key 不能用它。
  static String djb2Hex(String s) {
    var hash = 5381;
    for (var i = 0; i < s.length; i++) {
      hash = ((hash << 5) + hash + s.codeUnitAt(i)) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// 探测连接：列一次根目录。成功返回 null，否则返回可直接展示的原因。
  Future<String?> testConnection() async {
    try {
      await listDir('/');
      return null;
    } on WebDavException catch (e) {
      return e.message;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'testConnection failed: $e');
      return 'webdav.err_network'.tr();
    }
  }

  /// 列出目录 [dirPath]（规范路径；根目录传 `/`）下的子项，不含目录自身。
  /// 失败抛 [WebDavException]。
  ///
  /// 云盘网关（CloudDrive2 这类）的挂载会瞬时闪断，表现为偶发 404 或连接重置；
  /// 同一个地址隔一下再试往往就成功了。所以这里自动重试一次，
  /// 只针对这类临时性失败——账号错误、真不存在的路径重试也没用，不耽误报错。
  Future<List<WebDavEntry>> listDir(String dirPath) async {
    try {
      return await _listDirOnce(dirPath);
    } on WebDavException catch (e) {
      if (!_isTransientListError(e)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 800));
      try {
        return await _listDirOnce(dirPath);
      } on WebDavException catch (e2) {
        if (!_isTransientListError(e2)) rethrow;
        // 云盘网关的挂载闪断有时要几秒才恢复：最后一次机会。
        await Future<void>.delayed(const Duration(seconds: 3));
        return _listDirOnce(dirPath);
      }
    }
  }

  bool _isTransientListError(WebDavException e) {
    final code = e.statusCode;
    // 404：网关挂载闪断；5xx / 429 限流 / 408 超时：服务器暂时不行，隔一下再试。
    return e.isNetworkError ||
        code == 404 ||
        code == 408 ||
        code == 429 ||
        (code != null && code >= 500);
  }

  Future<List<WebDavEntry>> _listDirOnce(String dirPath) async {
    final origin = config.uriFor('/');
    var current = config.uriFor(dirPath);
    var response = await _propfind(current);
    // 目录地址带斜杠时部分反向代理才匹配，不带斜杠会 404。
    if (response.statusCode == 404) {
      final slashedUri = config.uriFor(dirPath, trailingSlash: true);
      final slashed = await _propfind(slashedUri);
      if (slashed.statusCode != 404) {
        current = slashedUri;
        response = slashed;
      }
    }
    // http 包只对 GET/HEAD 自动跟随重定向，PROPFIND 自己跟。
    for (var hop = 0; hop < 2 && _isRedirect(response.statusCode); hop++) {
      final location = response.headers['location'];
      if (location == null || location.isEmpty) break;
      final target = config.resolveLocation(location, current);
      ensureSafeRedirect(current, target);
      current = target;
      response = await _propfind(current, authenticated: _sameOrigin(current, origin));
    }
    _ensureOk(response, 'webdav.err_list');
    try {
      return parseMultiStatus(
        utf8.decode(response.bodyBytes, allowMalformed: true),
        requestPath: WebDavHref.normalize(current.path),
        rootPath: WebDavHref.normalize(config.rootPath),
      );
    } on WebDavException {
      rethrow;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'PROPFIND parse failed for $dirPath: $e');
      throw WebDavException('webdav.err_parse'.tr(), statusCode: response.statusCode);
    }
  }

  /// 下载一个小文件到内存（封面等）。超过 [maxBytes] 直接放弃，避免把几十兆的
  /// 扫描图整张读进内存。
  Future<Uint8List?> downloadBytes(String hrefPath, {int maxBytes = 8 * 1024 * 1024}) async {
    final http.StreamedResponse response;
    try {
      response = await getWithRedirects(hrefPath);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'GET $hrefPath failed: $e');
      return null;
    }
    // 这里没有发 Range，正常只能是 200；206 说明服务器或代理返回了部分内容，
    // 没有 Content-Range 可核对时不能把残图当封面。
    if (response.statusCode != 200) {
      LogUtils.loge('WEBDAV', 'GET $hrefPath status=${response.statusCode}');
      closeBody(response);
      return null;
    }
    final declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      closeBody(response);
      return null;
    }
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in response.stream.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > maxBytes) {
          closeBody(response);
          return null;
        }
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'GET $hrefPath body failed: $e');
      return null;
    }
    return builder.takeBytes();
  }

  /// 删除一个小文件（封面同步清理旧格式文件用）。同源才带认证；跨源重定向
  /// 不带密码，HTTPS 绝不降到 HTTP。200/201/204/404 都算目标状态达成。
  Future<bool> deleteFile(String hrefPath) async {
    final origin = config.uriFor('/');
    var current = config.uriFor(hrefPath);
    try {
      ensureCleartextAllowed(current);
      for (var hop = 0; hop <= 2; hop++) {
        final request = http.Request('DELETE', current)
          ..followRedirects = false
          ..headers.addAll(_sameOrigin(current, origin) ? authHeaders : const <String, String>{});
        final response = await sharedClient.send(request).timeout(timeout);
        WebDavNetwork.noteServerReachable();
        if (_isRedirect(response.statusCode)) {
          final location = response.headers['location'];
          closeBody(response);
          if (location == null || location.isEmpty) return false;
          final target = config.resolveLocation(location, current);
          ensureSafeRedirect(current, target);
          current = target;
          continue;
        }
        final ok = response.statusCode == 200 ||
            response.statusCode == 201 ||
            response.statusCode == 204 ||
            response.statusCode == 404;
        closeBody(response);
        return ok;
      }
    } catch (e) {
      if (e is! WebDavException) WebDavNetwork.noteServerUnreachable();
      LogUtils.loge('WEBDAV', 'DELETE $hrefPath failed: $e');
    }
    return false;
  }

  /// 上传一个小文件（封面同步用）。同源才带认证；跨源重定向不带密码，
  /// HTTPS 绝不降到 HTTP。只认 2xx 为成功。
  Future<bool> putBytes(String hrefPath, List<int> bytes, {String contentType = 'application/octet-stream'}) async {
    final origin = config.uriFor('/');
    var current = config.uriFor(hrefPath);
    try {
      ensureCleartextAllowed(current);
      for (var hop = 0; hop <= 2; hop++) {
        final request = http.Request('PUT', current)
          ..followRedirects = false
          ..headers.addAll(_sameOrigin(current, origin) ? authHeaders : const <String, String>{})
          ..headers['Content-Type'] = contentType
          ..bodyBytes = bytes;
        final response = await sharedClient.send(request).timeout(timeout);
        WebDavNetwork.noteServerReachable();
        if (_isRedirect(response.statusCode)) {
          final location = response.headers['location'];
          closeBody(response);
          if (location == null || location.isEmpty) return false;
          final target = config.resolveLocation(location, current);
          ensureSafeRedirect(current, target);
          current = target;
          continue;
        }
        final ok = response.statusCode == 200 || response.statusCode == 201 || response.statusCode == 204;
        closeBody(response);
        return ok;
      }
    } catch (e) {
      if (e is! WebDavException) WebDavNetwork.noteServerUnreachable();
      LogUtils.loge('WEBDAV', 'PUT $hrefPath failed: $e');
    }
    return false;
  }

  /// 配置的书库隔离键：服务器、根路径、账号任一不同都算不同的「书库」。
  /// 目录缓存、播放进度等只认路径的数据都用它当命名空间。
  static String scopeKeyOf(WebDavConfig config) => djb2Hex(
      '${config.scheme}|${config.host}|${config.port}|${config.rootPath}|${config.username}');

  String get scopeKey => scopeKeyOf(config);

  /// 发 GET，自己跟随重定向（最多 3 跳）。
  ///
  /// 跳到别的主机时不再带密码。否则服务器上的一个跳转、或者被改了配置的反向代理，
  /// 就能把 WebDAV 的账号密码原样送到第三方手里。
  Future<http.StreamedResponse> getWithRedirects(
    String hrefPath, {
    String? range,
    String? ifRange,
    Map<String, String>? extraHeaders,
  }) async {
    final origin = config.uriFor('/');
    var uri = config.uriFor(hrefPath);
    ensureCleartextAllowed(uri);
    try {
      for (var hop = 0; ; hop++) {
        final isSameOrigin = _sameOrigin(uri, origin);
        final request = http.Request('GET', uri)
          ..followRedirects = false
          ..headers.addAll(isSameOrigin ? authHeaders : const <String, String>{});
        if (range != null && range.isNotEmpty) request.headers['Range'] = range;
        if (ifRange != null && ifRange.isNotEmpty) request.headers['If-Range'] = ifRange;
        // BUG-08：额外请求头只在同源请求中发送。跳转到别的主机（CDN/代理）时
        // 剥掉——免得自定义令牌/签名头被泄露给重定向目标。
        if (isSameOrigin && extraHeaders != null) {
          for (final header in extraHeaders.entries) {
            final name = header.key.toLowerCase();
            // 认证/Host/Range 只能由本方法决定：额外头不允许把它们改掉。
            if (name == 'authorization' || name == 'host' || name == 'range' || name == 'if-range' || name == 'content-length') continue;
            request.headers[header.key] = header.value;
          }
        }
        final response = await sharedClient.send(request).timeout(timeout);
        WebDavNetwork.noteServerReachable();
        if (hop >= 3 || !_isRedirect(response.statusCode)) return response;
        final location = response.headers['location'];
        if (location == null || location.isEmpty) return response;
        closeBody(response);
        final target = config.resolveLocation(location, uri);
        ensureSafeRedirect(uri, target);
        uri = target;
      }
    } on WebDavException {
      // 协议/重定向策略拒绝：服务器本身是通的，不能标记成不可达。
      rethrow;
    } on TimeoutException {
      WebDavNetwork.noteServerUnreachable();
      rethrow;
    } catch (e) {
      WebDavNetwork.noteServerUnreachable();
      rethrow;
    }
  }

  /// 不读正文了：把连接放回连接池，免得它一直占着等数据。
  static void closeBody(http.StreamedResponse response) {
    try {
      unawaited(response.stream.listen((_) {}, cancelOnError: true).cancel());
    } on StateError {
      // 单订阅流已经被消费完（音频窗口正常读完）：没有残余正文要丢弃，不是错误。
      // 这里再 listen 必然抛 "Stream has already been listened to"，不能记成错误日志。
    } catch (e) {
      LogUtils.loge('WEBDAV', 'close response body failed: $e');
    }
  }

  // ------------------------------------------------------------------ 内部

  static bool _isRedirect(int status) =>
      status == 301 || status == 302 || status == 307 || status == 308;

  /// 跟随重定向前做安全检查：只允许 http/https，且 HTTPS 绝不降级到 HTTP。
  ///
  /// 服务器配置、反向代理、或者被篡改的响应都可能把一次 HTTPS 请求重定向到
  /// 明文 HTTP；那样认证头和音频内容都会裸奔，必须直接拒绝。
  static void ensureSafeRedirect(Uri from, Uri to) {
    final scheme = to.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw WebDavException('webdav.err_redirect'.tr());
    }
    if (from.scheme.toLowerCase() == 'https' && scheme != 'https') {
      throw WebDavException('webdav.err_redirect_insecure'.tr());
    }
    // 重定向目标自带 user:pass@ 时不能带过去，也不该接受这种地址。
    if (to.userInfo.isNotEmpty) {
      throw WebDavException('webdav.err_redirect'.tr());
    }
    // 明文 HTTP 只允许本机 / 局域网：公网跳转到 HTTP 与 HTTPS 降级一样拒绝。
    ensureCleartextAllowed(to);
  }

  /// 明文 HTTP 只允许本机 / 局域网主机（见 [WebDavCleartext]）。
  static void ensureCleartextAllowed(Uri uri) {
    if (!WebDavCleartext.allows(uri.scheme, uri.host)) {
      throw WebDavException('webdav.err_insecure_http'.tr());
    }
  }

  static bool _sameOrigin(Uri a, Uri b) => a.scheme == b.scheme && a.host == b.host && a.port == b.port;

  Future<http.Response> _propfind(Uri uri, {bool authenticated = true}) async {
    ensureCleartextAllowed(uri);
    final request = http.Request('PROPFIND', uri)
      ..headers.addAll(authenticated ? authHeaders : const <String, String>{})
      ..headers['Depth'] = '1'
      ..headers['Content-Type'] = 'application/xml; charset=utf-8'
      ..followRedirects = false;
    request.bodyBytes = utf8.encode(_propfindBody);
    try {
      final streamed = await sharedClient.send(request).timeout(timeout);
      WebDavNetwork.noteServerReachable();
      return await _readListingResponse(streamed);
    } on TimeoutException {
      WebDavNetwork.noteServerUnreachable();
      throw WebDavException('webdav.err_timeout'.tr(), isNetworkError: true);
    } on WebDavException {
      rethrow;
    } catch (e) {
      WebDavNetwork.noteServerUnreachable();
      LogUtils.loge('WEBDAV', 'PROPFIND $uri failed: $e');
      throw WebDavException('webdav.err_network'.tr(), isNetworkError: true);
    }
  }

  /// 带上限地读完目录响应；超限或断流都不当成一份可用清单。
  Future<http.Response> _readListingResponse(http.StreamedResponse streamed) async {
    final declared = streamed.contentLength;
    if (declared != null && declared > maxListingBytes) {
      closeBody(streamed);
      throw WebDavException('webdav.err_list'.tr());
    }
    final builder = BytesBuilder(copy: false);
    try {
      await for (final chunk in streamed.stream.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > maxListingBytes) {
          closeBody(streamed);
          throw WebDavException('webdav.err_list'.tr());
        }
      }
    } on WebDavException {
      rethrow;
    } catch (e) {
      closeBody(streamed);
      LogUtils.loge('WEBDAV', 'PROPFIND body failed: $e');
      throw WebDavException('webdav.err_network'.tr(), isNetworkError: true);
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      headers: streamed.headers,
      request: streamed.request,
      isRedirect: streamed.isRedirect,
      persistentConnection: streamed.persistentConnection,
      reasonPhrase: streamed.reasonPhrase,
    );
  }

  static void _ensureOk(http.Response response, String messageKey) {
    final status = response.statusCode;
    if (status == 207 || status == 200) return;
    if (status == 401) {
      throw WebDavException('webdav.err_auth'.tr(), statusCode: status);
    }
    if (status == 403) {
      throw WebDavException('webdav.err_forbidden'.tr(), statusCode: status);
    }
    if (status == 404) {
      throw WebDavException('webdav.err_not_found'.tr(), statusCode: status);
    }
    if (status == 405) {
      throw WebDavException('webdav.err_method'.tr(), statusCode: status);
    }
    throw WebDavException(messageKey.tr(namedArgs: {'code': '$status'}), statusCode: status);
  }

  /// 解析 207 Multi-Status，返回目录下的子项（已排除目录自身，按自然序排列）。
  ///
  /// [requestPath] 是请求地址的规范路径，用来认出「目录自身」那一行。个别反向代理
  /// 会增删路径前缀，这里拿目录自身那行的 href 和请求路径对一下，把子项路径换算回
  /// 请求时用的那套地址，后续拼 URL 才对得上。
  static List<WebDavEntry> parseMultiStatus(String body, {required String requestPath, String? rootPath}) {
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(body);
    } catch (e) {
      throw WebDavException('webdav.err_parse'.tr());
    }
    final responses = doc.descendants
        .whereType<XmlElement>()
        .where((node) => node.name.local == 'response')
        .toList();
    if (responses.isEmpty) return const [];

    final selfPath = WebDavHref.normalize(requestPath);
    final firstNode = responses.first;
    final firstPath = _hrefOf(firstNode);
    var stripPrefix = '';
    var addPrefix = '';
    // 只有首行是目录、且其余条目都挂在它下面时，它才是「目录自身」。否则遇到
    // 「三国/三国」这类同名嵌套目录会把子目录误认成自己。
    if (firstPath != null && firstPath != selfPath && _isCollection(firstNode)) {
      final firstBase = firstPath == '/' ? '/' : '$firstPath/';
      final isParentOfRest = responses.skip(1).every((node) {
        final path = _hrefOf(node);
        return path != null && path.startsWith(firstBase);
      });
      if (isParentOfRest) {
        if (firstPath.length > selfPath.length && firstPath.endsWith(selfPath)) {
          // 服务器返回的路径多带一段前缀：去掉它。
          stripPrefix = firstPath.substring(0, firstPath.length - selfPath.length);
        } else if (selfPath.length > firstPath.length && selfPath.endsWith(firstPath)) {
          // 反向代理转发时剥掉了前缀：补回来。
          addPrefix = selfPath.substring(0, selfPath.length - firstPath.length);
        }
      }
    }

    final entries = <WebDavEntry>[];
    for (final node in responses) {
      // 207 允许每个资源返回各自的 status，且属性按 propstat 分组返回状态。
      // 只收成功的资源、只读成功 propstat 里的属性：404 的条目、失败属性不能
      // 混进目录列表，否则播放/缓存会在某一集突然失败。
      final propSources = _propSources(node);
      if (propSources == null) continue;
      var path = _hrefOf(node);
      if (path == null) continue;
      if (stripPrefix.isNotEmpty && path.startsWith(stripPrefix)) {
        path = WebDavHref.normalize(path.substring(stripPrefix.length));
      } else if (addPrefix.isNotEmpty) {
        path = WebDavHref.normalize('$addPrefix$path');
      }
      if (path == selfPath || path == '/') continue; // 目录自身
      // 统一约定：hrefPath 相对配置的根路径。网关（CloudDrive2 这类）在 href 里
      // 回带根路径前缀（根路径是 /dav 时，子项 href 是 /dav/书名），不剥掉的话
      // 下一次请求 uriFor 又拼一次前缀，变成 /dav/dav/书名——每个子目录全部 404。
      // 本来就不带前缀的服务器（href 天然相对根路径）不命中这里，原样通过。
      if (rootPath != null && rootPath != '/' && path.startsWith('$rootPath/')) {
        path = WebDavHref.normalize(path.substring(rootPath.length));
      }
      final lengthText = _propText(propSources, 'getcontentlength')?.trim();
      final etagText = _propText(propSources, 'getetag')?.trim();
      final modifiedText = _propText(propSources, 'getlastmodified')?.trim();
      entries.add(WebDavEntry(
        hrefPath: path,
        name: WebDavHref.nameOf(path),
        isCollection: propSources.any((source) =>
            source.descendants.any((d) => d is XmlElement && d.name.local == 'collection')),
        contentLength: lengthText == null ? null : int.tryParse(lengthText),
        etag: etagText ?? '',
        lastModified: modifiedText ?? '',
      ));
    }
    entries.sort(compareEntries);
    return entries;
  }

  /// 找出这个 response 里「可信」的属性节点。
  ///
  /// 没有 propstat 时用 response 自身；有 propstat 时只保留状态为 2xx 的那些。
  /// 全部失败（如该资源 404）返回 null，调用方据此跳过条目。
  static List<XmlElement>? _propSources(XmlElement response) {
    final status = _directText(response, 'status');
    if (status != null && !_isSuccessStatus(status)) return null;
    final propstats = response.children
        .whereType<XmlElement>()
        .where((node) => node.name.local == 'propstat')
        .toList();
    if (propstats.isEmpty) return <XmlElement>[response];
    final ok = <XmlElement>[
      for (final propstat in propstats)
        if (_isSuccessStatus(_directText(propstat, 'status') ?? '')) propstat,
    ];
    return ok.isEmpty ? null : ok;
  }

  static bool _isSuccessStatus(String status) {
    final match = RegExp(r'\b(\d{3})\b').firstMatch(status);
    if (match == null) return false;
    final code = int.tryParse(match.group(1)!);
    return code != null && code >= 200 && code < 300;
  }

  static String? _directText(XmlElement parent, String local) {
    for (final child in parent.children.whereType<XmlElement>()) {
      if (child.name.local == local) return child.innerText.trim();
    }
    return null;
  }

  static String? _propText(List<XmlElement> sources, String local) {
    for (final source in sources) {
      final element = _descendant(source, local);
      if (element != null) return element.innerText.trim();
    }
    return null;
  }

  static String? _hrefOf(XmlElement response) {
    final href = _descendant(response, 'href')?.innerText.trim() ?? '';
    return href.isEmpty ? null : WebDavHref.normalize(href);
  }

  static bool _isCollection(XmlElement response) {
    final sources = _propSources(response);
    if (sources == null) return false;
    return sources.any((source) =>
        source.descendants.any((node) => node is XmlElement && node.name.local == 'collection'));
  }

  static XmlElement? _descendant(XmlElement parent, String local) {
    for (final node in parent.descendants) {
      if (node is XmlElement && node.name.local == local) return node;
    }
    return null;
  }

  /// 目录在前；同类按人读的顺序（第2回排在第10回前面，第十一回排在第二十回前面）。
  static int compareEntries(WebDavEntry a, WebDavEntry b) => book_files.compareEntries(a, b);

  static int compareNatural(String a, String b) => compareNames(a, b);
}

/// 会话级目录内容缓存。
///
/// 书架扫描、详情页、文件夹视图、封面加载经常要同一个目录的内容，每次都发
/// PROPFIND 的话，经 CloudDrive2 这类网盘代理一次要一两秒。只在本次运行期内有效，
/// 换服务器或下拉刷新时清掉。
class WebDavDirCache {
  WebDavDirCache._();

  static const int _maxEntries = 300;

  /// 缓存容量（测试用）。
  @visibleForTesting
  static int get maxEntries => _maxEntries;

  /// 键带服务器隔离前缀（[WebDavApi.scopeKey]）：两台服务器都有 /Books 时，
  /// 谁的目录也不会喂给谁。
  static final Map<String, List<WebDavEntry>> _entries = {};
  static final Map<String, Future<List<WebDavEntry>>> _inflight = {};
  static final Map<String, DateTime> _cachedAt = {};

  /// 目录缓存有效期：太久不刷新会让用户一直看到旧书单（服务器新增/删除的集
  /// 看不到）；过期后下次访问自动重新 PROPFIND。
  @visibleForTesting
  static Duration ttl = const Duration(minutes: 10);

  /// 每个路径的代次 + 全局清空代次：force 刷新/失效/清空之后，旧请求晚到的
  /// 响应不能把新结果覆盖掉。
  static final Map<String, int> _generations = {};
  static int _epoch = 0;

  static String _keyOf(WebDavApi api, String path) => '${api.scopeKey}|${WebDavHref.normalize(path)}';

  static List<WebDavEntry>? get(WebDavApi api, String path) {
    final key = _keyOf(api, path);
    final cached = _entries[key];
    if (cached == null) return null;
    final cachedAt = _cachedAt[key];
    if (cachedAt == null || DateTime.now().difference(cachedAt) >= ttl) {
      _entries.remove(key);
      _cachedAt.remove(key);
      return null;
    }
    // 访问即续期（LRU）：书架一轮扫描会灌进来几百本，按插入序驱逐的话，
    // 正在听/常听的书会被挤出去，每次换书都得冷启动重新 PROPFIND。
    _entries.remove(key);
    _entries[key] = cached;
    return cached;
  }

  static void put(WebDavApi api, String path, List<WebDavEntry> entries) {
    final key = _keyOf(api, path);
    _entries.remove(key);
    _entries[key] = entries;
    _cachedAt[key] = DateTime.now();
    while (_entries.length > _maxEntries) {
      final evicted = _entries.keys.first;
      _entries.remove(evicted);
      _generations.remove(evicted);
      _cachedAt.remove(evicted);
    }
  }

  /// 取目录内容，没有缓存才发请求。[force] 为 true 时忽略并清掉旧缓存。
  ///
  /// force 不能复用 force 之前挂上去的在途请求：那份请求可能拿的是刷新前的
  /// 目录，直接复用等于「强制刷新还是旧数据」。旧请求晚到时也不写回缓存。
  static Future<List<WebDavEntry>> list(WebDavApi api, String path, {bool force = false}) async {
    final key = _keyOf(api, path);
    if (force) {
      _generations[key] = (_generations[key] ?? 0) + 1;
      _entries.remove(key);
      _inflight.remove(key);
    }
    final cached = get(api, path);
    if (cached != null) return cached;
    // 书架扫描、详情页、封面加载常常同时要同一个目录：合并成一个请求。
    final pending = _inflight[key];
    if (pending != null) return pending;

    final generation = _generations[key] ?? 0;
    final epoch = _epoch;
    // 闭包里要跟自己比身份（收尾只撤自己挂的那一个），先落一个引用再赋值。
    Future<List<WebDavEntry>>? self;
    final future = () async {
      try {
        final entries = await api.listDir(path);
        // 期间被 force/invalidate/clear 过：这份旧结果只能返回给旧调用方，
        // 绝不能写回缓存。
        if (epoch == _epoch && generation == (_generations[key] ?? 0)) {
          put(api, path, entries);
        }
        return entries;
      } finally {
        // 只撤自己挂上去的那一个：期间如果缓存被整个清过、又有新请求进来，
        // 不能把别人的在途请求顺手删掉。
        if (identical(_inflight[key], self)) _inflight.remove(key);
      }
    }();
    self = future;
    _inflight[key] = future;
    return future;
  }

  static void invalidate(WebDavApi api, String path) {
    final key = _keyOf(api, path);
    _generations[key] = (_generations[key] ?? 0) + 1;
    _entries.remove(key);
    _inflight.remove(key);
    _cachedAt.remove(key);
  }

  static void clear() {
    _epoch++;
    _entries.clear();
    _inflight.clear();
    _generations.clear();
    _cachedAt.clear();
  }
}
