import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 百度网盘开放平台接入的纯逻辑层回归：授权地址、令牌解析、目录解析（含分页）、
/// 下载直链、token 失效重试契约、音频过滤。全部注入假 HTTP，不真发网络。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  tearDown(() {
    BaiduOAuth.injectHttpForTesting(null);
    BaiduPanApi.httpGetJson = (url) async => throw UnimplementedError();
    BaiduPanApi.onTokenExpired = null;
  });

  group('BaiduOAuth', () {
    test('授权地址：包含 code 类型/AppKey/回调/权限域/移动端展示', () {
      final url = Uri.parse(BaiduOAuth.authorizeUrl());
      expect(url.host, 'openapi.baidu.com');
      expect(url.path, '/oauth/2.0/authorize');
      expect(url.queryParameters['response_type'], 'code');
      expect(url.queryParameters['client_id'], BaiduOAuth.appKey);
      expect(url.queryParameters['redirect_uri'], 'oob');
      expect(url.queryParameters['redirect_uri'], BaiduOAuth.redirectUri);
      expect(url.queryParameters['scope'], contains('netdisk'));
      expect(url.queryParameters['display'], 'mobile');
      expect(url.queryParameters.containsKey('state'), isFalse, reason: '不带 state 不硬造');
    });

    test('授权地址带 state：透传到 query（CSRF 防护）', () {
      final url = Uri.parse(BaiduOAuth.authorizeUrl(state: 's-abc-123'));
      expect(url.queryParameters['state'], 's-abc-123');
    });

    test('回调解析：oob 默认回调页能取 code；外域/无 code 返回 null', () {
      final cb = Uri.parse('${BaiduOAuth.oobCallbackUrl}?code=abc123&state=1');
      expect(BaiduOAuth.codeFromCallback(cb), 'abc123');
      expect(
        BaiduOAuth.codeFromCallback(Uri.parse('https://openapi.baidu.com/oauth/2.0/login_success?code=abc123')),
        'abc123',
        reason: '部分网关会走 https',
      );
      expect(BaiduOAuth.codeFromCallback(Uri.parse('https://evil.example.com/?code=x')), isNull);
      expect(BaiduOAuth.codeFromCallback(Uri.parse(BaiduOAuth.oobCallbackUrl)), isNull);
      expect(
        BaiduOAuth.codeFromCallback(
          Uri.parse('${BaiduOAuth.oobCallbackUrl}#code=frag123'),
        ),
        'frag123',
        reason: 'fragment 里的 code 也要兼容',
      );
      expect(
        BaiduOAuth.codeFromCallback(Uri.parse('https://openapi.baidu.com/oauth/2.0/other?code=x')),
        isNull,
      );
    });

    test('授权码换令牌：请求参数齐全，解析 access/refresh/expires', () async {
      Map<String, String>? sentQuery;
      BaiduOAuth.injectHttpForTesting((url) async {
        sentQuery = Uri.parse(url).queryParameters;
        return <String, dynamic>{
          'access_token': 'at.123',
          'refresh_token': 'rt.456',
          'expires_in': 2592000,
          'scope': 'basic netdisk',
        };
      });
      final tokens = await BaiduOAuth.exchangeCode('mycode');
      expect(sentQuery?['grant_type'], 'authorization_code');
      expect(sentQuery?['code'], 'mycode');
      expect(sentQuery?['client_id'], BaiduOAuth.appKey);
      expect(sentQuery?['client_secret'], BaiduOAuth.secretKey);
      expect(sentQuery?['redirect_uri'], 'oob');
      expect(tokens.accessToken, 'at.123');
      expect(tokens.refreshToken, 'rt.456');
      expect(tokens.expiresInSeconds, 2592000);
    });

    test('续期：grant_type=refresh_token；不返回新 refresh 时沿用旧值', () async {
      BaiduOAuth.injectHttpForTesting((url) async {
        final q = Uri.parse(url).queryParameters;
        if (q['grant_type'] != 'refresh_token') {
          throw StateError('续期必须用 refresh_token grant');
        }
        expect(q['refresh_token'], 'rt.old');
        return <String, dynamic>{'access_token': 'at.new', 'expires_in': 100};
      });
      final tokens = await BaiduOAuth.refresh('rt.old');
      expect(tokens.accessToken, 'at.new');
      expect(tokens.refreshToken, isNull, reason: '续期响应没带 refresh_token → 沿用旧的');
      expect(tokens.toJson()['access_token'], 'at.new');
    });

    test('响应缺 access_token：抛 FormatException（不静默）', () async {
      BaiduOAuth.injectHttpForTesting((url) async => <String, dynamic>{'errno': 400});
      expect(() => BaiduOAuth.parseTokens(<String, dynamic>{}), throwsFormatException);
    });

    test('HTTP 400 + invalid_grant body：升格为 BaiduOAuthError(isRefreshRevoked)', () async {
      BaiduOAuth.injectHttpForTesting((url) async => throw BaiduHttpError(
            'HTTP 400 openapi.baidu.com/oauth/2.0/token',
            body: <String, dynamic>{'error': 'invalid_grant', 'error_description': 'refresh token expired'},
          ));
      await expectLater(
        BaiduOAuth.refresh('rt.revoked'),
        throwsA(isA<BaiduOAuthError>().having((e) => e.isRefreshRevoked, 'isRefreshRevoked', isTrue)),
      );
    });

    test('HTTP 200 但 body 是错误：parseTokens 抛 BaiduOAuthError', () {
      expect(
        () => BaiduOAuth.parseTokens(<String, dynamic>{'error': 'invalid_request'}),
        throwsA(isA<BaiduOAuthError>()),
      );
    });
  });

  group('BaiduPanApi', () {
    test('列目录：请求带 method=list/dir/令牌；解析 isdir/size/fs_id', () async {
      String? requested;
      BaiduPanApi.httpGetJson = (url) async {
        requested = url;
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {
              'fs_id': 111,
              'path': '/有声书/书一',
              'server_filename': '书一',
              'isdir': 1,
              'size': 0,
            },
            {
              'fs_id': 222,
              'path': '/有声书/书一/01.mp3',
              'server_filename': '01.mp3',
              'isdir': 0,
              'size': 12345,
              'md5': 'abc',
            },
          ],
        };
      };
      final api = BaiduPanApi(tokenProvider: () async => 'token.1');
      final entries = await api.list('/有声书/书一');

      expect(requested, contains('method=list'));
      expect(requested, contains(Uri.encodeComponent('/有声书/书一')));
      expect(requested, contains('access_token=token.1'));
      expect(entries, hasLength(2));
      expect(entries.first.isDirectory, isTrue);
      expect(entries.last.fsId, 222);
      expect(entries.last.size, 12345);
      expect(entries.last.md5, 'abc');
    });

    test('列目录排序：文件夹在前，文件按自然顺序（2 在 10 前）', () async {
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
            'errno': 0,
            'list': [
              {
                'fs_id': 3,
                'path': '/book/10.mp3',
                'server_filename': '10.mp3',
                'isdir': 0,
                'size': 1,
              },
              {
                'fs_id': 1,
                'path': '/book/2.mp3',
                'server_filename': '2.mp3',
                'isdir': 0,
                'size': 1,
              },
              {
                'fs_id': 2,
                'path': '/book/1.mp3',
                'server_filename': '1.mp3',
                'isdir': 0,
                'size': 1,
              },
              {
                'fs_id': 4,
                'path': '/book/子目录',
                'server_filename': '子目录',
                'isdir': 1,
                'size': 0,
              },
            ],
          };
      final api = BaiduPanApi(tokenProvider: () async => 'token.1');
      final entries = await api.list('/book');
      expect(entries.map((e) => e.name).toList(), ['子目录', '1.mp3', '2.mp3', '10.mp3']);
    });

    test('分页拉全：>1000 条不再被静默截断', () async {
      final starts = <int>[];
      BaiduPanApi.httpGetJson = (url) async {
        final start = int.parse(Uri.parse(url).queryParameters['start'] ?? '0');
        starts.add(start);
        if (start == 0) {
          return <String, dynamic>{
            'errno': 0,
            'list': [
              for (var i = 0; i < 1000; i++)
                {'fs_id': i + 1, 'path': '/book/${i.toString().padLeft(4, '0')}.mp3', 'server_filename': '${i.toString().padLeft(4, '0')}.mp3', 'isdir': 0, 'size': 1},
            ],
          };
        }
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 1001, 'path': '/book/1000.mp3', 'server_filename': '1000.mp3', 'isdir': 0, 'size': 1},
            {'fs_id': 1002, 'path': '/book/1001.mp3', 'server_filename': '1001.mp3', 'isdir': 0, 'size': 1},
          ],
        };
      };
      final api = BaiduPanApi(tokenProvider: () async => 't');
      final entries = await api.list('/book');
      expect(starts, [0, 1000], reason: '第一页 1000 条 → 翻第二页');
      expect(entries, hasLength(1002), reason: '>1000 的目录要拉全');
    });

    test('服务器无视 start 回同一页：按到尾处理，不死循环', () async {
      var calls = 0;
      BaiduPanApi.httpGetJson = (url) async {
        calls++;
        return <String, dynamic>{
          'errno': 0,
          'list': [
            for (var i = 0; i < 1000; i++)
              {'fs_id': i + 1, 'path': '/book/${i.toString().padLeft(4, '0')}.mp3', 'server_filename': '${i.toString().padLeft(4, '0')}.mp3', 'isdir': 0, 'size': 1},
          ],
        };
      };
      final api = BaiduPanApi(tokenProvider: () async => 't');
      final entries = await api.list('/book');
      expect(calls, 2, reason: '第二页同首页 → 判定到尾');
      expect(entries, hasLength(1000));
    });

    test('token 失效(errno=111)：刷新后重试一次成功，onTokenExpired 被调', () async {
      var expiredCalls = 0;
      BaiduPanApi.onTokenExpired = ([String? _]) async => expiredCalls++;
      BaiduPanApi.httpGetJson = (url) async {
        if (Uri.parse(url).queryParameters['access_token'] == 'stale') {
          return <String, dynamic>{'errno': 111};
        }
        return <String, dynamic>{'errno': 0, 'list': <dynamic>[]};
      };
      final tokens = ['stale', 'fresh'];
      final api = BaiduPanApi(tokenProvider: () async => tokens.removeAt(0));
      final entries = await api.list('/');
      expect(entries, isEmpty);
      expect(expiredCalls, 1, reason: '先忘掉失效的 access_token');
    });

    test('token 失效两连：重试一次仍 111 → BaiduAuthRequired（走重新授权）', () async {
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{'errno': 111};
      final api = BaiduPanApi(tokenProvider: () async => 'stale');
      expect(() => api.list('/'), throwsA(isA<BaiduAuthRequired>()));
    });

    test('HTTP 401 抛 BaiduTokenExpired：也要忘 token 后重试一次', () async {
      var expiredCalls = 0;
      BaiduPanApi.onTokenExpired = ([String? _]) async => expiredCalls++;
      var calls = 0;
      BaiduPanApi.httpGetJson = (url) async {
        calls++;
        if (calls == 1) throw BaiduTokenExpired('HTTP 401 openapi.baidu.com');
        return <String, dynamic>{'errno': 0, 'list': <dynamic>[]};
      };
      final tokens = ['stale', 'fresh'];
      final api = BaiduPanApi(tokenProvider: () async => tokens.removeAt(0));
      final entries = await api.list('/');
      expect(entries, isEmpty);
      expect(calls, 2, reason: '401 应触发重试');
      expect(expiredCalls, 1, reason: '401 与 errno=111 同义');
    });

    test('业务错误(errno!=0)：抛 BaiduApiError 带可读信息', () async {
      // -19 是非 token 类业务错误（如文件不存在）；-6 已按失效 token 处理。
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{'errno': -19, 'errmsg': '文件不存在'};
      final api = BaiduPanApi(tokenProvider: () async => 't');
      try {
        await api.list('/');
        fail('应当抛错');
      } on BaiduApiError catch (e) {
        expect(e.message, contains('-19'));
      }
    });

    test('token 失效(errno=-6 Invalid Bduss)：同样忘 token 后刷新重试', () async {
      var expiredCalls = 0;
      BaiduPanApi.onTokenExpired = ([String? _]) async => expiredCalls++;
      BaiduPanApi.httpGetJson = (url) async {
        if (Uri.parse(url).queryParameters['access_token'] == 'stale') {
          return <String, dynamic>{'errno': -6, 'errmsg': 'Invalid Bduss'};
        }
        return <String, dynamic>{'errno': 0, 'list': <dynamic>[]};
      };
      final tokens = ['stale', 'fresh'];
      final api = BaiduPanApi(tokenProvider: () async => tokens.removeAt(0));
      final entries = await api.list('/');
      expect(entries, isEmpty);
      expect(expiredCalls, 1, reason: '-6 是失效 token，必须走刷新契约');
    });

    test('下载直链：xpan/multimedia?method=filemetas&fsids=[id]&dlink=1，附带 access_token；111 同样重试', () async {
      BaiduPanApi.httpGetJson = (url) async {
        final uri = Uri.parse(url);
        if (uri.queryParameters['access_token'] == 'stale') return <String, dynamic>{'errno': 111};
        expect(uri.path, '/rest/2.0/xpan/multimedia');
        expect(uri.queryParameters['method'], 'filemetas');
        expect(uri.queryParameters['fsids'], '[222]');
        expect(uri.queryParameters['dlink'], '1');
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 222, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1'},
          ],
        };
      };
      final tokens = ['stale', 'fresh'];
      final api = BaiduPanApi(tokenProvider: () async => tokens.removeAt(0));
      final dlink = await api.downloadLink(222);
      final parsed = Uri.parse(dlink);
      expect(parsed.host, 'd.pcs.baidu.com');
      expect(parsed.queryParameters['sig'], '1');
      expect(parsed.queryParameters['access_token'], 'fresh',
          reason: 'filemetas 返回的 dlink 需附带本次有效的 access_token');
    });

    test('下载直链：dlink 已含 access_token 时不重复拼接', () async {
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
            'errno': 0,
            'list': [
              {'fs_id': 222, 'dlink': 'https://d.pcs.baidu.com/file/xyz?access_token=existing&sig=1'},
            ],
          };
      final api = BaiduPanApi(tokenProvider: () async => 'fresh');
      final dlink = await api.downloadLink(222);
      expect(Uri.parse(dlink).queryParametersAll['access_token'], ['existing']);
    });

    test('下载直链：旧网关 error_code=110 也触发忘 token 后重试', () async {
      var expiredCalls = 0;
      BaiduPanApi.onTokenExpired = ([String? _]) async => expiredCalls++;
      var calls = 0;
      BaiduPanApi.httpGetJson = (url) async {
        calls++;
        if (calls == 1) return <String, dynamic>{'error_code': 110, 'error_msg': 'Access token invalid'};
        return <String, dynamic>{
          'errno': 0,
          'list': [
            {'fs_id': 222, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1'},
          ],
        };
      };
      final tokens = ['stale', 'fresh'];
      final api = BaiduPanApi(tokenProvider: () async => tokens.removeAt(0));
      final dlink = await api.downloadLink(222);
      expect(dlink, contains('access_token=fresh'));
      expect(expiredCalls, 1);
    });

    test('下载直链：dlink 字面 \\u0026 转义还原后再拼 access_token', () async {
      // 百度官方提示 dlink「注意 unicode 解码处理」：部分网关把 & 转义成字面 \u0026，
      // 不还原会让 Uri.parse 把整串 query 当成一个参数，鉴权必失败。
      BaiduPanApi.httpGetJson = (url) async => <String, dynamic>{
            'errno': 0,
            'list': [
              {'fs_id': 222, 'dlink': 'https://d.pcs.baidu.com/file/xyz?sig=1\\u0026scope=netdisk'},
            ],
          };
      final api = BaiduPanApi(tokenProvider: () async => 'fresh');
      final dlink = await api.downloadLink(222);
      final parsed = Uri.parse(dlink);
      expect(parsed.queryParameters['sig'], '1');
      expect(parsed.queryParameters['scope'], 'netdisk');
      expect(parsed.queryParameters['access_token'], 'fresh');
    });
  });
}
