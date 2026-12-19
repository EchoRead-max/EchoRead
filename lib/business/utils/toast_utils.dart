import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_styled_toast/flutter_styled_toast.dart';

class ToastUtils {
  /// 测试用：关掉 toast，避免全局 overlay/timer 跨用例污染。
  @visibleForTesting
  static bool enabled = true;

  /// 清掉当前所有 toast（测试收尾/页面销毁时避免残留 overlay）。
  static void dismissAll() => dismissAllToast();

  /// 显示成功提示
  static const double _radius = 12;
  static const EdgeInsets _textPadding = EdgeInsets.symmetric(horizontal: 18, vertical: 11);

  static void showSuccess(BuildContext context, String message) {
    if (!enabled) return;
    final scheme = Theme.of(context).colorScheme;
    showToast(
      message,
      context: context,
      animation: StyledToastAnimation.scale,
      reverseAnimation: StyledToastAnimation.fade,
      position: StyledToastPosition.bottom,
      duration: const Duration(seconds: 2),
      backgroundColor: scheme.primary,
      textStyle: TextStyle(color: scheme.onPrimary, fontSize: 14, fontWeight: FontWeight.w500),
      textPadding: _textPadding,
      borderRadius: BorderRadius.circular(_radius),
    );
  }

  /// 显示错误提示
  static void showError(BuildContext context, String message) {
    if (!enabled) return;
    final error = Theme.of(context).colorScheme.error;
    showToast(
      message,
      context: context,
      animation: StyledToastAnimation.scale,
      reverseAnimation: StyledToastAnimation.fade,
      position: StyledToastPosition.bottom,
      duration: const Duration(seconds: 2),
      backgroundColor: error,
      textStyle: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w500),
      textPadding: _textPadding,
      borderRadius: BorderRadius.circular(_radius),
    );
  }

  /// 显示信息提示
  static void showInfo(BuildContext context, String message) {
    if (!enabled) return;
    final scheme = Theme.of(context).colorScheme;
    showToast(
      message,
      context: context,
      animation: StyledToastAnimation.scale,
      reverseAnimation: StyledToastAnimation.fade,
      position: StyledToastPosition.bottom,
      duration: const Duration(seconds: 2),
      backgroundColor: scheme.surfaceContainerHigh,
      textStyle: TextStyle(color: scheme.onSurface, fontSize: 14, fontWeight: FontWeight.w500),
      textPadding: _textPadding,
      borderRadius: BorderRadius.circular(_radius),
    );
  }
}