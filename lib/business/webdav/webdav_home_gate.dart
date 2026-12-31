import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_config_page.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_tab_shell.dart';
import 'package:flutter/material.dart';

/// App 的首屏：配置过 WebDAV 就直接进书架（无任何登录页）；
/// 没配置过就进 WebDAV 配置页，保存后自动切换到书架。
class WebDavHomeGate extends StatelessWidget {
  const WebDavHomeGate({super.key});

  @override
  Widget build(BuildContext context) {
    // 配置的保存/断开都会 bump revision，这里跟着换首屏。
    return ValueListenableBuilder<int>(
      valueListenable: WebDavStore.revision,
      builder: (context, _, _) {
        final config = WebDavStore.loadConfig();
        if (config != null) {
          // 密码/账号/地址任一变化都重建主壳：Tab 页里缓存了 config，
          // 只换同地址的密码时不能继续用旧页面的认证信息。
          final shellKey =
              // 用 djb2 而不是 String.hashCode：后者跨进程随机化，且理论上会碰撞。
              '${config.baseUrl}|${config.username}|${WebDavApi.djb2Hex(config.password)}|${config.rememberPassword}';
          return WebDavTabShell(key: ValueKey(shellKey), config: config);
        }
        return const WebDavConfigPage();
      },
    );
  }
}
