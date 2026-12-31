import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:echoread/business/widgets/app_appearance_sheets.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「外观与语言」子页：主题色、深色模式、语言。
/// 逻辑自旧版 `webdav_config_page.dart` 迁移，复用全局外观组件。
class WebDavSettingsAppearancePage extends StatelessWidget {
  const WebDavSettingsAppearancePage({super.key});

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
        title: Text('webdav.appearance_page_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppNavRow(
                  icon: Icons.palette_outlined,
                  title: 'settings.theme'.tr(),
                  subtitle: 'settings.theme_subtitle'.tr(),
                  onTap: () => showAppThemeColorSheet(context),
                ),
                _divider(context),
                ValueListenableBuilder<bool>(
                  valueListenable: AppTheme.isDarkMode,
                  builder: (context, dark, _) => AppSwitchRow(
                    icon: Icons.dark_mode_outlined,
                    title: 'settings.dark_mode'.tr(),
                    subtitle: 'settings.dark_mode_subtitle'.tr(),
                    value: dark,
                    onChanged: (value) => AppTheme.setDarkMode(value),
                  ),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.language_outlined,
                  title: 'settings.language'.tr(),
                  subtitle: 'settings.language_subtitle'.tr(),
                  onTap: () => showAppLanguageSheet(context),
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
