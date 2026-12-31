import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_network_ui.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「网络与流量」子页：网络状态卡、仅 Wi-Fi、蜂窝下载/播放警告。
/// 逻辑自旧版 `webdav_config_page.dart` 迁移，prefs 键不变。
class WebDavSettingsNetworkPage extends StatefulWidget {
  const WebDavSettingsNetworkPage({super.key});

  @override
  State<WebDavSettingsNetworkPage> createState() => _WebDavSettingsNetworkPageState();
}

class _WebDavSettingsNetworkPageState extends State<WebDavSettingsNetworkPage> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text('webdav.network_page_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                ValueListenableBuilder<WebDavNetworkType>(
                  valueListenable: WebDavNetwork.status,
                  builder: (context, type, _) {
                    final offline = type == WebDavNetworkType.offline;
                    final accent = offline
                        ? AppUi.danger(context)
                        : type == WebDavNetworkType.cellular
                            ? AppUi.warning(context)
                            : Theme.of(context).colorScheme.primary;
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                      child: Row(
                        children: [
                          AppIconBox(icon: networkTypeIcon(type), color: accent),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('webdav.net_status'.tr(),
                                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context))),
                                const SizedBox(height: 2),
                                Text(networkTypeLabel(type),
                                    style: TextStyle(fontSize: 13, height: 1.35, color: AppUi.textSecondary(context))),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.wifi_rounded,
                  title: 'webdav.wifi_only'.tr(),
                  subtitle: 'webdav.wifi_only_sub'.tr(),
                  value: WebDavPrefs.wifiOnly,
                  onChanged: (value) {
                    WebDavPrefs.setWifiOnly(value);
                    // 开着的话等 Wi-Fi 的任务现在能传了；关掉的话正在传的自动任务该停下来。
                    WebDavCacheManager.kick();
                    setState(() {});
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.download_for_offline_outlined,
                  title: 'webdav.warn_cellular_download'.tr(),
                  subtitle: 'webdav.warn_cellular_download_sub'.tr(),
                  value: WebDavPrefs.warnOnCellularDownload,
                  onChanged: (value) => setState(() => WebDavPrefs.setWarnOnCellularDownload(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.play_circle_outline_rounded,
                  title: 'webdav.warn_cellular_playback'.tr(),
                  subtitle: 'webdav.warn_cellular_playback_sub'.tr(),
                  value: WebDavPrefs.warnOnCellularPlayback,
                  onChanged: (value) => setState(() => WebDavPrefs.setWarnOnCellularPlayback(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.new_releases_outlined,
                  title: 'webdav.change_monitor'.tr(),
                  subtitle: 'webdav.change_monitor_sub'.tr(),
                  value: WebDavPrefs.changeMonitor,
                  onChanged: (value) => setState(() => WebDavPrefs.setChangeMonitor(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.battery_saver_rounded,
                  title: 'webdav.energy_saver'.tr(),
                  subtitle: 'webdav.energy_saver_sub'.tr(),
                  value: WebDavPrefs.energySaver,
                  onChanged: (value) => setState(() {
                        WebDavPrefs.setEnergySaver(value);
                        WebDavEnergySaver.notifySettingsChanged();
                      }),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.eco_rounded,
                  title: 'webdav.smart_power_saver'.tr(),
                  subtitle: 'webdav.smart_power_saver_sub'.tr(),
                  value: WebDavPrefs.smartPower,
                  onChanged: (value) => setState(() {
                        WebDavPrefs.setSmartPower(value);
                        WebDavEnergySaver.notifySettingsChanged();
                      }),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.cloud_upload_outlined,
                  title: 'webdav.cover_sync'.tr(),
                  subtitle: 'webdav.cover_sync_sub'.tr(),
                  value: WebDavPrefs.coverSync,
                  onChanged: (value) => setState(() => WebDavPrefs.setCoverSync(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.sync_rounded,
                  title: 'webdav.cover_sync_overwrite'.tr(),
                  subtitle: 'webdav.cover_sync_overwrite_sub'.tr(),
                  value: WebDavPrefs.coverSyncOverwrite,
                  onChanged: (value) => setState(() => WebDavPrefs.setCoverSyncOverwrite(value)),
                ),
              ],
            ),
          ),
          if (WebDavPrefs.energySaver || WebDavPrefs.smartPower)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 14, 4, 0),
              child: Text(
                'webdav.energy_saver_stats'.tr(namedArgs: {
                  'minutes': '${WebDavEnergySaver.lowPowerMinutes}',
                  'count': '${WebDavEnergySaver.autoPausedCount}',
                }),
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.4,
                  color: AppUi.textSecondary(context),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _divider(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(left: 72), child: Divider(height: 1, color: AppUi.divider(context)));
}
