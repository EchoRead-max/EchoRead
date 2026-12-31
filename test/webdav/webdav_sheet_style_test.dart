import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/dialog_utils.dart';
import 'package:echoread/business/utils/toast_utils.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 弹层/对话框/Toast 的统一风格：表面色、24/16 圆角、19pt 面板标题、珊瑚主操作、Toast 12 圆角。
void main() {
  Widget wrap({required Widget child}) {
    return MaterialApp(
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      home: Scaffold(body: Center(child: child)),
    );
  }

  testWidgets('底部面板：深色表面 + 顶部 24 圆角 + 19pt 标题', (tester) async {
    await tester.pumpWidget(wrap(
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () => showAppSheet<void>(
            context,
            builder: (_) => const SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [AppSheetHeader('测试面板')],
              ),
            ),
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final sheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
    expect(sheet.backgroundColor, AppTheme.darkSurface);
    final shape = sheet.shape! as RoundedRectangleBorder;
    expect(shape.borderRadius, const BorderRadius.vertical(top: Radius.circular(24)));

    final title = tester.widget<Text>(find.text('测试面板'));
    expect(title.style?.fontSize, 19);
    expect(title.style?.fontWeight, FontWeight.w700);
  });

  testWidgets('确认对话框：16 圆角表面 + 珊瑚主按钮', (tester) async {
    await tester.pumpWidget(wrap(
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () => DialogUtils.showConfirmDialog(
            context: context,
            content: const Text('确定要执行吗？'),
            cancelText: '取消',
            confirmText: '确定',
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
    final shape = dialog.shape! as RoundedRectangleBorder;
    expect(shape.borderRadius, BorderRadius.circular(16));
    expect(dialog.backgroundColor, AppTheme.darkSurface);

    final scheme = Theme.of(tester.element(find.byType(AlertDialog))).colorScheme;
    final confirm = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(confirm.style?.backgroundColor?.resolve({}), scheme.primary);
  });

  testWidgets('Toast：圆角 12 的珊瑚成功提示', (tester) async {
    await tester.pumpWidget(wrap(
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () => ToastUtils.showSuccess(context, '已保存'),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final toastBoxes = tester
        .widgetList<Container>(find.ancestor(of: find.text('已保存'), matching: find.byType(Container)))
        .where((container) => container.decoration is ShapeDecoration)
        .toList();
    expect(toastBoxes, isNotEmpty);
    final decoration = toastBoxes.first.decoration! as ShapeDecoration;
    final scheme = Theme.of(tester.element(find.text('已保存'))).colorScheme;
    expect(decoration.color, scheme.primary);
    final shape = decoration.shape as RoundedRectangleBorder;
    expect(shape.borderRadius, BorderRadius.circular(12));

    // 让 2 秒的 Toast 计时与淡出动画走完，避免测试收尾报未结束定时器。
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 1));
  });
}
