import 'package:echoread/business/webdav/webdav_config_page.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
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
      builder: (context, _, __) {
        if (WebDavStore.loadConfig() != null) return const WebDavLibraryPage();
        return const WebDavConfigPage();
      },
    );
  }
}
