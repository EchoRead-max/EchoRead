import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「服务器连接」子页：WebDAV 地址/账号表单、URL 拆解、HTTP 明文确认、
/// 测试连接、保存、记住密码、断开连接。
///
/// 保留类名 [WebDavConfigPage]：首屏网关（未配置服务器时直达本页）与既有
/// 测试都指它。网络与流量/缓存与播放/睡前定时/外观与语言已拆到各自子页，
/// 入口在设置根页（WebDavSettingsPage）。
class WebDavConfigPage extends StatefulWidget {
  const WebDavConfigPage({super.key});

  @override
  State<WebDavConfigPage> createState() => _WebDavConfigPageState();
}

class _WebDavConfigPageState extends State<WebDavConfigPage> {
  final _host = TextEditingController();
  final _port = TextEditingController();
  final _rootPath = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  String _scheme = WebDavConfig.schemeHttps;
  bool _rememberPassword = true;
  bool _obscurePassword = true;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    final saved = WebDavStore.loadConfig();
    if (saved == null) return;
    _scheme = saved.scheme;
    _host.text = saved.host;
    _port.text = saved.port > 0 ? '${saved.port}' : '';
    _rootPath.text = saved.rootPath;
    _username.text = saved.username;
    _password.text = saved.password;
    _rememberPassword = saved.rememberPassword;
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _rootPath.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  /// 用户把 `https://example.com:8443/dav` 整段粘进地址栏时，拆到各自的输入框里。
  void _splitPastedUrl() {
    final raw = _host.text.trim();
    if (!raw.contains('://')) return;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return;
    setState(() {
      if (uri.scheme == WebDavConfig.schemeHttp || uri.scheme == WebDavConfig.schemeHttps) {
        _scheme = uri.scheme;
      }
      _host.text = uri.host;
      // 粘进来的地址不带端口时，把上一次留下的端口清掉，免得连到别处去。
      _port.text = uri.hasPort ? '${uri.port}' : '';
      if (uri.path.isNotEmpty && uri.path != '/' && _rootPath.text.trim().isEmpty) {
        // 粘进来的地址可能是百分号编码的（/dav%20folder）：先解码成内部规范的
        // 「已解码路径」，不然发请求时会再编码一次，服务器收到的是 %2520。
        _rootPath.text = WebDavHref.normalize(uri.path);
      }
    });
  }

  WebDavConfigDraft _buildConfig() {
    _splitPastedUrl();
    return WebDavConfig.fromInput(
      scheme: _scheme,
      // 粘贴地址常带结尾斜杠；这里只去掉结尾的，别的非法字符交给校验报错。
      host: _host.text.trim().replaceAll(RegExp(r'/+$'), ''),
      port: _port.text,
      rootPath: _rootPath.text,
      username: _username.text,
      password: _password.text,
      rememberPassword: _rememberPassword,
    );
  }

  Future<void> _onTestConnection() async {
    final draft = _buildConfig();
    final config = draft.config;
    if (config == null) {
      ToastUtils.showError(context, (draft.errorKey ?? 'webdav.host_required').tr());
      return;
    }
    setState(() => _testing = true);
    final error = await WebDavApi(config).testConnection();
    if (!mounted) return;
    setState(() => _testing = false);
    if (error == null) {
      ToastUtils.showSuccess(context, 'webdav.connection_ok'.tr());
    } else {
      ToastUtils.showError(context, error);
    }
  }

  Future<void> _onSave() async {
    final draft = _buildConfig();
    final config = draft.config;
    if (config == null) {
      ToastUtils.showError(context, (draft.errorKey ?? 'webdav.host_required').tr());
      return;
    }
    // HTTP 是明文传输，账号密码可被截获：保存前必须显式确认一次。
    if (_scheme == WebDavConfig.schemeHttp) {
      final confirmed = await DialogUtils.showConfirmDialog(
        context: context,
        content: Text('webdav.http_confirm'.tr(), style: const TextStyle(fontSize: 14.5, height: 1.5)),
        cancelText: 'webdav.cancel'.tr(),
        confirmText: 'webdav.http_confirm_yes'.tr(),
        confirmColor: AppUi.warning(context),
      );
      if (confirmed != true || !mounted) return;
    }
    final stored = await WebDavStore.saveConfig(config);
    if (!mounted) return;
    if (WebDavStore.lastConfigWriteFailed) {
      // 配置 JSON 没落盘：留在本页重试，不能显示已保存/直接返回书架。
      ToastUtils.showError(context, 'webdav.config_save_failed'.tr());
      return;
    }
    if (!stored) {
      // 密码没进钥匙串：本次运行还能用，但重启后要重输，不能显示「已保存」。
      ToastUtils.showError(context, 'webdav.password_not_stored'.tr());
    } else if (WebDavStore.lastCredentialCleanupFailed) {
      // 配置保存了，但旧密码没能从安全存储里删掉：如实提示，不显示「已保存」。
      ToastUtils.showError(context, 'webdav.credential_clear_failed'.tr());
    } else {
      ToastUtils.showSuccess(context, 'webdav.saved'.tr());
    }
    // 作为首屏（还没有任何连接）时没有页面可弹：书架监听到配置变化自己接棒。
    if (Navigator.of(context).canPop()) Navigator.of(context).pop(true);
  }

  /// 忘掉这台服务器。已缓存的音频和收听进度留在本机，重新连上同一台就能接着用。
  Future<void> _onDisconnect() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.disconnect_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.disconnect'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    WebDavDirCache.clear();
    WebDavStore.clearShelf();
    final credentialsCleared = await WebDavStore.clearConfig();
    if (!mounted) return;
    if (WebDavStore.lastConfigDeleteFailed) {
      // 配置还在本机存储里：不能当已断开/直接返回，否则下次启动又连回旧服务器。
      ToastUtils.showError(context, 'webdav.disconnect_failed'.tr());
      return;
    }
    if (!credentialsCleared) {
      // 配置已经删掉，但钥匙串/Keystore 里的旧密码可能还在：必须如实提示。
      ToastUtils.showError(context, 'webdav.disconnect_credential_failed'.tr());
    }
    if (Navigator.of(context).canPop()) Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final existing = WebDavStore.loadConfig() != null;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text('webdav.server_page_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildSchemeSelector(context),
                if (_scheme == WebDavConfig.schemeHttp) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: AppUi.tint(context, AppUi.warning(context), 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 16, color: AppUi.warning(context)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'webdav.http_warning'.tr(),
                            style: TextStyle(fontSize: 12, height: 1.45, color: AppUi.warning(context)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                TextField(
                  controller: _host,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: AppUi.inputDecoration(context, label: 'webdav.host_label'.tr(), hint: 'webdav.host_hint'.tr()),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _port,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        decoration: AppUi.inputDecoration(context, label: 'webdav.port_label'.tr(), hint: 'webdav.port_hint'.tr()),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _rootPath,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        decoration: AppUi.inputDecoration(context, label: 'webdav.root_path_label'.tr(), hint: 'webdav.root_path_hint'.tr()),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: AppUi.inputDecoration(context, label: 'webdav.username_label'.tr(), hint: 'webdav.username_hint'.tr()),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _password,
                  obscureText: _obscurePassword,
                  enableSuggestions: false,
                  autocorrect: false,
                  onSubmitted: (_) => _onSave(),
                  decoration: AppUi.inputDecoration(
                    context,
                    label: 'webdav.password_label'.tr(),
                    hint: 'webdav.password_hint'.tr(),
                    suffixIcon: IconButton(
                      tooltip: _obscurePassword ? 'webdav.show_password'.tr() : 'webdav.hide_password'.tr(),
                      icon: Icon(_obscurePassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                      onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    'webdav.remember_password'.tr(),
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                  ),
                  subtitle: Text(
                    'webdav.remember_password_sub'.tr(),
                    style: TextStyle(fontSize: 13, height: 1.35, color: AppUi.textSecondary(context)),
                  ),
                  value: _rememberPassword,
                  onChanged: (value) => setState(() => _rememberPassword = value),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  style: AppUi.secondaryButton(context),
                  onPressed: _testing ? null : _onTestConnection,
                  icon: _testing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.network_check_rounded, size: 18),
                  label: Text(_testing ? 'webdav.testing'.tr() : 'webdav.test_connection'.tr()),
                ),
                const SizedBox(height: 12),
                AppGradientButton(label: 'webdav.save_and_open'.tr(), icon: Icons.check_rounded, onTap: _onSave),
              ],
            ),
          ),
          if (existing) ...[
            const SizedBox(height: 20),
            Center(
              child: TextButton.icon(
                onPressed: _onDisconnect,
                icon: Icon(Icons.link_off_rounded, size: 18, color: AppUi.danger(context)),
                label: Text(
                  'webdav.disconnect'.tr(),
                  style: TextStyle(fontSize: 14, color: AppUi.danger(context)),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSchemeSelector(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: AppUi.fillColor(context), borderRadius: BorderRadius.circular(14)),
      child: Row(
        children: [
          for (final (scheme, label) in const [
            (WebDavConfig.schemeHttps, 'HTTPS'),
            (WebDavConfig.schemeHttp, 'HTTP'),
          ])
            Expanded(
              child: GestureDetector(
                onTap: () => setState(() => _scheme = scheme),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: _scheme == scheme ? AppUi.cardColor(context) : Colors.transparent,
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: _scheme == scheme ? FontWeight.w700 : FontWeight.w500,
                          color: _scheme == scheme
                              ? Theme.of(context).colorScheme.primary
                              : AppUi.textTertiary(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
