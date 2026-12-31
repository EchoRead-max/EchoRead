import 'dart:async';

import 'package:echoread/business/utils/app_locale.dart';
import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

Future<void> _applyAppLocale(BuildContext easyContext, BuildContext sheetContext, Locale locale) async {
  await easyContext.setLocale(locale);
  SPUtils.saveAppLanguage(AppLocale.toTag(locale));
  Get.updateLocale(locale);
  if (sheetContext.mounted) Navigator.of(sheetContext).pop();
}

/// 界面语言选择面板。
void showAppLanguageSheet(BuildContext context) {
  final selected = context.locale;
  unawaited(showAppSheet<void>(
    context,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetHeader('settings.choose_language'.tr(), subtitle: 'settings.language_subtitle'.tr()),
          _AppOptionRow(
            label: 'settings.chinese'.tr(),
            selected: AppLocale.isChinese(selected),
            onTap: () => _applyAppLocale(context, sheetContext, AppLocale.zhCN),
          ),
          _AppOptionRow(
            label: 'settings.english'.tr(),
            selected: !AppLocale.isChinese(selected),
            onTap: () => _applyAppLocale(context, sheetContext, AppLocale.enUS),
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  ));
}

/// 主题色选择面板。
void showAppThemeColorSheet(BuildContext context) {
  final current = AppTheme.currentColor.value.toARGB32();
  unawaited(showAppSheet<void>(
    context,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSheetHeader('settings.choose_theme'.tr(), subtitle: 'settings.theme_subtitle'.tr()),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final option in AppTheme.presets)
                  _ThemeSwatch(
                    option: option,
                    selected: option.color.toARGB32() == current,
                    onTap: () {
                      AppTheme.setThemeColor(option.color);
                      Navigator.of(sheetContext).pop();
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  ));
}

class _AppOptionRow extends StatelessWidget {
  const _AppOptionRow({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      title: Text(label, style: TextStyle(fontSize: 15, color: AppUi.textPrimary(context))),
      trailing: selected ? Icon(Icons.check_circle_rounded, color: primary) : null,
      onTap: onTap,
    );
  }
}

class _ThemeSwatch extends StatelessWidget {
  const _ThemeSwatch({required this.option, required this.selected, required this.onTap});

  final AppThemeOption option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final checkColor = ThemeData.estimateBrightnessForColor(option.color) == Brightness.dark
        ? Colors.white
        : AppTheme.onPrimaryInk;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 100,
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 10),
        decoration: BoxDecoration(
          color: selected ? AppUi.tint(context, option.color, 0.18) : AppUi.fillColor(context),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: selected ? option.color : Colors.transparent, width: 2),
        ),
        child: Column(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: option.color,
                shape: BoxShape.circle,
                boxShadow: AppUi.isDark(context) ? null : [BoxShadow(color: option.color.withValues(alpha: 0.35), blurRadius: 10)],
              ),
              child: selected ? Icon(Icons.check, size: 18, color: checkColor) : null,
            ),
            const SizedBox(height: 8),
            Text(
              option.key.tr(),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? AppUi.textPrimary(context) : AppUi.textSecondary(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
