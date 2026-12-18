import 'package:echoread/business/utils/app_theme.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_settings_appearance_page.dart';
import 'package:echoread/business/webdav/webdav_settings_network_page.dart';
import 'package:echoread/business/webdav/webdav_settings_root_page.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 设置体系视觉结构：根页分组卡片、珊瑚图标块行、嵌入无返回箭头、珊瑚开关。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  Widget wrap(Widget home) {
    return MaterialApp(
      theme: AppTheme.buildDarkTheme(AppTheme.defaultColor),
      home: home,
    );
  }

  testWidgets('设置根页：超大标题、三个分组卡片、7 个珊瑚图标块入口、嵌入无返回箭头', (tester) async {
    await tester.pumpWidget(wrap(const WebDavSettingsPage(embedded: true)));
    await tester.pump();

    expect(find.text('webdav.settings_title'), findsOneWidget);
    expect(find.byType(AppNavRow), findsNWidgets(7));
    expect(find.byType(AppCard), findsNWidgets(3));
    expect(find.byType(AppIconBox), findsNWidgets(7));

    final iconBox = tester.getSize(find.byType(AppIconBox).first);
    expect(iconBox.width, 44);
    expect(iconBox.height, 44);

    // 嵌入主壳：不显示返回箭头。
    expect(find.byType(BackButton), findsNothing);
    expect(find.byIcon(Icons.arrow_back), findsNothing);

    // 入口顺序保持：服务器连接在最前、重复检查在最后。
    final titles = tester.widgetList<AppNavRow>(find.byType(AppNavRow)).map((row) => row.title).toList();
    expect(titles.first, 'webdav.server_page_title');
    expect(titles.last, 'webdav.duplicates_check');
  });

  testWidgets('外观子页：主题色/深色/语言三行, 深色开关使用珊瑚轨道', (tester) async {
    await tester.pumpWidget(wrap(const WebDavSettingsAppearancePage()));
    await tester.pump();

    expect(find.byType(AppNavRow), findsNWidgets(2));
    expect(find.byType(AppSwitchRow), findsOneWidget);

    final scheme = Theme.of(tester.element(find.byType(AppSwitchRow))).colorScheme;
    final switchTheme = Theme.of(tester.element(find.byType(AppSwitchRow))).switchTheme;
    expect(
      switchTheme.trackColor?.resolve(const {WidgetState.selected}),
      scheme.primary,
    );
  });

  testWidgets('网络子页：状态卡 + 三个开关，开关为珊瑚轨道', (tester) async {
    await tester.pumpWidget(wrap(const WebDavSettingsNetworkPage()));
    await tester.pump();

    expect(find.byType(AppSwitchRow), findsNWidgets(3));
    expect(find.byType(Switch), findsNWidgets(3));
    final scheme = Theme.of(tester.element(find.byType(Switch).first)).colorScheme;
    final track = Theme.of(tester.element(find.byType(Switch).first))
        .switchTheme
        .trackColor
        ?.resolve(const {WidgetState.selected});
    expect(track, scheme.primary);
  });
}
