import 'dart:async';
import 'dart:convert';

import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/secure_store.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:flutter/foundation.dart';

/// 百度网盘令牌的持久化与会话状态。
///
/// access_token 与 refresh_token 都进安全存储（iOS Keychain / Android
/// Keystore；SP 明文会随未加密备份带走）。SP 只存时间戳。
/// 令牌为空 = 未授权过，网盘入口需要先走授权页。
class BaiduStore {
  BaiduStore._();

  static const String _keyRefresh = SecureStore.baiduRefreshToken;
  static const String _keyAccess = SecureStore.baiduAccessToken;
  static const String _keyIssuedAt = 'baidu_issued_at_ms';
  static const String _keyExpiresIn = 'baidu_expires_in_s';

  static bool _loaded = false;
  static BaiduTokens? _tokens;
  static String? _refreshOnly;
  static DateTime? _issuedAt;

  /// 单飞刷新：过期瞬间多个并发调用者（连播预解析/列表/直链）共享同一次
  /// refresh 请求，既省请求也避免「换账号授权后旧请求晚到盖回旧凭据」。
  static Future<String?>? _refreshFlight;

  /// 授权代数：clear()（退出登录）/ 登录页换账号时 +1。在途续期回来发现代数变了
  /// 就作废，否则用户刚点「退出登录」又被续期结果写回令牌、变回已登录。
  static int _authEpoch = 0;

  /// 令牌落盘/清除的串行链（FIFO，尾节点永不出错）。
  static Future<void> _authWrites = Future<void>.value();

  /// 把一段令牌写入排进串行链。[saveTokens] 要跨多个 await 写钥匙串与偏好，
  /// 期间用户点「退出登录」的话，[clear] 删完后它剩下的写盘会把令牌原样写回
  /// 钥匙串——界面已登出、重启却又是已登录。两段临界区排队执行就不会交错；
  /// 排队顺序与 [_authEpoch] 的检查顺序一致，最终状态总是最后一次操作的结果。
  static Future<T> _serialized<T>(Future<T> Function() body) {
    final release = Completer<void>();
    final previous = _authWrites;
    _authWrites = release.future;
    return previous.then((_) => body()).whenComplete(() => release.complete());
  }

  /// 最近一次流播是否明确遇到 [BaiduAuthRequired]（授权被吊销/刷新失败）。
  /// 播放侧据此识别「重试不会变好」，不再只依赖原生 PlayerException.message
  /// 里是否恰好包含自定义异常类名（iOS/Android/just_audio 版本间格式不保证）。
  static bool _authRequiredPending = false;

  static void noteAuthRequired() => _authRequiredPending = true;

  static bool consumeAuthRequired() {
    if (!_authRequiredPending) return false;
    _authRequiredPending = false;
    return true;
  }

  /// 旧版本把 access_token 明文放在 SharedPreferences：升级后搬到安全存储
  /// 并删掉明文。必须在任何 BaiduStore 读取前调用（main() 里 SecureStore.init 之后）。
  static Future<void> migrateLegacyAccessToken() async {
    try {
      final legacy = SPUtils.prefs?.getString(_keyAccess);
      if (legacy == null || legacy.isEmpty) return;
      if (SecureStore.read(_keyAccess) == null) {
        final stored = await SecureStore.write(_keyAccess, legacy);
        if (!stored) {
          // 写安全存储失败时绝不能删明文：否则唯一一份令牌丢失，用户被迫重授权。
          LogUtils.loge('BAIDU', 'legacy access token migration write failed, keep plaintext for retry');
          return;
        }
      }
      await SPUtils.prefs?.remove(_keyAccess);
    } catch (e) {
      LogUtils.loge('BAIDU', 'legacy access token migration failed: ${e.runtimeType}');
    }
  }

  /// 是否已完成过授权（有 refresh_token 即视为已授权）。
  static bool get isAuthorized => loadTokens()?.refreshToken != null || _refreshOnly != null || SecureStore.read(_keyRefresh) != null;

  /// 卸载重装后的残留令牌处理。
  ///
  /// iOS 的 Keychain 不随 App 删除而清空（Apple 的既定行为），于是「删掉 App
  /// 再装回来」仍会被当成已授权。这里用「本地偏好是否为空」判断是不是全新安装：
  /// 全新安装（SP 一个键都没有）却还留着令牌 → 视为上一份安装的残留，清掉；
  /// 升级安装（SP 里有配置/进度等）→ 不动，老用户保持登录。
  /// 必须在 main() 里、任何 SP 写入与令牌迁移之前调用。
  static Future<void> clearStaleTokensOnFreshInstall() async {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    if (prefs.getKeys().isNotEmpty) return;
    if (SecureStore.read(_keyAccess) == null && SecureStore.read(_keyRefresh) == null) return;
    LogUtils.log('BAIDU', 'fresh install with stale keychain tokens, clearing');
    await clear();
  }

  /// 会话内令牌（可能为 null：未授权/仅剩 refresh_token 需要续期）。
  static BaiduTokens? loadTokens() {
    if (!_loaded) {
      final access = SecureStore.read(_keyAccess);
      final refresh = SecureStore.read(_keyRefresh);
      final issued = SPUtils.prefs?.getInt(_keyIssuedAt) ?? 0;
      final expiresIn = SPUtils.prefs?.getInt(_keyExpiresIn) ?? 0;
      if (access != null && access.isNotEmpty) {
        _tokens = BaiduTokens(
          accessToken: access,
          refreshToken: refresh,
          expiresInSeconds: expiresIn,
          scope: BaiduOAuth.scope,
        );
        _issuedAt = issued > 0 ? DateTime.fromMillisecondsSinceEpoch(issued) : null;
      } else if (refresh != null && refresh.isNotEmpty) {
        // 只有 refresh（access 过期后被清）：留空，等续期。
        _tokens = null;
        _refreshOnly = refresh;
      }
      _loaded = true;
    }
    return _tokens;
  }

  /// 续期用的 refresh_token（会话令牌里的优先，其次安全存储里的）。
  static Future<String?> refreshToken() async {
    final t = loadTokens();
    if (t?.refreshToken != null) return t!.refreshToken;
    if (_refreshOnly != null) return _refreshOnly;
    return SecureStore.read(_keyRefresh);
  }

  /// 保存一次授权/续期拿到的令牌。refresh 为 null 表示沿用旧的。
  ///
  /// [newSession]：登录页完成授权后传 true——这是一次新会话，作废还在路上的旧账号
  /// 续期（否则弱网下晚到的续期结果会把刚登录的新令牌盖回旧账号）。
  ///
  /// 返回 false 表示新的 refresh_token 没能写进安全存储（内存会话仍已更新，
  /// 本次运行可用，但重启后无法续期）：登录等需要「重启后仍在」的场景应据此报错。
  static Future<bool> saveTokens(
    BaiduTokens tokens, {
    required DateTime issuedAt,
    bool newSession = false,
  }) {
    if (newSession) _authEpoch++;
    return _serialized(() async {
      _tokens = tokens;
      _issuedAt = issuedAt;
      _authRequiredPending = false;
      // 续期响应可以不带新 refresh_token：这时旧的引用必须留着，不能清空
      // （否则内存里只剩安全存储兜底，isAuthorized/续期都要多读一次）。
      if (tokens.refreshToken != null) _refreshOnly = null;
      _loaded = true;
      var refreshPersisted = true;
      final refresh = tokens.refreshToken;
      if (refresh != null) {
        // refresh_token 是长期凭据：必须进安全存储。
        refreshPersisted = await SecureStore.write(_keyRefresh, refresh);
        if (!refreshPersisted) {
          LogUtils.loge('BAIDU', 'refresh_token 写安全存储失败');
        }
      }
      await SecureStore.write(_keyAccess, tokens.accessToken);
      // 旧版本明文 access_token 的清掉（迁移失败/升级残留都不能继续留）。
      await SPUtils.prefs?.remove(_keyAccess);
      await SPUtils.prefs?.setInt(_keyIssuedAt, issuedAt.millisecondsSinceEpoch);
      await SPUtils.prefs?.setInt(_keyExpiresIn, tokens.expiresInSeconds);
      return refreshPersisted;
    });
  }

  /// 服务端拒绝了 access_token（errno=111/401）时调用：丢掉它，保留
  /// refresh_token，让下一次 [validAccessToken] 走续期（重试契约的刷新侧）。
  ///
  /// 放进 [_serialized] 串行链，并核对当前 access_token 是否仍是 [rejectedToken]：
  /// 并发请求 A/B 同拿旧 token X，A 先刷出新 token Y 落盘后，B 的「忘 token」晚到
  /// 若不看是谁失效就会把 Y 删掉（连环刷新甚至误伤刚登录的新会话）。
  static Future<void> forgetAccessToken([String? rejectedToken]) {
    return _serialized(() async {
      final current = loadTokens()?.accessToken ?? SecureStore.read(_keyAccess);
      if (rejectedToken != null && current != rejectedToken) return;
      if (current == null) return;
      _tokens = null;
      _issuedAt = null;
      _refreshOnly = SecureStore.read(_keyRefresh);
      await SecureStore.delete(_keyAccess);
      await SPUtils.prefs?.remove(_keyIssuedAt);
    });
  }

  /// access_token 是否已过期（按签发时间 + expires_in 判断，留 60s 余量）。
  static bool accessTokenExpired() {
    final t = loadTokens();
    if (t == null) return true;
    if (_issuedAt == null) return true;
    return DateTime.now().isAfter(
      t.expiresAt(_issuedAt!).subtract(const Duration(seconds: 60)),
    );
  }

  /// 取可用令牌：未过期直接给；过期且有 refresh_token → 自动续期并保存。
  /// 返回 null = 没有任何凭据或 refresh_token 已被服务端吊销（上层走重新授权）。
  /// 网络类失败**向上抛**（BaiduHttpError/超时）：那不是「要重新授权」，
  /// 调用方应当作可重试错误提示，别把用户骗去重走授权页。
  static Future<String?> validAccessToken() async {
    if (!accessTokenExpired()) return loadTokens()!.accessToken;
    final running = _refreshFlight;
    if (running != null) return running;
    final flight = _refresh();
    _refreshFlight = flight;
    try {
      return await flight;
    } finally {
      _refreshFlight = null;
    }
  }

  static Future<String?> _refresh() async {
    final epoch = _authEpoch;
    final refresh = await refreshToken();
    if (refresh == null) return null;
    try {
      final fresh = await BaiduOAuth.refresh(refresh);
      if (epoch != _authEpoch) {
        // 续期期间用户退出登录/重新授权：这次结果属于旧会话，丢弃。
        LogUtils.log('BAIDU', 'refresh dropped: auth changed in flight');
        // 重新授权已经写入还没过期的新令牌：直接给调用方新会话的，别让它白失败一趟。
        if (!accessTokenExpired()) return loadTokens()!.accessToken;
        return null;
      }
      await saveTokens(fresh, issuedAt: DateTime.now());
      return fresh.accessToken;
    } on BaiduOAuthError catch (e) {
      if (e.isRefreshRevoked) {
        // 代数变了说明用户已经自己退出了：不要再清一次（可能清掉新会话）。
        if (epoch != _authEpoch) return null;
        // refresh_token 被吊销（改密/解绑）：清干净，明确走重新授权。
        LogUtils.loge('BAIDU', 'refresh token 已失效, 需重新授权: ${e.code}');
        await clear();
        return null;
      }
      rethrow;
    }
  }

  /// 解除授权（清令牌；网盘书签/进度另由调用方决定是否清）。
  ///
  /// 代数同步 +1（立刻作废在途续期）；内存与钥匙串的清理排进串行链，
  /// 一定排在更早开始的 saveTokens 之后——否则它写剩的令牌会在删除后又落回来。
  static Future<void> clear() {
    _authEpoch++;
    return _serialized(() async {
      _authRequiredPending = false;
      _tokens = null;
      _refreshOnly = null;
      _issuedAt = null;
      _loaded = true;
      // 钥匙串偶发写/删失败时重试一次：SecureStore.delete 会清内存缓存，若持久层没删成，
      // 下次冷启 SecureStore.init 预载又会把旧令牌「复活」。
      if (!await SecureStore.delete(_keyRefresh)) {
        await SecureStore.delete(_keyRefresh);
      }
      if (!await SecureStore.delete(_keyAccess)) {
        await SecureStore.delete(_keyAccess);
      }
      await SPUtils.prefs?.remove(_keyAccess);
      await SPUtils.prefs?.remove(_keyIssuedAt);
      await SPUtils.prefs?.remove(_keyExpiresIn);
    });
  }

  /// 测试注入：读当前令牌 JSON（调试/诊断用）。
  static String tokensJson() {
    final t = loadTokens();
    return t == null ? '{}' : jsonEncode(t.toJson());
  }

  /// 单测复位静态会话（不动 SecureStore/SP 持久层——它们由各自的 mock 管）。
  @visibleForTesting
  static void resetForTesting() {
    _authEpoch++;
    _loaded = false;
    _tokens = null;
    _refreshOnly = null;
    _issuedAt = null;
    _refreshFlight = null;
    // 「需要重新授权」的挂起标记也要复位：用例中途断言失败时它会漏给同文件后面
    // 的用例，consumeAuthRequired() 莫名返回 true。
    _authRequiredPending = false;
  }
}
