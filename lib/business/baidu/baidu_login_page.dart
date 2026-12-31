import 'dart:async';
import 'dart:math' show Random;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:echoread/business/baidu/baidu_oauth.dart';
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';

/// 百度网盘 OAuth 授权页（oob 模式）。
///
/// 不依赖自建回调域名：用户在百度官方页面完成授权后，页面会展示授权码；
/// 用户复制后点底部「粘贴授权码」换 token。若百度把 code 通过
/// `login_success?code=...` 带回，则自动完成，无需手动粘贴。
class BaiduLoginPage extends StatefulWidget {
  const BaiduLoginPage({super.key});

  /// 把 WebView 主框架错误映射成安全的 i18n key：只认错误码特征，
  /// 不回显原始 description（可能含完整 authorize URL 与 state）。
  static ({String key, bool offline}) mapLoadError(String raw) {
    final lower = raw.toLowerCase();
    final offline = lower.contains('internet_disconnected') ||
        lower.contains('connection_') ||
        lower.contains('name_not_resolved') ||
        lower.contains('address_unreachable') ||
        lower.contains('network_') ||
        lower.contains('proxy_') ||
        lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('host_lookup') ||
        lower.contains('dns');
    return offline
        ? (key: 'webdav.baidu_auth_load_offline', offline: true)
        : (key: 'webdav.baidu_auth_load_fail', offline: false);
  }

  /// 从用户粘贴的任意文本里归一出纯授权码：
  /// 1. `code=...` 形式（整段 URL 或查询片段）；
  /// 2. 本身就是纯 code（字母/数字/下划线/连字符）；
  /// 3. 「您的授权码：xxxxxx」这类整句复制：取最长的连续 token。
  static String normalizeCode(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return '';
    if (text.contains('code=')) {
      final uri = Uri.tryParse(text);
      final fromUri = uri?.queryParameters['code'];
      if (fromUri != null && fromUri.isNotEmpty) return fromUri;
      final match = RegExp(r'code=([^&\s#]+)').firstMatch(text);
      if (match != null) return match.group(1)!;
    }
    if (RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(text)) return text;
    final tokens = RegExp(r'[A-Za-z0-9_-]{16,}').allMatches(text).toList();
    if (tokens.isNotEmpty) {
      // 取最长的一段；长度相同时取最后一段（百度页面末尾才是授权码本体）。
      // 直接线性扫描：List.sort 不保证稳定，同长候选排完谁落在最后不可靠。
      var best = tokens.first;
      for (final match in tokens.skip(1)) {
        if (match.group(0)!.length >= best.group(0)!.length) best = match;
      }
      return best.group(0)!;
    }
    return text.replaceAll(RegExp(r'\s+'), '');
  }

  @override
  State<BaiduLoginPage> createState() => _BaiduLoginPageState();
}

class _BaiduLoginPageState extends State<BaiduLoginPage> {
  late final WebViewController _controller;
  bool _exchanging = false;
  int _progress = 0;

  /// 存的是 i18n key（不回显 WebView 原始错误描述，避免 URL / client_id /
  /// state 随错误文案外泄或露出 net::ERR_* 英文）。
  String? _errorKey;
  bool _errorOffline = false;

  /// 粘贴授权码的输入框。由 State 持有并在 dispose 释放：弹层退场动画还在
  /// 用这个 controller，showDialog 一返回就 dispose 会报「used after dispose」。
  final TextEditingController _codeController = TextEditingController();

  /// 防 CSRF：随授权请求发出；若回调 URL 带回 state 则校验。
  /// 重试时换新值，避免沿用上一轮授权请求的 state。
  String _state = _newState();

  static String _newState() {
    final rand = Random.secure();
    return List<String>.generate(32, (_) => rand.nextInt(16).toRadixString(16)).join();
  }

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          if (mounted && _errorKey != null) {
            setState(() {
              _errorKey = null;
              _errorOffline = false;
            });
          }
        },
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onWebResourceError: (error) {
          if (!mounted || error.isForMainFrame == false) return;
          final mapped = BaiduLoginPage.mapLoadError(error.description);
          setState(() {
            _errorKey = mapped.key;
            _errorOffline = mapped.offline;
            _progress = 0;
          });
        },
        onNavigationRequest: (request) => _onNavigation(request),
      ));
    // 授权地址由本进程拼出来；tryParse 兜底，绝不让异常 URL 把页面炸掉。
    _loadAuthorizeUrl();
  }

  void _loadAuthorizeUrl() {
    final authUri = Uri.tryParse(BaiduOAuth.authorizeUrl(state: _state));
    if (authUri != null) {
      _controller.loadRequest(authUri);
    } else {
      _showError('webdav.baidu_auth_load_fail');
    }
  }

  @override
  void dispose() {
    // 授权码是一次性短期凭据，别留在 controller 里直到 State 销毁。
    _codeController.clear();
    _codeController.dispose();
    super.dispose();
  }

  void _showError(String key, {bool offline = false}) {
    if (!mounted) return;
    setState(() {
      _errorKey = key;
      _errorOffline = offline;
      _progress = 0;
    });
  }

  NavigationDecision _onNavigation(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.navigate;
    if (uri.host != 'openapi.baidu.com' || uri.path != '/oauth/2.0/login_success') {
      return NavigationDecision.navigate;
    }

    // 授权失败：百度回跳带 error=...（用户拒绝/账号问题）。只落错误码，不落 query。
    // 留在授权页给出可重试提示，不直接踢回上一页（误点取消时尤其需要）。
    final error = uri.queryParameters['error'];
    if (error != null && error.isNotEmpty) {
      LogUtils.logw('BAIDU', 'authorize error: $error');
      _showError('webdav.baidu_auth_fail');
      return NavigationDecision.prevent;
    }
    final state = uri.queryParameters['state'];
    // 部分 oob 流程会 302 到 login_success?code=...：自动完成换取必须严格匹配
    // 本次授权请求的 state（缺 state 也不放行自动换码，防 CSRF）。只展示授权码
    // 的 oob 页面仍走下面让用户复制后手动粘贴的路径。
    final code = BaiduOAuth.codeFromCallback(uri);
    if (code != null) {
      if (state == null || state.isEmpty || state != _state) {
        LogUtils.logw('BAIDU', 'authorize callback state missing or mismatch, drop auto exchange');
        _showError('webdav.baidu_auth_fail');
        return NavigationDecision.prevent;
      }
      unawaited(_exchange(code));
      return NavigationDecision.prevent;
    }
    if (state != null && state.isNotEmpty && state != _state) {
      LogUtils.logw('BAIDU', 'authorize state mismatch, drop callback');
      _showError('webdav.baidu_auth_fail');
      return NavigationDecision.prevent;
    }
    // 只展示授权码的 oob 页面：让它正常加载，用户复制后点底部按钮粘贴。
    return NavigationDecision.navigate;
  }

  Future<void> _promptForCode() async {
    if (_exchanging) return;
    _codeController.clear();
    final code = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text('webdav.baidu_code_title'.tr()),
          content: TextField(
            controller: _codeController,
            autofocus: true,
            maxLines: 2,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(hintText: 'webdav.baidu_code_hint'.tr()),
            onSubmitted: (value) => Navigator.of(dialogContext).pop(value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text('webdav.cancel'.tr()),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(_codeController.text),
              child: Text('webdav.baidu_code_confirm'.tr()),
            ),
          ],
        );
      },
    );
    // 用户可能直接复制整段回调 URL / `code=...` / 带中文说明的整句话 / 带换行的 code。
    final cleaned = BaiduLoginPage.normalizeCode(code ?? '');
    if (cleaned.isEmpty || !mounted) return;
    await _exchange(cleaned);
  }

  Future<void> _exchange(String code) async {
    if (_exchanging) return;
    // state 一次性使用：一旦开始换码就立即作废，旧回调 URL 被重放（前进/后退、
    // WebView 重载、同链接再次触发）时不再匹配，防止授权码/回调被重放。
    // 手动粘贴授权码的路径不依赖 state，照常可用；需要重新走回调时点「重新授权」
    // 会生成新 state。
    _state = _newState();
    if (mounted) setState(() => _exchanging = true);
    try {
      final tokens = await BaiduOAuth.exchangeCode(code);
      // 新会话：作废还在路上的旧账号续期，免得弱网下晚到的续期结果把刚登录的
      // 新令牌盖回旧账号。
      final persisted = await BaiduStore.saveTokens(
        tokens,
        issuedAt: DateTime.now(),
        newSession: true,
      );
      if (!persisted) {
        // refresh_token 没写进钥匙串：重启后会变「未授权」，不能报授权成功。
        throw StateError('baidu refresh token persist failed');
      }
      LogUtils.log('BAIDU', '授权成功');
      // 若之前是授权过期导致播放停下，重新授权成功后就地续播，
      // 不必让用户再手动点一次播放。
      BaiduPlayback.onReauthorized();
      if (mounted) {
        ToastUtils.showSuccess(context, 'webdav.baidu_auth_ok'.tr());
        _finish(true);
      }
    } catch (e) {
      // 不打印异常对象：token 端点异常可能带 code/secret。
      LogUtils.loge('BAIDU', 'exchange failed: ${e.runtimeType}');
      if (mounted) {
        // 授权码错误/过期时留在页面让用户重新复制，不直接踢回书架。
        ToastUtils.showError(context, 'webdav.baidu_code_retry'.tr());
        setState(() => _exchanging = false);
      }
    }
  }

  void _finish(bool ok) {
    if (!mounted) return;
    Navigator.of(context).pop(ok);
  }

  void _reloadAuth() {
    // 新一次授权请求换新 state，避免沿用旧值。
    _state = _newState();
    setState(() {
      _errorKey = null;
      _errorOffline = false;
      _progress = 0;
    });
    _loadAuthorizeUrl();
  }

  Widget _buildLoadError(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _errorOffline ? Icons.wifi_off_rounded : Icons.error_outline_rounded,
              size: 40,
              color: AppUi.textSecondary(context),
            ),
            const SizedBox(height: 12),
            Text(
              'webdav.baidu_auth_title'.tr(),
              textAlign: TextAlign.center,
              style: AppUi.rowTitleStyle(context),
            ),
            const SizedBox(height: 6),
            Text(
              (_errorKey ?? 'webdav.baidu_auth_load_fail').tr(),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, height: 1.4, color: AppUi.textSecondary(context)),
            ),
            const SizedBox(height: 16),
            OutlinedButton(
              style: AppUi.secondaryButton(context),
              onPressed: _reloadAuth,
              child: Text('webdav.retry'.tr()),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasError = _errorKey != null;
    return PopScope(
      // 换 token 期间禁止返回：避免页面先 pop(true/false) 而请求晚到落盘对不上。
      canPop: !_exchanging,
      child: Scaffold(
        backgroundColor: AppUi.pageBackground(context),
        appBar: AppBar(
          backgroundColor: AppUi.pageBackground(context),
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          title: Text('webdav.baidu_auth_title'.tr(), style: AppUi.pageTitleStyle(context)),
        ),
        body: Stack(
          children: [
            if (!hasError) WebViewWidget(controller: _controller) else _buildLoadError(context),
            if (_exchanging) const ModalBarrier(dismissible: false, color: Colors.black38),
            if (_exchanging) const Center(child: AppLoadingIndicator(color: Colors.white)),
            if (!_exchanging && !hasError && _progress < 90)
              LinearProgressIndicator(
                // 0% 用不确定进度条：value=0 时进度条几乎不可见，用户看不出在加载。
                value: _progress == 0 ? null : _progress / 100,
                minHeight: 2,
              ),
          ],
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Container(
            color: AppUi.cardColor(context),
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'webdav.baidu_code_tip'.tr(),
                  style: TextStyle(fontSize: 12.5, height: 1.35, color: AppUi.textSecondary(context)),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: _exchanging ? null : _promptForCode,
                  icon: const Icon(Icons.content_paste_rounded, size: 18),
                  label: Text('webdav.baidu_code_button'.tr()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
