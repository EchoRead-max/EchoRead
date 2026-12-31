import 'dart:async';

import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 「服务器连接」子页：WebDAV 地址/账号表单、URL 拆解、HTTP 明文确认、
/// 测试连接、保存、记住密码、断开连接。
///
/// 保留类名 [WebDavConfigPage]：首屏网关（未配置服务器时直达本页）与既有
/// 测试都指它。网络与流量/缓存与播放/睡前定时/外观与语言已拆到各自子页，
/// 入口在设置根页（WebDavSettingsPage）。
class WebDavConfigPage extends StatefulWidget {
  const WebDavConfigPage({super.key, this.probeOverride});

  /// 测试注入：替换真实网络探测，默认走 [WebDavApi.testConnection]。
  /// 探测竞态（静默探测 vs 手动测试）只能靠可控的延迟返回才测得稳。
  @visibleForTesting
  final Future<String?> Function(WebDavConfig config)? probeOverride;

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
  bool _saving = false;

  /// 服务器连通状态标志：修改任一连接字段后回到 unknown，测试连接成功后常驻
  /// online，失败为 offline。进配置页时若已有配置会后台静默探测一次。
  _ServerStatus _status = _ServerStatus.unknown;
  bool _probing = false;

  /// 字段级错误（显示在对应输入框下方）；Toast 仍是连接期错误的出口。
  String? _hostError;
  String? _portError;

  /// 最近一次确认过的服务器主机：粘贴的新地址换了主机时，旧账号密码不能
  /// 继续留在表单里发给新服务器（凭据泄漏）；同一台服务器则保留，省得重输。
  String _lastHost = '';

  /// 上次看到的地址栏文本长度：区分「一次性插入整段」（粘贴/自动填充）与
  /// 逐字符输入。逐字符输入不拆分——否则输入 `example.com:8` 会立刻把 8
  /// 拆进端口框，后续按键再拼回主机框就成了 `example.com080`。
  int _hostSeenLength = 0;

  /// 静默探测代数：点「测试连接」后，先前在途的静默探测结果必须作废。
  int _probeGen = 0;

  /// 地址栏失焦时补一次拆分（手动整段输入的兜底）。
  final _hostFocus = FocusNode();

  bool get _busy => _testing || _saving;

  Future<String?> _probe(WebDavConfig config) =>
      widget.probeOverride?.call(config) ?? WebDavApi(config).testConnection();

  /// 「这次测试结果是否仍属于当前表单」的指纹（地址 + 账号 + 密码）。
  static String _configKey(WebDavConfig config) =>
      '${config.baseUrl}|${config.username}|${config.password}';

  @override
  void initState() {
    super.initState();
    _host.addListener(_rememberHost);
    _hostFocus.addListener(_onHostFocusChanged);
    final saved = WebDavStore.loadConfig();
    if (saved == null) return;
    _lastHost = saved.host.toLowerCase();
    _scheme = saved.scheme;
    _host.text = saved.host;
    _hostSeenLength = saved.host.length;
    _port.text = saved.port > 0 ? '${saved.port}' : '';
    _rootPath.text = saved.rootPath;
    _username.text = saved.username;
    _password.text = saved.password;
    _rememberPassword = saved.rememberPassword;
    // 已有配置时后台静默探测一次，进页面就能看到服务器在线/离线标志。
    // 不弹 Toast、不禁用按钮，不干扰用户正在改表单。
    unawaited(_probeStatusSilently());
  }

  /// 后台探测当前「已保存配置」的连通性，只更新状态标志。
  Future<void> _probeStatusSilently() async {
    final saved = WebDavStore.loadConfig();
    if (saved == null || !mounted) return;
    final gen = ++_probeGen;
    setState(() => _probing = true);
    String? error;
    try {
      error = await _probe(saved);
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    // 探测期间用户点了「测试连接」/触发了新一轮探测：本次结果作废，
    // 只收起探测中的标志，状态交给最新那次。
    final stale = gen != _probeGen;
    setState(() {
      _probing = false;
      if (stale) return;
      // 探测期间用户可能已改了表单：只在表单仍与保存的配置一致时才落标志，
      // 否则保留 unknown，避免拿旧配置的探测结果误导用户。密码也要比
      // ——密码改了却仍按旧密码的探测结果标「在线」是错的。
      final draft = _buildConfigQuietly();
      final config = draft.config;
      final unchanged = config != null &&
          config.baseUrl == saved.baseUrl &&
          config.username == saved.username &&
          config.password == saved.password;
      if (unchanged) {
        _status = error == null ? _ServerStatus.online : _ServerStatus.offline;
      }
    });
  }

  void _markStatusDirty() {
    if (_status != _ServerStatus.unknown && mounted) {
      setState(() => _status = _ServerStatus.unknown);
    }
  }

  /// 记录用户当前输入确认过的「纯主机名」；还没拆开的整段地址不更新。
  ///
  /// 这里只认纯主机：`nas.local:5005/dav` 这种未拆文本若记成 _lastHost，
  /// 之后与解析出的 `nas.local` 比对必然「换了服务器」，会误清账号密码。
  void _rememberHost() {
    final raw = _host.text.trim();
    if (raw.isEmpty) return;
    if (raw.contains('://') ||
        raw.contains('/') ||
        raw.contains(':') ||
        raw.contains('@') ||
        raw.contains('?') ||
        raw.contains('#')) {
      return;
    }
    _lastHost = raw.toLowerCase();
  }

  /// 地址栏失焦时补一次拆分（手动输入整段地址的兜底）。
  void _onHostFocusChanged() {
    if (!_hostFocus.hasFocus) _splitPastedUrl();
  }

  @override
  void dispose() {
    _host.removeListener(_rememberHost);
    _hostFocus.removeListener(_onHostFocusChanged);
    _hostFocus.dispose();
    _host.dispose();
    _port.dispose();
    _rootPath.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  /// 一次性插入了一整段（粘贴/自动填充），而不是逐字符输入。
  /// 顺带更新 [_hostSeenLength]，供下一次比较。
  bool _looksLikeBulkInsert(String text) {
    final grew = text.length - _hostSeenLength;
    _hostSeenLength = text.length;
    if (grew > 1) return true;
    // 粘贴替换一段更长的旧文本时长度可能变短（长域名 → nas.local:5005/dav）：
    // 只有新文本本身就是「完整地址」形态才拆，避免退格/删除时误拆。
    if (grew < 0) {
      return text.contains('://') || _hostPortForm.hasMatch(text.trim());
    }
    return false;
  }

  /// 无协议的完整地址：`host:port[/path]` 或 `[v6]:port[/path]`。
  static final RegExp _hostPortForm =
      RegExp(r'^(\[[0-9a-fA-F:]+\]|[^/:?#\s]+):\d+(/[^\s]*)?$');

  /// 用户把 `https://example.com:8443/dav` 或 `192.168.1.10:8080/dav` 粘/输进
  /// 地址栏时，拆到各自的输入框里（无需先点「测试连接」）。
  ///
  /// 只在「整段插入」（粘贴/自动填充）、失焦、测试连接、保存时调用；
  /// 逐字符输入不拆，否则 `example.com:8` 会被拆成主机+端口，后续按键
  /// 拼进主机框变成 `example.com080`。
  ///
  /// 整段地址是权威输入：协议/主机/端口/目录全部以它为准——「只填空字段」会让
  /// 换服务器场景沿用旧目录（粘 new.example.com/audio 却连上旧 /dav）。
  /// 两类情况不能静默处理：非 HTTP(S) 协议和带查询/片段的地址直接拒绝（不改表单）；
  /// URL 里带账号信息时导入并提示。
  void _splitPastedUrl() {
    final match = WebDavUrlParser.parse(_host.text, fallbackScheme: _scheme);
    if (match.rejected != null) {
      if (mounted) ToastUtils.showError(context, match.rejected!.tr());
      return;
    }
    if (!match.matched) return;
    final host = match.host!;
    final importedUser = match.username ?? '';
    final importedPassword = match.password ?? '';
    // 只有密码（`https://:pass@host/dav`）也算导入成功，不能提示「已导入」
    // 却把密码丢掉。
    final hasImportedCreds = importedUser.isNotEmpty || importedPassword.isNotEmpty;
    final hostChanged = _lastHost.isNotEmpty && _lastHost != host.toLowerCase();
    if (!mounted) return;
    setState(() {
      // 完整 URL 带协议时以它为准；无协议的 host:port/path 沿用当前协议选择。
      if (match.scheme != null) _scheme = match.scheme!;
      _host.text = host;
      _hostSeenLength = host.length;
      // 地址不带端口时清掉上一次留下的端口，免得连到别处去。
      _port.text = match.port ?? '';
      // 地址可能是百分号编码的（/dav%20folder）：先解码成内部规范的「已解码路径」，
      // 不然发请求时会再编码一次，服务器收到的是 %2520。
      _rootPath.text = match.rootPath ?? '';
      if (hasImportedCreds) {
        // URL 里给了的以此为准。没给的那一项：同一台服务器保留表单里已输入的
        // （只给了密码就不能把用户名清掉）；换了服务器则不能把旧凭据留给新主机。
        _username.text = importedUser.isNotEmpty
            ? importedUser
            : (hostChanged ? '' : _username.text);
        _password.text = importedPassword.isNotEmpty
            ? importedPassword
            : (hostChanged ? '' : _password.text);
      } else if (hostChanged) {
        // 换了服务器又没给账号：旧凭据绝不能留给新主机。
        _username.text = '';
        _password.text = '';
      }
      _hostError = null;
      _portError = null;
      _status = _ServerStatus.unknown;
    });
    // 地址栏已是最终主机：记下来，同一台服务器再次粘贴时凭据要保留。
    _lastHost = host.toLowerCase();
    if (hasImportedCreds && mounted) {
      ToastUtils.showInfo(context, 'webdav.paste_user_imported'.tr());
    }
  }

  WebDavConfigDraft _buildConfigQuietly() => WebDavConfig.fromInput(
        scheme: _scheme,
        host: _host.text.trim().replaceAll(RegExp(r'/+$'), ''),
        port: _port.text,
        rootPath: _rootPath.text,
        username: _username.text,
        password: _password.text,
        rememberPassword: _rememberPassword,
      );

  WebDavConfigDraft _buildConfig() {
    _splitPastedUrl();
    return _buildConfigQuietly();
  }

  /// 把本地校验错误落到对应输入框下方；没有字段可落的才走 Toast。
  void _showDraftError(WebDavConfigDraft draft) {
    final key = draft.errorKey ?? 'webdav.host_required';
    final hostError = (key == 'webdav.host_required' || key == 'webdav.host_invalid') ? key.tr() : null;
    final portError = key == 'webdav.port_invalid' ? key.tr() : null;
    if (mounted) {
      setState(() {
        _hostError = hostError;
        _portError = portError;
      });
    }
    if (hostError == null && portError == null && mounted) {
      ToastUtils.showError(context, key.tr());
    }
  }

  Future<void> _onTestConnection() async {
    if (_busy) return;
    final draft = _buildConfig();
    final config = draft.config;
    if (config == null) {
      _showDraftError(draft);
      return;
    }
    setState(() {
      _testing = true;
      _status = _ServerStatus.checking;
    });
    // 本次测试结果才是用户要的：在途静默探测回来时作废。
    _probeGen++;
    final tested = _configKey(config);
    String? error;
    try {
      error = await _probe(config);
    } catch (e) {
      // 实现里若漏抛未转成字符串的异常，也要在界面上给出反馈，不能静默结束。
      error = '$e';
    } finally {
      if (mounted) {
        setState(() {
          _testing = false;
          final current = _buildConfigQuietly().config;
          // 测试期间用户改了表单：这个结果不属于当前表单，不能拿来标在线/离线。
          final unchanged = current != null && _configKey(current) == tested;
          _status = unchanged
              ? (error == null ? _ServerStatus.online : _ServerStatus.offline)
              : _ServerStatus.unknown;
        });
      }
    }
    if (!mounted) return;
    if (error == null) {
      ToastUtils.showSuccess(context, 'webdav.connection_ok'.tr());
    } else {
      ToastUtils.showError(context, error);
    }
  }

  Future<void> _onSave() async {
    if (_busy) return;
    final draft = _buildConfig();
    final config = draft.config;
    if (config == null) {
      _showDraftError(draft);
      return;
    }
    // 公网地址不允许明文 HTTP（与 WebDavCleartext / iOS ATS 策略一致）：
    // 保存前直接拦下并说明原因，不要等连接时才失败。
    if (!WebDavCleartext.allows(config.scheme, config.host)) {
      ToastUtils.showError(context, 'webdav.err_insecure_http'.tr());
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
    setState(() => _saving = true);
    // 保存后表单不再是「已保存配置」：在途静默探测的结果不能再落到状态标志上。
    _probeGen++;
    var stored = false;
    var saveFailed = false;
    try {
      stored = await WebDavStore.saveConfig(config);
    } catch (_) {
      saveFailed = true;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    if (saveFailed || WebDavStore.lastConfigWriteFailed) {
      // 没保存成：留在本页重试，不能显示已保存/直接返回书架。密码写不进钥匙串
      // 和配置落盘失败是两回事，原因要说准。
      ToastUtils.showError(
        context,
        WebDavStore.lastCredentialWriteFailed
            ? 'webdav.password_not_stored'.tr()
            : 'webdav.config_save_failed'.tr(),
      );
      return;
    }
    if (!stored) {
      // 兜底：saveConfig 返回了 false 却没标出任何原因。
      ToastUtils.showError(context, 'webdav.config_save_failed'.tr());
      return;
    }
    if (WebDavStore.lastCredentialCleanupFailed) {
      // 配置保存了，但旧密码没能从安全存储里删掉：如实提示，不显示「已保存」。
      ToastUtils.showError(context, 'webdav.credential_clear_failed'.tr());
    } else {
      ToastUtils.showSuccess(context, 'webdav.saved'.tr());
      // 用户修正了凭据：解除 401/403 降级挂起，让缓存子集尽快换回完整队列。
      WebDavPlayback.releasePartialUpgradeHold();
      // 密码管理器在保存成功后才询问「要不要记住」：太早调用没有意义。
      TextInput.finishAutofillContext();
    }
    // 作为首屏（还没有任何连接）时没有页面可弹：书架监听到配置变化自己接棒。
    if (Navigator.of(context).canPop()) Navigator.of(context).pop(true);
  }

  /// 忘掉这台服务器。已缓存的音频和收听进度留在本机，重新连上同一台就能接着用。
  Future<void> _onDisconnect() async {
    if (_busy) return;
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.disconnect_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.disconnect'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    final credentialsCleared = await WebDavStore.clearConfig();
    if (!mounted) return;
    if (WebDavStore.lastConfigDeleteFailed) {
      // 配置还在本机存储里：不能当已断开/直接返回，否则下次启动又连回旧服务器。
      // 书架/目录缓存也不能提前清掉：配置仍在时清空会让书架白屏，重扫要等下一次刷新。
      ToastUtils.showError(context, 'webdav.disconnect_failed'.tr());
      return;
    }
    // 配置确实删除成功后再清书架扫描缓存与目录缓存（避免删配置失败时把用户书架弄丢）。
    WebDavDirCache.clear();
    WebDavStore.clearShelf();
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
      // 平板/横屏上限：设置表单不该拉成一整行超宽（手机不受影响）。
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildSchemeSelector(context),
                const SizedBox(height: 10),
                _buildStatusRow(context),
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
                  focusNode: _hostFocus,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  onChanged: (text) {
                    if (_hostError != null) setState(() => _hostError = null);
                    // 只在「一次性插入整段」（粘贴/自动填充）时拆分：逐字符输入
                    // host:port/path 时抢占拆分会把后续按键拼进主机框。
                    // 手动整段输入的兜底是失焦 / 测试连接 / 保存。
                    if (_looksLikeBulkInsert(text)) _splitPastedUrl();
                    _markStatusDirty();
                  },
                  decoration: AppUi.inputDecoration(context, label: 'webdav.host_label'.tr(), hint: 'webdav.host_hint'.tr())
                      .copyWith(errorText: _hostError),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _port,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        // 实时范围校验：填 0/负数/65536+ 当场提示，不等提交。
                        onChanged: (text) {
                          final t = text.trim();
                          String? error;
                          if (t.isNotEmpty) {
                            final n = int.tryParse(t);
                            if (n == null || n < 1 || n > 65535) error = 'webdav.port_invalid'.tr();
                          }
                          if (_portError != error) setState(() => _portError = error);
                          _markStatusDirty();
                        },
                        decoration: AppUi.inputDecoration(context, label: 'webdav.port_label'.tr(), hint: 'webdav.port_hint'.tr())
                            .copyWith(errorText: _portError),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _rootPath,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        onChanged: (_) => _markStatusDirty(),
                        decoration: AppUi.inputDecoration(context, label: 'webdav.root_path_label'.tr(), hint: 'webdav.root_path_hint'.tr()),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // AutofillGroup + hints：让 iOS 钥匙串 / Android 密码管理器
                // 能识别「这是用户名/密码」，提供系统级自动填充。
                AutofillGroup(
                  child: Column(
                    children: [
                      TextField(
                        controller: _username,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        autofillHints: const [AutofillHints.username],
                        onChanged: (_) => _markStatusDirty(),
                        decoration: AppUi.inputDecoration(context, label: 'webdav.username_label'.tr(), hint: 'webdav.username_hint'.tr()),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _password,
                        obscureText: _obscurePassword,
                        enableSuggestions: false,
                        autocorrect: false,
                        autofillHints: const [AutofillHints.password],
                        textInputAction: TextInputAction.done,
                        onChanged: (_) => _markStatusDirty(),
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
                    ],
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
                  onPressed: _busy ? null : _onTestConnection,
                  icon: _testing
                      ? const AppLoadingIndicator(size: 16, strokeWidth: 2)
                      : const Icon(Icons.network_check_rounded, size: 18),
                  label: Text(_testing ? 'webdav.testing'.tr() : 'webdav.test_connection'.tr()),
                ),
                const SizedBox(height: 12),
                // 测试/保存互斥：连接测试没完成不能保存，保存中也不能再测。
                AppGradientButton(
                  label: 'webdav.save_and_open'.tr(),
                  icon: Icons.check_rounded,
                  onTap: _busy ? null : _onSave,
                ),
              ],
            ),
          ),
          if (existing) ...[
            const SizedBox(height: 20),
            Center(
              child: TextButton.icon(
                // 测试/保存进行中不能断开：配置被 clearConfig 删掉后，在途的保存
                // 随后落盘并 revision++，刚断开的服务器会被「复活」。
                onPressed: _busy ? null : _onDisconnect,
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
        ),
      ),
    );
  }

  /// 服务器连接状态标志：在线/离线/检测中/未检测，颜色 + 文案一目了然。
  /// 只反映连接测试或保存配置的探测结果，改表单即回到「未检测」。
  Widget _buildStatusRow(BuildContext context) {
    final (color, label, icon) = switch (_status) {
      _ServerStatus.online => (
          AppUi.success(context),
          'webdav.status_online'.tr(),
          Icons.check_circle_rounded,
        ),
      _ServerStatus.offline => (
          AppUi.danger(context),
          'webdav.status_offline'.tr(),
          Icons.error_outline_rounded,
        ),
      _ServerStatus.checking => (
          Theme.of(context).colorScheme.primary,
          'webdav.status_checking'.tr(),
          Icons.sync_rounded,
        ),
      _ServerStatus.unknown => (
          _probing ? Theme.of(context).colorScheme.primary : AppUi.textTertiary(context),
          _probing ? 'webdav.status_checking'.tr() : 'webdav.status_unknown'.tr(),
          _probing ? Icons.sync_rounded : Icons.help_outline_rounded,
        ),
    };
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: color)),
      ],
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
                onTap: () {
                  setState(() => _scheme = scheme);
                  _markStatusDirty();
                },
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

enum _ServerStatus { unknown, checking, online, offline }

/// 服务器地址的智能识别（纯函数，粘贴/输入即拆，无需先点「测试连接」）。
///
/// 支持三种形态：
/// * 完整 URL：`https://host:8443/dav`、`http://user:pass@host/dav`
///   —— 协议/主机/端口/目录全部以它为准；
/// * 带端口或路径的主机：`192.168.1.10:8080/dav`、`nas.local:5005`、`host/dav`
///   —— 拆出主机/端口/目录，协议沿用当前选择（不擅自切换 HTTP/HTTPS）；
/// * 纯主机名：`192.168.1.10` —— 视为「还没输完」，不拆分、保留用户后续输入。
///
/// [rejected] 非空表示明确拒绝（非 HTTP(S) 协议、带查询/片段），调用方应报错且
/// 不改表单；`matched == false && rejected == null` 表示「尚未构成完整地址」。
class WebDavUrlParser {
  WebDavUrlParser._();

  // host 为 IPv6 字面量时必须带方括号；端口必须是数字；路径以 / 开头。
  static final RegExp _hostForm = RegExp(
    r'^(?<host>\[[0-9a-fA-F:]+\]|[^/:?#\s]+)'
    r'(?::(?<port>\d+))?'
    r'(?<path>/[^\s]*)?$',
  );

  /// userInfo 里的账号密码是百分号编码的（`p%40ss`）：不解码就会拿字面
  /// `p%40ss` 去登录。非法转义按原文保留，不因一个坏 `%` 整段拒绝。
  static String _decodeUserInfo(String value) {
    try {
      return Uri.decodeComponent(value);
    } catch (_) {
      return value;
    }
  }

  static WebDavUrlMatch parse(String raw, {String fallbackScheme = WebDavConfig.schemeHttps}) {
    final text = raw.trim();
    if (text.isEmpty) return const WebDavUrlMatch();

    if (text.contains('://')) {
      final uri = Uri.tryParse(text);
      if (uri == null || uri.host.isEmpty) return const WebDavUrlMatch();
      if (uri.scheme != WebDavConfig.schemeHttp && uri.scheme != WebDavConfig.schemeHttps) {
        return const WebDavUrlMatch(rejected: 'webdav.paste_bad_scheme');
      }
      if (uri.hasQuery || uri.fragment.isNotEmpty) {
        return const WebDavUrlMatch(rejected: 'webdav.paste_has_query');
      }
      // Uri.userInfo 是原始（未解码）文本：先按第一个 ':' 切分再逐段解码，
      // 账号里带 %3A 也不会被误当分隔符。
      final userInfo = uri.userInfo;
      final sep = userInfo.indexOf(':');
      final user = _decodeUserInfo(sep < 0 ? userInfo : userInfo.substring(0, sep));
      final pass = sep < 0 ? '' : _decodeUserInfo(userInfo.substring(sep + 1));
      return WebDavUrlMatch(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? '${uri.port}' : '',
        rootPath: (uri.path.isNotEmpty && uri.path != '/') ? WebDavHref.normalize(uri.path) : '',
        username: user.isNotEmpty ? user : null,
        password: pass.isNotEmpty ? pass : null,
        hasUserInfo: userInfo.isNotEmpty,
      );
    }

    final m = _hostForm.firstMatch(text);
    if (m == null) return const WebDavUrlMatch();
    final host = m.namedGroup('host') ?? '';
    final port = m.namedGroup('port');
    final path = m.namedGroup('path');
    if (host.isEmpty) return const WebDavUrlMatch();
    // 只有带端口或带路径才算「完整地址」；纯主机名交给用户继续输入。
    if (port == null && (path == null || path == '/')) return const WebDavUrlMatch();
    if (path != null && (path.contains('?') || path.contains('#'))) {
      return const WebDavUrlMatch(rejected: 'webdav.paste_has_query');
    }
    final normalizedHost = host.startsWith('[') && host.endsWith(']')
        ? host.substring(1, host.length - 1)
        : host;
    return WebDavUrlMatch(
      scheme: fallbackScheme,
      host: normalizedHost,
      port: port ?? '',
      rootPath: (path != null && path.isNotEmpty && path != '/') ? WebDavHref.normalize(path) : '',
    );
  }
}

class WebDavUrlMatch {
  const WebDavUrlMatch({
    this.scheme,
    this.host,
    this.port,
    this.rootPath,
    this.username,
    this.password,
    this.hasUserInfo = false,
    this.rejected,
  });

  final String? scheme;
  final String? host;
  final String? port;
  final String? rootPath;
  final String? username;
  final String? password;
  final bool hasUserInfo;
  final String? rejected;

  bool get matched => host != null && rejected == null;
}
