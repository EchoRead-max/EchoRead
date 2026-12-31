import 'package:flutter/foundation.dart';
import 'package:echoread/business/utils/log_utils.dart';

/// 百度网盘开放平台 OAuth 2.0 授权与令牌管理。
///
/// 官方文档: https://pan.baidu.com/union/doc （授权端点: /oauth/2.0/*）。
/// 授权码流程（客户端用 oob，不依赖自建公网回调页）:
///   1. 打开 [authorizeUrl]（App 内 WebView），用户登录并同意授权；
///   2. 百度授权完成后展示授权码（或跳转 login_success 携带 code）；
///      App 让用户复制授权码粘贴回来（若 URL 里已带 code 则自动用）；
///   3. 用 code + `redirect_uri=oob` 换 [BaiduTokens]（access/refresh）；
///   4. access_token 过期（30 天）用 refresh_token 续期（refresh_token 10 年）。
///
/// oob 是百度官方支持的免回调页模式；不需要用户提供任何公网域名。
class BaiduOAuth {
  BaiduOAuth._();

  /// 开放平台「创建应用」拿到的 AppKey / SecretKey。
  ///
  /// ⚠️ 禁止把真实凭据写进源码：本仓库是公开仓库，SecretKey 一旦提交就等同
  /// 公开（Flutter 的混淆/加固保护不了客户端常量），可能被冒用身份、烧光配额。
  /// 构建时注入：
  ///   flutter build apk --release \
  ///     --dart-define=BAIDU_APP_KEY=你的AppKey \
  ///     --dart-define=BAIDU_APP_SECRET=你的SecretKey
  /// 或 `--dart-define-from-file=baidu_oauth.json`（已加入 .gitignore）。
  /// 未注入时 [isConfigured] 为 false，网盘入口会明确提示「未配置」，不会拿空
  /// 参数去请求百度。
  static const String appKey = String.fromEnvironment('BAIDU_APP_KEY');
  static const String secretKey = String.fromEnvironment('BAIDU_APP_SECRET');

  /// oob = 百度官方「平台提供默认回调地址」模式：授权页直接展示授权码，
  /// App 侧手动粘贴后换 token。不依赖自建 HTTPS 回调页，也不需要公网域名。
  static const String redirectUri = 'oob';

  /// 百度 oob 模式默认回调页（部分授权流程会 302 到它并带 code）。
  static const String oobCallbackUrl = 'http://openapi.baidu.com/oauth/2.0/login_success';

  /// 占位符/空键时不要发起授权：client_id/secret 是假的，只会得到看不懂的
  /// 百度错误页。网盘入口据此给出明确提示。
  static bool get isConfigured =>
      appKey.isNotEmpty && secretKey.isNotEmpty && !appKey.startsWith('REPLACE_') && !secretKey.startsWith('REPLACE_');

  static bool get usesOob => redirectUri == 'oob';

  /// 请求的权限域：基础信息 + 网盘文件读写。
  static const String scope = 'basic,netdisk';

  static const String _authorizeBase = 'https://openapi.baidu.com/oauth/2.0/authorize';
  static const String _tokenBase = 'https://openapi.baidu.com/oauth/2.0/token';

  /// GET 请求的可注入实现：返回解析后的 JSON body。
  /// 真机由接入层注入 dio/http 实现；单测注入假响应，本文件不直接依赖网络库。
  /// ❗默认实现的消息不带 URL：token 端点的 query 里有 client_secret。
  static Future<Map<String, dynamic>> Function(String url) httpGetJson =
      (url) async => throw UnimplementedError('httpGetJson 需由接入层注入');

  /// 授权页地址。`display=mobile` 让百度出移动端登录页。
  /// [state] 随请求发出、回调时原样带回。校验语义（登录页实现）：
  /// 自动换码必须严格匹配本次请求的 state（缺 state 也不放行，防 CSRF）；
  /// 不匹配的回调直接拒绝。只展示授权码的 oob 页面仍由用户复制后手动粘贴。
  static String authorizeUrl({String? state}) {
    final q = <String, String>{
      'response_type': 'code',
      'client_id': appKey,
      'redirect_uri': redirectUri,
      'scope': scope,
      'display': 'mobile',
      if (state != null && state.isNotEmpty) 'state': state,
    };
    return _authorizeBase + _queryString(q);
  }

  /// 从回调 URL 里取授权码；不是 oob 回调页/没有 code 时返回 null。
  ///
  /// oob 模式下百度可能 302 到 [oobCallbackUrl] 并带 `?code=...`；也可能只展示
  /// 授权码页面（无 code 参数），后者由登录页让用户手动粘贴。
  static String? codeFromCallback(Uri uri) {
    if (usesOob) {
      if (uri.host != 'openapi.baidu.com' || uri.path != '/oauth/2.0/login_success') {
        return null;
      }
    } else {
      final expected = Uri.parse(redirectUri);
      if (uri.scheme != expected.scheme ||
          uri.host != expected.host ||
          (uri.path.isNotEmpty && expected.path.isNotEmpty && uri.path != expected.path)) {
        return null;
      }
    }
    final code = uri.queryParameters['code'];
    if (code != null && code.isNotEmpty) return code;
    // 少数网关把 code 放在 fragment 里（oauth 隐式流常见），一并兼容。
    if (uri.fragment.isNotEmpty) {
      final fragment = Uri.splitQueryString(uri.fragment);
      final fromFragment = fragment['code'];
      if (fromFragment != null && fromFragment.isNotEmpty) return fromFragment;
    }
    return null;
  }

  /// 授权码换令牌（首次授权用）。
  static Future<BaiduTokens> exchangeCode(String code) {
    return _tokenRequest(<String, String>{
      'grant_type': 'authorization_code',
      'code': code,
      'client_id': appKey,
      'client_secret': secretKey,
      'redirect_uri': redirectUri,
    });
  }

  /// 用 refresh_token 续期（access_token 过期时调用）。
  static Future<BaiduTokens> refresh(String refreshToken) {
    return _tokenRequest(<String, String>{
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': appKey,
      'client_secret': secretKey,
    });
  }

  static Future<BaiduTokens> _tokenRequest(Map<String, String> form) async {
    final url = _tokenBase + _queryString(form);
    final Map<String, dynamic> raw;
    try {
      raw = await httpGetJson(url);
    } on BaiduHttpError catch (e) {
      // 网关把非 200 包成 BaiduHttpError（消息已脱敏）。token 端点的错误 body
      // 是 {"error": "invalid_grant", ...}——把它升格成类型化错误，令牌层才能
      // 区分「refresh_token 被吊销」和「网络抖动」。
      final body = e.body;
      final code = body?['error'];
      if (code is String && code.isNotEmpty) {
        final desc = body!['error_description'];
        throw BaiduOAuthError(code, desc is String ? desc : '');
      }
      rethrow;
    }
    final tokens = parseTokens(raw);
    logTokenEvent('token ok: expires_in=${tokens.expiresInSeconds}s '
        'refresh=${tokens.refreshToken != null ? 'rotated' : 'kept'}');
    return tokens;
  }

  static BaiduTokens parseTokens(Map<String, dynamic> json) {
    final err = json['error'];
    if (err is String && err.isNotEmpty) {
      // HTTP 200 但 body 是错误（百度部分错误形态）。
      final desc = json['error_description'];
      throw BaiduOAuthError(err, desc is String ? desc : '');
    }
    final accessToken = json['access_token'];
    final refreshToken = json['refresh_token'];
    if (accessToken is! String || accessToken.isEmpty) {
      throw const FormatException('百度 OAuth 响应缺少 access_token');
    }
    // refresh_token 在续期响应里可能不返回：继续沿用旧的。
    return BaiduTokens(
      accessToken: accessToken,
      refreshToken: refreshToken is String && refreshToken.isNotEmpty ? refreshToken : null,
      expiresInSeconds: json['expires_in'] is int ? json['expires_in'] as int : 30 * 24 * 3600,
      scope: json['scope'] is String ? json['scope'] as String : scope,
    );
  }

  /// 百度 API 出错时 body 是 JSON：`{"errno": xxx, "errmsg": "..."}`
  /// （部分旧 PCS 网关用 `error_code`/`error_msg`）。拼可读消息。
  static String describeError(Map<String, dynamic> json) {
    final errno = json['errno'] ?? json['error_code'];
    final errmsg = json['errmsg'] ?? json['error_msg'];
    final msg = errmsg is String ? errmsg : '';
    return 'errno=$errno $msg'.trim();
  }

  static String _queryString(Map<String, String> params) {
    final encoded = params.entries
        .map((e) => '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
    return '?$encoded';
  }

  @visibleForTesting
  static void injectHttpForTesting(Future<Map<String, dynamic>> Function(String url)? impl) {
    httpGetJson = impl ?? (url) async => throw UnimplementedError('httpGetJson 需由接入层注入');
  }

  static void logTokenEvent(String message) {
    LogUtils.log('BAIDU', message);
  }
}

/// HTTP 层的失败（非 200 / 非 JSON），消息已脱敏（只带状态码+host+path）。
/// [body] 尽力带上解析出的 JSON——OAuth 端点 400 的 body 里是
/// `{"error": "invalid_grant"}`，令牌层要靠它区分「凭据被吊销」和「网络问题」。
class BaiduHttpError implements Exception {
  BaiduHttpError(this.message, {this.body, this.statusCode});

  final String message;
  final Map<String, dynamic>? body;

  /// HTTP 状态码（如 429 限频；网络异常无响应时为 null）。
  final int? statusCode;

  @override
  String toString() => 'BaiduHttpError: $message';
}

/// OAuth 协议层错误（授权码无效/refresh_token 被吊销等）。
class BaiduOAuthError implements Exception {
  BaiduOAuthError(this.code, this.description);

  final String code;
  final String description;

  /// refresh_token 已被服务端吊销（改密/解绑/长期未用）：续期无意义，只能重新授权。
  bool get isRefreshRevoked =>
      code == 'invalid_grant' || code == 'expired_token' || code == 'invalid_refresh_token';

  @override
  String toString() => 'BaiduOAuthError: $code $description';
}

/// 一次授权拿到的令牌集合。
@immutable
class BaiduTokens {
  const BaiduTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresInSeconds,
    required this.scope,
  });

  final String accessToken;

  /// 续期响应可能不返回新的 refresh_token（null=沿用旧的）。
  final String? refreshToken;
  final int expiresInSeconds;
  final String scope;

  /// 从令牌签发时刻起算的过期时间点。
  DateTime expiresAt(DateTime issuedAt) => issuedAt.add(Duration(seconds: expiresInSeconds));

  Map<String, dynamic> toJson() => <String, dynamic>{
        'access_token': accessToken,
        if (refreshToken != null) 'refresh_token': refreshToken,
        'expires_in': expiresInSeconds,
        'scope': scope,
      };

  static BaiduTokens fromJson(Map<String, dynamic> json) => BaiduOAuth.parseTokens(json);
}

