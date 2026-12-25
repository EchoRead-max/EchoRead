import 'package:flutter/material.dart';

class DialogUtils {
  const DialogUtils._();

  static Future<bool?> showConfirmDialog({
    required BuildContext context,
    Widget? title,
    required Widget content,
    required String cancelText,
    required String confirmText,
    Color? confirmColor,
  }) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;
    final actionColor = confirmColor ?? primary;
    final onAction = ThemeData.estimateBrightnessForColor(actionColor) == Brightness.dark
        ? Colors.white
        : const Color(0xFF15171D);
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        // 参考风格：表面色 + 16 圆角 + 珊瑚主操作，去掉描边与色调叠加。
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        backgroundColor: theme.colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        titlePadding: title == null ? null : const EdgeInsets.fromLTRB(20, 18, 20, 8),
        contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
        actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        title: title,
        content: content,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            style: TextButton.styleFrom(
              foregroundColor: theme.textTheme.bodyMedium?.color?.withValues(alpha: 0.7),
            ),
            child: Text(cancelText),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: actionColor,
              foregroundColor: onAction,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
            ),
            child: Text(confirmText),
          ),
        ],
      ),
    );
  }
}
