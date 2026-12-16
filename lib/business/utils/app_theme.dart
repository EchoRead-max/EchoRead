import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import 'sp_utils.dart';

class AppThemeOption {
  const AppThemeOption({required this.key, required this.color});

  final String key;
  final Color color;
}

class AppTheme {
  AppTheme._();

  static const Color defaultColor = Color(0xFFFFB747);

  static const List<AppThemeOption> presets = [
    AppThemeOption(key: 'settings.theme_orange', color: Color(0xFFFFB747)),
    AppThemeOption(key: 'settings.theme_blue', color: Color(0xFF3B82F6)),
    AppThemeOption(key: 'settings.theme_green', color: Color(0xFF22C55E)),
    AppThemeOption(key: 'settings.theme_purple', color: Color(0xFFA855F7)),
    AppThemeOption(key: 'settings.theme_teal', color: Color(0xFF14B8A6)),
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

  static ThemeData buildTheme(Color seedColor) {
    // 1. 生成基础配色方案
    final baseScheme = ColorScheme.fromSeed(seedColor: seedColor);
    // 2. 🔥 强制覆盖 primary 为【你原来的色值】，永不改变
    final scheme = baseScheme.copyWith(
      primary: seedColor, // 核心：锁定主色=你传入的原始颜色
      onPrimary: Colors.white, // 主色上的文字/图标颜色（适配浅色主色）
    );
    return ThemeData(
      colorScheme: scheme,
      primaryColor: seedColor,
      useMaterial3: true,
      brightness: Brightness.light,
      fontFamily: "AlibabaPuHuiTiSC",
      pageTransitionsTheme: resolvePageTransitionsTheme(),
    );
  }

  /// 深色主题。主色提亮一些以在深色背景上保持可读，按钮上的文字换成深色。
  static ThemeData buildDarkTheme(Color seedColor) {
    final scheme = ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.dark).copyWith(
      primary: tint(seedColor, 0.12),
      onPrimary: const Color(0xFF15171D),
    );
    return ThemeData(
      colorScheme: scheme,
      primaryColor: scheme.primary,
      useMaterial3: true,
      brightness: Brightness.dark,
      fontFamily: "AlibabaPuHuiTiSC",
      scaffoldBackgroundColor: const Color(0xFF0F1115),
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
