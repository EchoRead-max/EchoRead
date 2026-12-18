import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「缓存与播放」子页：自动缓存、自动删除、自动续播、自动回退、隐私模式。
/// 逻辑自旧版 `webdav_config_page.dart` 迁移，prefs 键不变。
class WebDavSettingsPlaybackPage extends StatefulWidget {
  const WebDavSettingsPlaybackPage({super.key});

  @override
  State<WebDavSettingsPlaybackPage> createState() => _WebDavSettingsPlaybackPageState();
}

class _WebDavSettingsPlaybackPageState extends State<WebDavSettingsPlaybackPage> {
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
        title: Text('webdav.playback_page_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppSwitchRow(
                  icon: Icons.download_for_offline_outlined,
                  title: 'webdav.auto_cache'.tr(),
                  subtitle: 'webdav.auto_cache_sub'.tr(),
                  value: WebDavPrefs.autoCache,
                  onChanged: (value) {
                    WebDavPrefs.setAutoCache(value);
                    // 开关自动缓存直接影响后台下载队列，切完立刻唤醒/暂停一轮。
                    WebDavCacheManager.kick();
                    setState(() {});
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.auto_delete_outlined,
                  title: 'webdav.auto_delete'.tr(),
                  subtitle: 'webdav.auto_delete_sub'.tr(),
                  value: WebDavPrefs.autoDeleteFinished,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoDeleteFinished(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.play_circle_outline_rounded,
                  title: 'webdav.autoplay'.tr(),
                  subtitle: 'webdav.autoplay_sub'.tr(),
                  value: WebDavPrefs.resumeOnLaunch,
                  onChanged: (value) => setState(() => WebDavPrefs.setResumeOnLaunch(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.history_rounded,
                  title: 'webdav.auto_rewind'.tr(),
                  subtitle: 'webdav.auto_rewind_sub'.tr(),
                  value: WebDavPrefs.autoRewind,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoRewind(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.visibility_off_outlined,
                  title: 'webdav.privacy_mode'.tr(),
                  subtitle: 'webdav.privacy_mode_sub'.tr(),
                  value: WebDavPrefs.privacyMode,
                  onChanged: (value) => setState(() => WebDavPrefs.setPrivacyMode(value)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(left: 72), child: Divider(height: 1, color: AppUi.divider(context)));
}
