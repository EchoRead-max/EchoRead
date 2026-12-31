import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import 'sp_utils.dart';

class AppThemeOption {
  const AppThemeOption({required this.key, required this.color});

  final String key;
  final Color color;
}

/// 主题与参考色板。深色基准取自参考项目截图：
/// 近黑背景、分层表面、珊瑚主色、珊瑚容器、三级文字、深棕进度轨道。
/// 浅色按同一层级关系推导，保证文字对比度与卡片层次。
class AppTheme {
  AppTheme._();

  // ------------------------------------------------------------ 参考色板
  static const Color darkBackground = Color(0xFF101115);
  static const Color darkSurface = Color(0xFF17181C);
  static const Color darkSurfaceAlt = Color(0xFF202127);
  static const Color darkPrimary = Color(0xFFFF7A5B);
  static const Color darkPrimaryContainer = Color(0xFF4B2824);
  static const Color darkTextPrimary = Color(0xFFE8E9ED);
  static const Color darkTextSecondary = Color(0xFF8F8F97);
  // WCAG AA 达标（对 #101115 ≈4.9:1，且仍低于 secondary 5.88 保持层级）。
  static const Color darkTextTertiary = Color(0xFF7E828C);
  static const Color darkDivider = Color(0xFF24252B);
  static const Color darkTrack = Color(0xFF492A27);
  static const Color darkNavUnselected = Color(0xFF9EA0AC);

  static const Color lightBackground = Color(0xFFF5F6F8);
  static const Color lightSurface = Color(0xFFFFFFFF);
  static const Color lightTextPrimary = Color(0xFF17181E);
  static const Color lightTextSecondary = Color(0xFF6B707A);
  // WCAG AA 达标（对 #F5F6F8 ≈4.51:1，仍低于 secondary 4.6 保持层级）。
  static const Color lightTextTertiary = Color(0xFF6B7280);
  static const Color lightDivider = Color(0xFFECEEF3);
  static const Color lightPrimaryContainer = Color(0xFFFCE2DB);

  /// 深墨色：浅色主色（珊瑚）上做文字按钮时保证对比度。
  static const Color onPrimaryInk = Color(0xFF1B1110);

  static const Color defaultColor = Color(0xFFFF6B57);

  static const List<AppThemeOption> presets = [
    AppThemeOption(key: 'settings.theme_coral', color: Color(0xFFFF6B57)),
    AppThemeOption(key: 'settings.theme_orange', color: Color(0xFFFFB747)),
    AppThemeOption(key: 'settings.theme_blue', color: Color(0xFF3B82F6)),
    AppThemeOption(key: 'settings.theme_green', color: Color(0xFF22C55E)),
    AppThemeOption(key: 'settings.theme_purple', color: Color(0xFFA855F7)),
    AppThemeOption(key: 'settings.theme_teal', color: Color(0xFF14B8A6)),
    AppThemeOption(key: 'settings.theme_pink', color: Color(0xFFEC4899)),
    AppThemeOption(key: 'settings.theme_indigo', color: Color(0xFF6366F1)),
    AppThemeOption(key: 'settings.theme_cyan', color: Color(0xFF06B6D4)),
    AppThemeOption(key: 'settings.theme_amber', color: Color(0xFFF59E0B)),
    AppThemeOption(key: 'settings.theme_red', color: Color(0xFFEF4444)),
    AppThemeOption(key: 'settings.theme_lime', color: Color(0xFF84CC16)),
  ];

  static final ValueNotifier<Color> currentColor = ValueNotifier<Color>(defaultColor);

  /// 深色模式开关。和主题色一样，只换 builder 里嵌套的 Theme，不重建 GetMaterialApp。
  static final ValueNotifier<bool> isDarkMode = ValueNotifier<bool>(false);

  static void initFromPrefs() {
    final saved = SPUtils.getAppThemeColor();
    if (saved == null) {
      currentColor.value = defaultColor;
    } else {
      currentColor.value = Color(saved);
    }
    isDarkMode.value = SPUtils.getDarkMode();
  }

  static void setThemeColor(Color color, {bool persist = true}) {
    currentColor.value = color;
    if (persist) {
      SPUtils.saveAppThemeColor(color.toARGB32());
    }
  }

  static void setDarkMode(bool dark, {bool persist = true}) {
    isDarkMode.value = dark;
    if (persist) {
      SPUtils.saveAppDarkMode(dark);
    }
  }

  /// 深色主色：默认珊瑚取参考实测值 `#FF7A5B`，其余预设不再额外提亮。
  static Color resolveDarkPrimary(Color seedColor) =>
      seedColor == defaultColor ? darkPrimary : seedColor;

  static const String _fontFamily = 'AlibabaPuHuiTiSC';

  /// 浅色主题：白色分层表面 + 珊瑚主色，文字用深墨保证对比度。
  static ThemeData buildTheme(Color seedColor) {
    final baseScheme = ColorScheme.fromSeed(seedColor: seedColor);
    final scheme = baseScheme.copyWith(
      primary: seedColor,
      onPrimary: onPrimaryInk,
      primaryContainer: lightPrimaryContainer,
      onPrimaryContainer: const Color(0xFF5B1F14),
      surface: lightSurface,
      onSurface: lightTextPrimary,
      onSurfaceVariant: lightTextSecondary,
      outlineVariant: lightDivider,
    );
    return ThemeData(
      colorScheme: scheme,
      primaryColor: seedColor,
      useMaterial3: true,
      brightness: Brightness.light,
      fontFamily: _fontFamily,
      scaffoldBackgroundColor: lightBackground,
      canvasColor: lightSurface,
      dividerColor: lightDivider,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: lightTextPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: const TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          color: lightTextPrimary,
          fontFamily: _fontFamily,
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: lightSurface,
        modalBackgroundColor: lightSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        modalElevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: lightSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? Colors.white : Colors.white,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? scheme.primary : const Color(0xFFD7D9E0),
        ),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      dividerTheme: const DividerThemeData(color: lightDivider, thickness: 1, space: 1),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: const Color(0xFF2A2D33),
        contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13.5, fontFamily: _fontFamily),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      iconTheme: const IconThemeData(color: lightTextPrimary),
      pageTransitionsTheme: resolvePageTransitionsTheme(),
    );
  }

  /// 深色主题：近黑背景 + 珊瑚主色；文字按钮用深墨，图标按钮由组件显式用白色。
  static ThemeData buildDarkTheme(Color seedColor) {
    final primary = resolveDarkPrimary(seedColor);
    final baseScheme = ColorScheme.fromSeed(seedColor: primary, brightness: Brightness.dark);
    final scheme = baseScheme.copyWith(
      primary: primary,
      onPrimary: onPrimaryInk,
      primaryContainer: darkPrimaryContainer,
      onPrimaryContainer: const Color(0xFFFFD9CF),
      surface: darkSurface,
      onSurface: darkTextPrimary,
      onSurfaceVariant: darkTextSecondary,
      outlineVariant: darkDivider,
    );
    return ThemeData(
      colorScheme: scheme,
      primaryColor: primary,
      useMaterial3: true,
      brightness: Brightness.dark,
      fontFamily: _fontFamily,
      scaffoldBackgroundColor: darkBackground,
      canvasColor: darkSurface,
      dividerColor: darkDivider,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: darkTextPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: const TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w700,
          color: darkTextPrimary,
          fontFamily: _fontFamily,
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: darkSurface,
        modalBackgroundColor: darkSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        modalElevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: darkSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? Colors.white : const Color(0xFFB9BAC3),
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected) ? primary : const Color(0xFF33343B),
        ),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      dividerTheme: const DividerThemeData(color: darkDivider, thickness: 1, space: 1),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: const Color(0xFF26272E),
        contentTextStyle: const TextStyle(color: darkTextPrimary, fontSize: 13.5, fontFamily: _fontFamily),
        behavior: SnackBarBehavior.floating,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      iconTheme: const IconThemeData(color: darkTextPrimary),
      pageTransitionsTheme: resolvePageTransitionsTheme(),
    );
  }

  // 静态工具方法：传入 原始颜色、提亮幅度，返回提亮后的新颜色
  static Color tint(Color color, double amount) {
    final hsl = HSLColor.fromColor(color);
    final next = hsl.withLightness((hsl.lightness + amount).clamp(0.0, 1.0));
    return next.toColor();
  }

  /// Android 统一走轻快的淡入+上滑转场；iOS 保留系统默认（Cupertino 原生转场与右滑返回手势）。
  /// 3.50 的 material.dart 垫片已不导出 CupertinoPageTransitionsBuilder，故 iOS 不显式指定 builder。
  static const PageTransitionsTheme _androidPageTransitionsTheme = PageTransitionsTheme(
    builders: {
      TargetPlatform.android: _FadeUpTransitionsBuilder(),
    },
  );

  /// iOS 用默认转场；Android 用自定义淡入+上滑。
  static PageTransitionsTheme resolvePageTransitionsTheme() =>
      Platform.isIOS ? const PageTransitionsTheme() : _androidPageTransitionsTheme;
}

class _FadeUpTransitionsBuilder extends PageTransitionsBuilder {
  const _FadeUpTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween<Offset>(begin: const Offset(0, 0.02), end: Offset.zero).animate(curved),
        child: child,
      ),
    );
  }
}
