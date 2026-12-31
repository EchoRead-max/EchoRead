import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_history_page.dart';
import 'package:echoread/business/webdav/webdav_home_gate.dart';
import 'package:echoread/business/webdav/webdav_library_page.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_stats_page.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Trans;
import 'package:shared_preferences/shared_preferences.dart';

/// 播放历史页、收听统计页、书库入口：能渲染、能切换、手机宽度下不溢出。
///
/// 测试环境没加载翻译，界面文字显示的是键名（如 webdav.stats_title），断言按键名来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var clock = DateTime.now();

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': '127.0.0.1',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': true,
      }),
      'webdav_shelf': jsonEncode({
        'at': '2026-12-12T10:00:00.000',
        'top': {'/dav': 'book'},
        'books': [
          {'p': '/dav/A测试书_某人_某主播_多人_完结', 'n': 'A测试书_某人_某主播_多人_完结', 's': 'A测试书_某人_某主播_多人_完结'},
        ],
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    // 「正在听的这一段」是进程级的，用例之间别串。
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    WebDavListenLog.useTimer = false;
    clock = DateTime.now();
    WebDavListenLog.now = () => clock;
  });

  final config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: true,
  );

  MediaItem item(String bookPath, String filePath) => MediaItem(
        id: 'webdav_${bookPath}_$filePath',
        title: '第1集',
        album: '书',
        extras: {
          'sourceType': WebDavPlayback.sourceType,
          'webdavBookPath': bookPath,
          'webdavBookName': 'A测试书_某人_某主播_多人_完结',
          'webdavFileIndex': 0,
          'webdavFilePath': filePath,
        },
      );

  /// 让「某天 20:00 开始听了 minutes 分钟」进记录（时钟可控）。
  void listenOn(DateTime day, String bookPath, int minutes) {
    final realNow = DateTime.now();
    clock = DateTime(day.year, day.month, day.day, 20);
    WebDavListenLog.onPlayerState(true, item(bookPath, 'a.mp3'));
    clock = clock.add(Duration(minutes: minutes));
    WebDavListenLog.onPlayerState(false, item(bookPath, 'a.mp3'));
    clock = realNow;
  }

  /// 日历上的日期格（按钮一类的控件里也有不透明的手势层，按专门的键找才数得准）。
  Finder dayCell(DateTime day) => find.byKey(ValueKey<String>('stats-day-${WebDavListenLog.dayKey(day)}'));

  /// 这个月的日历要几行（最后一行全是下个月日期的行不画）。
  final Finder cells = find.byWidgetPredicate(
    (widget) => widget.key is ValueKey<String> && (widget.key as ValueKey<String>).value.startsWith('stats-day-'),
  );

  int weeksIn(DateTime month) {
    final first = DateTime(month.year, month.month, 1);
    final days = DateTime(month.year, month.month + 1, 0).day;
    return ((first.weekday - 1 + days - 1) ~/ 7) + 1;
  }

  /// 把布局报错（溢出之类）的详情留下来：takeException() 只给一句话，看不到是哪一行。
  List<String> captureLayoutErrors() {
    final reports = <String>[];
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      reports.add(details.toString());
      previous?.call(details);
    };
    addTearDown(() => FlutterError.onError = previous);
    return reports;
  }

  /// 报错详情里「出错的控件是哪个、在哪一行」。
  String causeOf(List<String> reports) => reports
      .expand((report) => const LineSplitter().convert(report))
      .where((line) => line.contains('error-causing widget') || line.contains('file:///'))
      .join(' | ');

  void usePhoneSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(1290, 2796);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = FakeViewPadding(top: 59 * 3, bottom: 34 * 3);
    addTearDown(tester.view.reset);
  }

  group('收听统计页', () {
    testWidgets('默认日模式：显示当月日历、今天的合计和书目；切到周/月/年不报错', (tester) async {
      final today = DateTime.now();
      listenOn(today, '/b1', 45);
      listenOn(today, '/b2', 15);
      listenOn(today.subtract(const Duration(days: 1)), '/b1', 30);

      await tester.pumpWidget(GetMaterialApp(home: const WebDavStatsPage()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('webdav.stats_title'), findsOneWidget);
      expect(find.text('webdav.stats_range_day'), findsOneWidget);
      // 日历格子：一天一格，最后一行全是下个月日期的行不画。
      expect(cells, findsNWidgets(weeksIn(today) * 7));
      expect(find.text('${today.day}'), findsWidgets);
      // 测试窗口只有 600 高，书目在屏幕下面：连滚出去的一起找。
      expect(find.text('webdav.stats_top_books', skipOffstage: false), findsOneWidget);

      for (final range in ['week', 'month', 'year']) {
        await tester.tap(find.text('webdav.stats_range_$range'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull, reason: '切到 $range 不该报错');
      }
      // 年模式是 12 个月的格子（上面的月份大格子一份，下面的十二根柱子一份）
      expect(find.text('webdav.month_name_12', skipOffstage: false), findsWidgets);
      expect(find.text('webdav.month_name_1', skipOffstage: false), findsWidgets);
      // 再切回日模式
      await tester.tap(find.text('webdav.stats_range_day'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('webdav.stats_range_day'), findsOneWidget);
      expect(dayCell(today), findsOneWidget);
      expect(cells, findsNWidgets(weeksIn(today) * 7));
    });

    testWidgets('点日历上的另一天：合计跟着换到那一天；「回到今天」换回来', (tester) async {
      await tester.pumpWidget(GetMaterialApp(home: const WebDavStatsPage()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 测试环境没有加载翻译，日期按默认的英文格式显示。
      final dates = DefaultMaterialLocalizations();
      final today = DateTime.now();
      // 同一周里隔两天的那个日子：和今天在同一行，不用滚动就能点到。
      final other = today.add(Duration(days: today.weekday <= 4 ? 2 : -2));
      String titleOf(DateTime day) => dates.formatFullDate(DateTime(day.year, day.month, day.day));
      expect(find.text(titleOf(today)), findsOneWidget);

      // 日历可能在首屏下面（不同机型/字号会差几像素）：先滚进来再点，
      // 不再依赖「同一周一定在首屏可见」这种脆弱假设。
      await tester.ensureVisible(dayCell(other));
      await tester.pump();
      await tester.tap(dayCell(other));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      // 日期标题在列表顶部：滚到日历后它会被 ListView 回收，先滚回去再核对。
      await tester.drag(find.byType(ListView), const Offset(0, 2000));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(titleOf(other)), findsOneWidget);

      // 「回到今天」在日历最下面，先滚进来。
      await tester.ensureVisible(find.text('webdav.stats_back_today'));
      await tester.pump();
      await tester.tap(find.text('webdav.stats_back_today'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 合计卡片在上面，滚回去再核对。
      await tester.drag(find.byType(ListView), const Offset(0, 2000));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(titleOf(today)), findsOneWidget);
    });

    testWidgets('手机宽度（430pt）下四种模式都不溢出', (tester) async {
      usePhoneSize(tester);
      final layoutErrors = captureLayoutErrors();
      final today = DateTime.now();
      listenOn(today, '/b1', 90);
      await tester.pumpWidget(GetMaterialApp(home: const WebDavStatsPage()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (final range in ['day', 'week', 'month', 'year']) {
        await tester.tap(find.text('webdav.stats_range_$range'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull, reason: '$range 模式在手机宽度下溢出: ${causeOf(layoutErrors)}');
      }
    });

    testWidgets('一条记录都没有：照常显示日历和「暂无记录」', (tester) async {
      await tester.pumpWidget(GetMaterialApp(home: const WebDavStatsPage()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('webdav.stats_none', skipOffstage: false), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  group('播放历史页', () {
    testWidgets('按天分组列出，每行有「接着听」；左滑删除；清空后显示空状态', (tester) async {
      final now = DateTime.now();
      // 新的在前：今天一条、昨天一条。recordPlay 用的是可控时钟，按时间先后各记一条。
      // 今天那条就记在此刻、昨天那条记在昨天凌晨：不管测试几点跑都不会跨错天。
      for (final (path, at) in [
        ('/yesterday1', DateTime(now.year, now.month, now.day).subtract(const Duration(hours: 2))),
        ('/today1', now),
      ]) {
        clock = at;
        WebDavListenLog.recordPlay(bookPath: path, bookName: 'A测试书_某人_某主播_多人_完结', title: '第1集', filePath: 'a.mp3');
      }
      clock = now;

      await tester.pumpWidget(GetMaterialApp(home: WebDavHistoryPage(config: config)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('webdav.history_title'), findsOneWidget);
      expect(find.text('webdav.today'), findsOneWidget);
      expect(find.text('webdav.yesterday'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNWidgets(2));
      // 书名用的是文件夹名里认出来的
      expect(find.text('测试书'), findsNWidgets(2));

      // 左滑删掉第一行
      await tester.drag(find.byType(Dismissible).first, const Offset(-800, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

      // 清空
      await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('webdav.confirm'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('webdav.history_empty'), findsOneWidget);
      // 两回提示（删除、已清空）各自的 2 秒定时器和淡出动画走完，免得测试收尾报「有定时器没结束」。
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有记录时显示空状态', (tester) async {
      await tester.pumpWidget(GetMaterialApp(home: WebDavHistoryPage(config: config)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('webdav.history_empty'), findsOneWidget);
    });
  });

  testWidgets('书架顶栏有「播放历史」「收听统计」两个入口；书名显示文件夹名里认出来的', (tester) async {
    await tester.pumpWidget(GetMaterialApp(home: const WebDavHomeGate()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(WebDavLibraryPage), findsOneWidget);
    expect(find.byIcon(Icons.history_rounded), findsOneWidget);
    expect(find.byIcon(Icons.insights_rounded), findsOneWidget);
    // 书架上的书名（格子里的、分类标题里的）都是「测试书」，不是整个文件夹名
    expect(find.text('测试书'), findsWidgets);
    expect(find.text('A测试书_某人_某主播_多人_完结', skipOffstage: false), findsNothing);
  });
}
