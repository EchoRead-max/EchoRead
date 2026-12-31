import 'package:echoread/business/webdav/webdav_backup_page.dart';
import 'package:echoread/business/webdav/webdav_cache_manage_page.dart';
import 'package:echoread/business/webdav/webdav_config_page.dart';
import 'package:echoread/business/webdav/webdav_duplicates_page.dart';
import 'package:echoread/business/webdav/webdav_settings_appearance_page.dart';
import 'package:echoread/business/webdav/webdav_settings_network_page.dart';
import 'package:echoread/business/webdav/webdav_settings_playback_page.dart';
import 'package:echoread/business/webdav/webdav_settings_sleep_page.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

/// WebDAV 设置根页：六个入口行（服务器连接/网络与流量/缓存与播放/
/// 睡前定时/外观与语言/存储），底部版本与构建号。
/// 任意设置项 ≤2 次点击可达；prefs 键零迁移。
class WebDavSettingsPage extends StatelessWidget {
  const WebDavSettingsPage({super.key, this.embedded = false});

  /// 嵌在五 Tab 主壳里。
  final bool embedded;

  /// CI 用流水号注入 APP_BUILD；本地跑没有这个常量，展示「本地」。
  static const String _buildNumber = String.fromEnvironment('APP_BUILD', defaultValue: '');

  @override
  Widget build(BuildContext context) {
    final build = _buildNumber.isEmpty ? 'webdav.build_local'.tr() : _buildNumber;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: !embedded,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text('webdav.settings_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          // 服务器连接单独一组。
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: AppNavRow(
              icon: Icons.dns_rounded,
              title: 'webdav.server_page_title'.tr(),
              onTap: () => Get.to<void>(() => const WebDavConfigPage()),
            ),
          ),
          const SizedBox(height: 12),
          // 网络 / 缓存与播放 / 睡前定时。
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppNavRow(
                  icon: Icons.wifi_rounded,
                  title: 'webdav.network_page_title'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavSettingsNetworkPage()),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.play_circle_outline_rounded,
                  title: 'webdav.playback_page_title'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavSettingsPlaybackPage()),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.bedtime_rounded,
                  title: 'webdav.sleep_page_title'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavSettingsSleepPage()),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // 外观与语言 / 存储 / 重复检查。
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppNavRow(
                  icon: Icons.palette_outlined,
                  title: 'webdav.appearance_page_title'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavSettingsAppearancePage()),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.download_done_outlined,
                  title: 'webdav.cache_manage'.tr(),
                  subtitle: 'webdav.cache_manage_sub'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavCacheManagePage()),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.copy_all_rounded,
                  title: 'webdav.duplicates_check'.tr(),
                  subtitle: 'webdav.duplicates_check_sub'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavDuplicatesPage()),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.cloud_sync_outlined,
                  title: 'webdav.backup_title'.tr(),
                  subtitle: 'webdav.backup_sub'.tr(),
                  onTap: () => Get.to<void>(() => const WebDavBackupPage()),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          Center(
            child: Text(
              'webdav.version_build'.tr(namedArgs: {'version': '1.3.10', 'build': build}),
              style: TextStyle(fontSize: 12, color: AppUi.textTertiary(context)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(left: 72), child: Divider(height: 1, color: AppUi.divider(context)));
}
