import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:echoread/business/events/play_position_event.dart';
import 'package:echoread/business/events/play_status_event.dart';
import 'package:echoread/business/player/player_page_launcher.dart';
import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_chapters.dart';
import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/player/playback_router.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

part 'webdav_ui_cover.dart';
part 'webdav_ui_controls.dart';
part 'webdav_ui_mini_player.dart';
part 'webdav_ui_sheets.dart';

/// 界面用的颜色、字号、圆角、文案格式。浅色/深色两套，页面只从这里取色，不自己写死。
///
/// 深色基准来自参考项目截图：近黑背景 `#101115`、表面 `#17181C`、
/// 珊瑚主色 `#FF7A5B`、主色容器 `#4B2824`、深棕轨道 `#492A27`。
class AppUi {
  AppUi._();

  // 形状令牌
  static const double radius = 18; // 卡片
  static const double radiusSmall = 12;
  static const double rowCoverRadius = 10; // 书行 3:4 封面
  static const double sheetRadius = 24; // 底部面板
  static const double buttonRadius = 14;
  static const double navPillRadius = 14; // 底栏选中胶囊
  static const double gutter = 16;

  // 字号令牌
  static const double pageTitleSize = 28;
  static const double playerTitleSize = 24;
  static const double sectionTitleSize = 13.5;
  static const double rowTitleSize = 16;
  static const double rowSubtitleSize = 13;
  static const double statusSize = 13;

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color primary(BuildContext context) =>
      Theme.of(context).colorScheme.primary;

  static Color pageBackground(BuildContext context) =>
      isDark(context) ? AppTheme.darkBackground : AppTheme.lightBackground;

  static Color cardColor(BuildContext context) =>
      isDark(context) ? AppTheme.darkSurface : AppTheme.lightSurface;

  /// 比卡片再深/浅一层：输入框、进度条轨道、底栏未选中胶囊。
  static Color fillColor(BuildContext context) =>
      isDark(context) ? AppTheme.darkSurfaceAlt : const Color(0xFFF0F1F5);

  /// 主色容器：设置/入口行的珊瑚圆角图标块底色。
  static Color primaryContainer(BuildContext context) =>
      Theme.of(context).colorScheme.primaryContainer;

  static Color textPrimary(BuildContext context) =>
      isDark(context) ? AppTheme.darkTextPrimary : AppTheme.lightTextPrimary;

  static Color textSecondary(BuildContext context) => isDark(context)
      ? AppTheme.darkTextSecondary
      : AppTheme.lightTextSecondary;

  static Color textTertiary(BuildContext context) =>
      isDark(context) ? AppTheme.darkTextTertiary : AppTheme.lightTextTertiary;

  static Color divider(BuildContext context) =>
      isDark(context) ? AppTheme.darkDivider : AppTheme.lightDivider;

  /// 播放进度轨道底色。
  static Color seekTrack(BuildContext context) => isDark(context)
      ? AppTheme.darkTrack
      : Theme.of(context).colorScheme.primary.withValues(alpha: 0.18);

  /// 底栏未选中图标/文字。
  static Color navUnselected(BuildContext context) => isDark(context)
      ? AppTheme.darkNavUnselected
      : AppTheme.lightTextSecondary;

  /// 文件夹/目录图标的暖黄色（浅色下加深保证对比度）。
  static Color folderAccent(BuildContext context) =>
      isDark(context) ? const Color(0xFFE0A030) : const Color(0xFFB8791A);

  /// 置顶星标的金色。
  static Color star(BuildContext context) =>
      isDark(context) ? const Color(0xFFFFC53D) : const Color(0xFFE8A33D);

  // 文字样式令牌
  static TextStyle pageTitleStyle(
    BuildContext context, {
    double size = pageTitleSize,
  }) => TextStyle(
    fontSize: size,
    fontWeight: FontWeight.w800,
    color: textPrimary(context),
    height: 1.15,
    letterSpacing: -0.2,
  );

  static TextStyle sectionTitleStyle(BuildContext context) => TextStyle(
    fontSize: sectionTitleSize,
    fontWeight: FontWeight.w700,
    color: primary(context),
  );

  static TextStyle rowTitleStyle(BuildContext context) => TextStyle(
    fontSize: rowTitleSize,
    fontWeight: FontWeight.w600,
    color: textPrimary(context),
  );

  static TextStyle rowSubtitleStyle(BuildContext context) =>
      TextStyle(fontSize: rowSubtitleSize, color: textSecondary(context));

  static TextStyle statusStyle(BuildContext context) => TextStyle(
    fontSize: statusSize,
    fontWeight: FontWeight.w500,
    color: primary(context),
  );

  static Color success(BuildContext context) =>
      isDark(context) ? const Color(0xFF5EE39A) : const Color(0xFF18A957);

  static Color warning(BuildContext context) =>
      isDark(context) ? const Color(0xFFFBC94A) : const Color(0xFFDD8500);

  static Color danger(BuildContext context) =>
      isDark(context) ? const Color(0xFFFF7B72) : const Color(0xFFE5484D);

  /// 某个颜色的半透明底（标签、选中态）。深色下要多给一点，否则在深底上看不出来。
  static Color tint(BuildContext context, Color color, [double alpha = 0.12]) {
    final resolved = isDark(context) ? (alpha * 1.8).clamp(0.0, 1.0) : alpha;
    return color.withValues(alpha: resolved);
  }

  static BoxShadow softShadow([Color color = const Color(0xFF2A2F3A)]) =>
      BoxShadow(
        color: color.withValues(alpha: 0.07),
        blurRadius: 16,
        offset: const Offset(0, 6),
      );

  static BoxDecoration cardDecoration(
    BuildContext context, {
    Color? color,
    double radius = AppUi.radius,
  }) {
    return BoxDecoration(
      color: color ?? cardColor(context),
      borderRadius: BorderRadius.circular(radius),
      boxShadow: isDark(context) ? null : [softShadow()],
    );
  }

  static LinearGradient primaryGradient(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [primary, AppTheme.tint(primary, -0.05)],
    );
  }

  // -------------------------------------------------------------- 文案格式

  /// 不足 1 小时 `mm:ss`，否则 `h:mm:ss`。
  static String formatDuration(Duration duration) {
    final total = math.max(0, duration.inSeconds);
    final hours = total ~/ 3600;
    final minutes = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
    final seconds = (total % 60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }

  static String formatSeconds(double seconds) =>
      formatDuration(Duration(milliseconds: (seconds * 1000).round()));

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb < 1) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  /// `2×` / `1.5×`
  static String formatSpeed(double speed) =>
      speed == speed.roundToDouble() ? '${speed.toInt()}×' : '$speed×';

  // ---------------------------------------------------------------- 按钮

  static ButtonStyle secondaryButton(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return OutlinedButton.styleFrom(
      foregroundColor: primary,
      side: BorderSide(color: primary.withValues(alpha: 0.45)),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    );
  }

  static InputDecoration inputDecoration(
    BuildContext context, {
    required String label,
    String? hint,
    Widget? prefixIcon,
    Widget? suffixIcon,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: scheme.outlineVariant),
    );
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: prefixIcon,
      suffixIcon: suffixIcon,
      isDense: true,
      filled: true,
      fillColor: fillColor(context),
      labelStyle: TextStyle(color: textSecondary(context)),
      floatingLabelStyle: TextStyle(
        color: scheme.primary,
        fontWeight: FontWeight.w600,
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      enabledBorder: border,
      border: border,
      focusedBorder: border.copyWith(
        borderSide: BorderSide(color: scheme.primary, width: 1.6),
      ),
    );
  }
}

/// 超大页面标题：28pt/w800，左对齐；右侧可放操作图标。
///
/// [secondaryLabel] + [onSecondaryTap] 用于书架「书架 / 文件夹」这类文字切换，
/// 选中态用珊瑚色，替代旧的大 segmented 卡片。
class AppPageHeader extends StatelessWidget {
  const AppPageHeader({
    super.key,
    required this.title,
    this.actions,
    this.secondaryLabel,
    this.onSecondaryTap,
    this.padding,
  });

  final String title;
  final List<Widget>? actions;
  final String? secondaryLabel;
  final VoidCallback? onSecondaryTap;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final secondary = secondaryLabel;
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(20, 12, 8, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppUi.pageTitleStyle(context),
            ),
          ),
          if (secondary != null)
            Semantics(
              button: true,
              label: secondary,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onSecondaryTap,
                child: Container(
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  alignment: Alignment.center,
                  child: Text(
                    secondary,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                      color: AppUi.textSecondary(context),
                    ),
                  ),
                ),
              ),
            ),
          const Spacer(),
          ...?actions,
        ],
      ),
    );
  }
}

/// 卡片容器。[onTap] 不为空时带水波纹。
class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.onTap,
    this.color,
    this.radius = AppUi.radius,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final Color? color;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    final resolvedColor = color ?? AppUi.cardColor(context);
    return Padding(
      padding: margin ?? EdgeInsets.zero,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
        ),
        child: Material(
          color: resolvedColor,
          borderRadius: borderRadius,
          clipBehavior: Clip.antiAlias,
          child: onTap == null
              ? Padding(
                  padding: padding ?? const EdgeInsets.all(16),
                  child: child,
                )
              : InkWell(
                  onTap: onTap,
                  child: Padding(
                    padding: padding ?? const EdgeInsets.all(16),
                    child: child,
                  ),
                ),
        ),
      ),
    );
  }
}

/// 分组标题：珊瑚色小标题 + 右侧灰色数量。
class AppSectionTitle extends StatelessWidget {
  const AppSectionTitle(this.title, {super.key, this.trailing, this.action});

  final String title;
  final String? trailing;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppUi.sectionTitleStyle(context),
            ),
          ),
          if (trailing != null)
            Text(
              trailing!,
              style: TextStyle(
                fontSize: 12.5,
                color: AppUi.textTertiary(context),
              ),
            ),
          ?action,
        ],
      ),
    );
  }
}

/// 小标签：彩色字 + 同色浅底。
class AppChip extends StatelessWidget {
  const AppChip(this.text, {super.key, required this.color, this.icon});

  final String text;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final icon = this.icon;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: AppUi.tint(context, color),
        borderRadius: BorderRadius.circular(20),
      ),
      // 图标和字写成一段富文本，而不是「图标 + 文字」横排：字太长时自己换行，
      // 不会把外面的布局撑破。
      child: Text.rich(
        TextSpan(
          children: [
            if (icon != null)
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Icon(icon, size: 13, color: color),
                ),
              ),
            TextSpan(text: text),
          ],
        ),
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

/// 行首的圆角方块图标：参考设置/插件页的珊瑚容器图标块（44pt / 圆角 14）。
class AppIconBox extends StatelessWidget {
  const AppIconBox({
    super.key,
    required this.icon,
    required this.color,
    this.size = 44,
  });

  final IconData icon;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final primary = AppUi.primary(context);
    final isPrimary = color == primary;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: isPrimary
            ? AppUi.primaryContainer(context)
            : AppUi.tint(context, color, 0.18),
        borderRadius: BorderRadius.circular(size * 0.32),
      ),
      child: Icon(icon, size: size * 0.48, color: isPrimary ? primary : color),
    );
  }
}

/// 居中的空状态/错误状态：图标 + 一句话 + 可选按钮。
class AppStateView extends StatelessWidget {
  const AppStateView({
    super.key,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final action = onAction;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: AppUi.primaryContainer(context),
                borderRadius: BorderRadius.circular(24),
              ),
              child: Icon(icon, size: 34, color: primary),
            ),
            const SizedBox(height: 18),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                height: 1.5,
                color: AppUi.textSecondary(context),
              ),
            ),
            if (action != null && actionLabel != null) ...[
              const SizedBox(height: 20),
              OutlinedButton(
                style: AppUi.secondaryButton(context),
                onPressed: action,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 统一加载指示器：尺寸与线宽走同一套 token，避免各页 14/16/18/26 规格乱跳。
class AppLoadingIndicator extends StatelessWidget {
  const AppLoadingIndicator({
    super.key,
    this.size = 24,
    this.strokeWidth = 2.4,
    this.color,
  });

  final double size;
  final double strokeWidth;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CircularProgressIndicator(strokeWidth: strokeWidth, color: color),
    );
  }
}

class AppSheetHeader extends StatelessWidget {
  const AppSheetHeader(this.title, {super.key, this.subtitle});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w700,
              color: AppUi.textPrimary(context),
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: AppUi.textSecondary(context),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class AppSheetAction {
  const AppSheetAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 不传就是主题色。
  final Color? color;
}

/// 操作菜单（长按书、文件夹时弹）。
Future<void> showAppActionSheet(
  BuildContext context, {
  String? title,
  required List<AppSheetAction> actions,
}) {
  return showAppSheet<void>(
    context,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (title != null) AppSheetHeader(title),
            for (final action in actions)
              ListTile(
                leading: Icon(action.icon, color: action.color),
                title: Text(
                  action.label,
                  style: TextStyle(
                    fontSize: 15,
                    color: action.color ?? AppUi.textPrimary(sheetContext),
                  ),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  action.onTap();
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}

/// 主色渐变按钮。
class AppGradientButton extends StatelessWidget {
  const AppGradientButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.expand = true,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;

  /// 占满一行；false 时按内容宽度。
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final onPrimary = scheme.onPrimary;
    const radius = AppUi.buttonRadius;
    final enabled = onTap != null;
    final button = Material(
      // 禁用态也要看得出来（比如配置页保存/测试中按钮不可点），不然颜色照旧亮着。
      color: enabled ? scheme.primary : scheme.primary.withValues(alpha: 0.4),
      borderRadius: BorderRadius.circular(radius),
      child: InkWell(
        borderRadius: BorderRadius.circular(radius),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 50),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
            child: Row(
              mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 20, color: onPrimary),
                  const SizedBox(width: 8),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: onPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return expand ? SizedBox(width: double.infinity, child: button) : button;
  }
}

/// 设置行：图标 + 标题/副标题 + 开关。点整行也能切换。
class AppSwitchRow extends StatelessWidget {
  const AppSwitchRow({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  /// 不传就是主题色。
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => onChanged(!value),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Row(
            children: [
              _leading(
                context,
                icon,
                iconColor ?? Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 12),
              Expanded(child: _titleBlock(context, title, subtitle)),
              Switch(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

/// 设置行：图标 + 标题/副标题 + 箭头（或右侧文字）。
class AppNavRow extends StatelessWidget {
  const AppNavRow({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.trailingText,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final String? trailingText;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final text = trailingText;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(
            children: [
              _leading(
                context,
                icon,
                iconColor ?? Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 12),
              Expanded(child: _titleBlock(context, title, subtitle)),
              const SizedBox(width: 8),
              if (text != null)
                Text(
                  text,
                  style: TextStyle(
                    fontSize: 14,
                    color: AppUi.textSecondary(context),
                  ),
                ),
              Icon(
                Icons.chevron_right_rounded,
                color: AppUi.textTertiary(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _titleBlock(BuildContext context, String title, String? subtitle) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: AppUi.textPrimary(context),
        ),
      ),
      if (subtitle != null) ...[
        const SizedBox(height: 2),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            height: 1.35,
            color: AppUi.textSecondary(context),
          ),
        ),
      ],
    ],
  );
}

Widget _leading(BuildContext context, IconData icon, Color color) =>
    AppIconBox(icon: icon, color: color, size: 44);
