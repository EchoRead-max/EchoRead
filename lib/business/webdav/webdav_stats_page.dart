import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_listen_ui.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

enum _Range { day, week, month, year }

/// 收听统计：按日历看每天听了多久，可以切到周 / 月 / 年的口径。
///
/// 日历本身就是筛选器：日模式下点哪天看哪天；周模式下点哪天就选中那一周；
/// 月模式在一年的十二个月里挑；年模式按年看。下面的合计、柱状图、书目都跟着选中的范围变。
class WebDavStatsPage extends StatefulWidget {
  const WebDavStatsPage({super.key, this.embedded = false});

  /// 嵌在五 Tab 主壳里。
  final bool embedded;

  @override
  State<WebDavStatsPage> createState() => _WebDavStatsPageState();
}

class _WebDavStatsPageState extends State<WebDavStatsPage> {
  _Range _range = _Range.day;

  /// 日 / 周模式选中的那天。
  late DateTime _anchor = _today();

  /// 日历正在显示的月份（当月 1 号）。
  late DateTime _grid = DateTime(_today().year, _today().month, 1);

  /// 月 / 年模式选中的年份和月份。
  late int _year = _today().year;
  late int _month = _today().month;

  static DateTime _today() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  (DateTime, DateTime) get _dates {
    switch (_range) {
      case _Range.day:
        return (_anchor, _anchor);
      case _Range.week:
        final start = WebDavListenLog.weekStart(_anchor);
        // 按日历字段加 6 天：跨夏令时切换日加 6×24 小时会落到周日 23:00。
        return (start, DateTime(start.year, start.month, start.day + 6));
      case _Range.month:
        return (DateTime(_year, _month), DateTime(_year, _month + 1, 0));
      case _Range.year:
        return (DateTime(_year), DateTime(_year, 12, 31));
    }
  }

  void _select(_Range range) => setState(() {
        final fromGrid = _range == _Range.day || _range == _Range.week;
        _range = range;
        if (fromGrid) {
          // 从日历（日/周）进月/年：跟着日历停的月份走，省得切过来还要再找。
          _year = _grid.year;
          _month = _grid.month;
        }
        // ❗月/年之间互切不动 _year/_month：_grid 是日历模式自己的状态，
        // 用它覆盖会把用户刚步进导航到的年份丢掉（跳回当前年）。
      });

  void _step(int direction) => setState(() {
        switch (_range) {
          case _Range.day:
            _grid = DateTime(_grid.year, _grid.month + direction);
            _anchor = _grid;
          case _Range.week:
            _anchor = DateTime(_anchor.year, _anchor.month, _anchor.day + 7 * direction);
            _grid = DateTime(_anchor.year, _anchor.month);
          case _Range.month:
          case _Range.year:
            _year += direction;
        }
      });

  void _backToToday() => setState(() {
        final today = _today();
        _anchor = today;
        _grid = DateTime(today.year, today.month);
        _year = today.year;
        _month = today.month;
      });

  void _pickDay(DateTime day) => setState(() {
        _anchor = day;
        _grid = DateTime(day.year, day.month);
      });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        automaticallyImplyLeading: !widget.embedded,
        toolbarHeight: 64,
        title: Text('webdav.stats_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ValueListenableBuilder<int>(
        valueListenable: WebDavListenLog.revision,
        builder: (context, _, _) => _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final (from, to) = _dates;
    final total = WebDavListenLog.secondsBetween(from, to);
    final books = WebDavListenLog.bookSecondsBetween(from, to);
    final listenedDays = WebDavListenLog.listenedDays(from, to);
    // 用 UTC 日期差算天数：本地时间跨夏令时切换时 difference().inDays 会少一天。
    final dayCount = DateTime.utc(to.year, to.month, to.day)
            .difference(DateTime.utc(from.year, from.month, from.day))
            .inDays +
        1;
    final noData = WebDavListenLog.days().isEmpty;

    return ListView(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 32),
      children: [
        _buildRangePicker(context),
        const SizedBox(height: 14),
        _buildSummary(
          context,
          title: _rangeTitle(context, from, to),
          total: total,
          listenedDays: listenedDays,
          dayCount: dayCount,
          bookCount: books.length,
          streakUntil: WebDavListenLog.streakUntil(to),
        ),
        const SizedBox(height: 14),
        if (noData)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              'webdav.stats_none'.tr(),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
            ),
          ),
        if (_range == _Range.day || _range == _Range.week) _buildMonthGrid(context) else _buildYearGrid(context),
        const SizedBox(height: 14),
        if (_range == _Range.week) _buildBars(context, title: 'webdav.stats_by_day'.tr(), values: _weekValues(from)),
        if (_range == _Range.month || _range == _Range.year)
          // 一年十二根柱子，每根只有二十来点宽，数字放不下就不放了（上面十二个月的大格子里有）。
          _buildBars(context, title: 'webdav.stats_by_month'.tr(), values: _yearValues(_year), showValues: false),
        if (_range == _Range.year) ...[
          const SizedBox(height: 2),
          _buildYearReport(context),
          const SizedBox(height: 14),
        ],
        _buildAchievements(context),
        const SizedBox(height: 14),
        _buildBooks(context, from, to),
        if (_range == _Range.day) ...[
          const SizedBox(height: 2),
          _buildDayRecords(context, from),
        ],
      ],
    );
  }

  String _rangeTitle(BuildContext context, DateTime from, DateTime to) {
    switch (_range) {
      case _Range.day:
        return MaterialLocalizations.of(context).formatFullDate(from);
      case _Range.week:
        final sameYear = from.year == to.year;
        return sameYear
            ? '${monthDayText(from)} – ${monthDayText(to)}'
            : '${fullDateText(from)} – ${fullDateText(to)}';
      case _Range.month:
        return yearMonthText(from);
      case _Range.year:
        return 'webdav.year_fmt'.tr(namedArgs: {'y': '${from.year}'});
    }
  }

  /// 周视图的七根柱子（周一到周日）和年视图的十二根（1 到 12 月）。
  List<(String, int)> _weekValues(DateTime weekStart) => [
        for (var i = 0; i < 7; i++)
          (_weekdayName(i + 1),
              WebDavListenLog.secondsOf(DateTime(weekStart.year, weekStart.month, weekStart.day + i))),
      ];

  List<(String, int)> _yearValues(int year) => [
        for (var month = 1; month <= 12; month++)
          (_monthShort(month), WebDavListenLog.secondsBetween(DateTime(year, month), DateTime(year, month + 1, 0))),
      ];

  /// 翻译里是「一,二,三,四,五,六,日」；缺项或格式不对时退回数字，不让整页报错。
  static String _weekdayName(int weekday) {
    final names = 'webdav.wd_short'.tr().split(',');
    return weekday >= 1 && weekday <= names.length ? names[weekday - 1].trim() : '$weekday';
  }
  static String _monthShort(int month) => 'webdav.month_name_$month'.tr();

  // ------------------------------------------------------------ 口径切换

  Widget _buildRangePicker(BuildContext context) {
    final labels = {
      _Range.day: 'webdav.stats_range_day'.tr(),
      _Range.week: 'webdav.stats_range_week'.tr(),
      _Range.month: 'webdav.stats_range_month'.tr(),
      _Range.year: 'webdav.stats_range_year'.tr(),
    };
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: AppUi.fillColor(context), borderRadius: BorderRadius.circular(18)),
      child: Row(
        children: [
          for (final range in _Range.values)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _select(range),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  constraints: const BoxConstraints(minHeight: 44),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: range == _range ? AppUi.primaryContainer(context) : Colors.transparent,
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: Text(
                    labels[range]!,
                    maxLines: 1,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: range == _range ? FontWeight.w700 : FontWeight.w500,
                      color: range == _range ? Theme.of(context).colorScheme.primary : AppUi.textTertiary(context),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ 合计

  Widget _buildSummary(
    BuildContext context, {
    required String title,
    required int total,
    required int listenedDays,
    required int dayCount,
    required int bookCount,
    required int streakUntil,
  }) {
    final average = dayCount > 0 ? total ~/ dayCount : 0;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textSecondary(context)),
          ),
          const SizedBox(height: 8),
          Text(
            listenDurationText(total),
            style: TextStyle(fontSize: 27, fontWeight: FontWeight.w800, height: 1.2, color: AppUi.textPrimary(context)),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              AppChip(
                '${'webdav.stats_avg_day'.tr()} ${listenDurationText(average, compact: true)}',
                color: AppUi.textSecondary(context),
              ),
              AppChip(
                'webdav.stats_days_listened'.tr(namedArgs: {'n': '$listenedDays'}),
                color: AppUi.textSecondary(context),
              ),
              AppChip(
                'webdav.stats_books_listened'.tr(namedArgs: {'n': '$bookCount'}),
                color: AppUi.textSecondary(context),
              ),
              // 连续收听天数：到选中范围最后一天为止每天都听了才算连续。
              if (_range == _Range.day || _range == _Range.week)
                if (streakUntil > 0)
                  AppChip(
                    'webdav.stats_streak'.tr(namedArgs: {'n': '$streakUntil'}),
                    color: Theme.of(context).colorScheme.primary,
                    icon: Icons.local_fire_department_rounded,
                  ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ 日历

  Widget _buildNavHeader(BuildContext context, String title) {
    final plain = IconButton.styleFrom(backgroundColor: Colors.transparent);
    return Row(
      children: [
        IconButton(
          tooltip: MaterialLocalizations.of(context).previousPageTooltip,
          style: plain,
          icon: Icon(Icons.chevron_left_rounded, color: AppUi.textPrimary(context)),
          onPressed: () => _step(-1),
        ),
        Expanded(
          child: Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
          ),
        ),
        IconButton(
          tooltip: MaterialLocalizations.of(context).nextPageTooltip,
          style: plain,
          icon: Icon(Icons.chevron_right_rounded, color: AppUi.textPrimary(context)),
          onPressed: () => _step(1),
        ),
      ],
    );
  }

  /// 日 / 周模式选中的范围里有没有今天：有就不用再给「回到今天」。
  bool get _atToday {
    final today = _today();
    switch (_range) {
      case _Range.day:
        return _anchor == today;
      case _Range.week:
        return WebDavListenLog.weekStart(_anchor) == WebDavListenLog.weekStart(today);
      case _Range.month:
      case _Range.year:
        return _year == today.year && _month == today.month;
    }
  }

  /// 日 / 周模式：一个月的日历，每个格子写着那天听了多久，颜色越深听得越久。
  Widget _buildMonthGrid(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final today = _today();
    // 从当月 1 号所在的那个周一开始铺，前后补上下个月的日期，每一行都是完整的一周；
    // 只有放得下本月日期的行才画（有的月份只要 4-5 行，最后一行会全是下个月的）。
    final firstOfMonth = DateTime(_grid.year, _grid.month, 1);
    final daysInMonth = DateTime(_grid.year, _grid.month + 1, 0).day;
    final leading = firstOfMonth.weekday - 1;
    final weeks = ((leading + daysInMonth - 1) ~/ 7) + 1;
    final gridStart = WebDavListenLog.weekStart(_grid);
    final max = _maxSeconds(gridStart, weeks * 7);
    final selectedWeek = _range == _Range.week ? WebDavListenLog.weekStart(_anchor) : null;
    final weekdays = 'webdav.wd_short'.tr().split(',');

    return AppCard(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildNavHeader(context, yearMonthText(_grid)),
          const SizedBox(height: 4),
          Row(
            children: [
              for (final name in weekdays)
                Expanded(
                  child: Center(
                    child: Text(
                      name,
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textTertiary(context)),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          for (var row = 0; row < weeks; row++)
            Row(
              children: [
                for (var col = 0; col < 7; col++)
                  Expanded(
                    child: _buildDayCell(
                      context,
                      day: DateTime(gridStart.year, gridStart.month, gridStart.day + row * 7 + col),
                      max: max,
                      today: today,
                      selectedWeek: selectedWeek,
                      primary: primary,
                    ),
                  ),
              ],
            ),
          if (!_atToday)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _backToToday,
                icon: const Icon(Icons.today_outlined, size: 16),
                label: Text('webdav.stats_back_today'.tr(), style: const TextStyle(fontSize: 12.5)),
              ),
            ),
        ],
      ),
    );
  }

  int _maxSeconds(DateTime start, int count) {
    var max = 0;
    for (var i = 0; i < count; i++) {
      final seconds = WebDavListenLog.secondsOf(DateTime(start.year, start.month, start.day + i));
      if (seconds > max) max = seconds;
    }
    return max;
  }

  Widget _buildDayCell(
    BuildContext context, {
    required DateTime day,
    required int max,
    required DateTime today,
    required DateTime? selectedWeek,
    required Color primary,
  }) {
    final inMonth = day.year == _grid.year && day.month == _grid.month;
    final seconds = WebDavListenLog.secondsOf(day);
    final isToday = day == today;
    final selected = _range == _Range.day ? day == _anchor : WebDavListenLog.weekStart(day) == selectedWeek;

    // 听得越久颜色越深；选中那天/那一周换成实心的描边。
    final Color fill;
    if (selected) {
      fill = AppUi.tint(context, primary, 0.24);
    } else if (seconds > 0 && max > 0) {
      fill = AppUi.tint(context, primary, 0.08 + 0.42 * (seconds / max));
    } else {
      fill = Colors.transparent;
    }
    final Border? border = selected
        ? Border.all(color: primary, width: 1.4)
        : isToday
            ? Border.all(color: AppUi.textTertiary(context), width: 1)
            : null;

    return GestureDetector(
      key: ValueKey<String>('stats-day-${WebDavListenLog.dayKey(day)}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => _pickDay(day),
      child: Container(
        margin: const EdgeInsets.all(1.5),
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
        decoration: BoxDecoration(color: fill, border: border, borderRadius: BorderRadius.circular(9)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${day.day}',
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: selected || isToday ? FontWeight.w700 : FontWeight.w500,
                color: inMonth ? AppUi.textPrimary(context) : AppUi.textTertiary(context),
              ),
            ),
            const SizedBox(height: 1),
            Text(
              seconds > 0 ? listenDurationText(seconds, compact: true) : '·',
              maxLines: 1,
              style: TextStyle(fontSize: 11, height: 1.2, color: inMonth ? AppUi.textSecondary(context) : AppUi.textTertiary(context)),
            ),
          ],
        ),
      ),
    );
  }

  /// 月 / 年模式：一年的十二个月，每格写着那个月听了多久。
  Widget _buildYearGrid(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final today = _today();
    var max = 0;
    final totals = <int>[];
    for (var month = 1; month <= 12; month++) {
      final seconds = WebDavListenLog.secondsBetween(DateTime(_year, month), DateTime(_year, month + 1, 0));
      totals.add(seconds);
      if (seconds > max) max = seconds;
    }
    return AppCard(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildNavHeader(context, 'webdav.year_fmt'.tr(namedArgs: {'y': '$_year'})),
          const SizedBox(height: 6),
          for (var row = 0; row < 4; row++)
            Row(
              children: [
                for (var col = 0; col < 3; col++)
                  Expanded(
                    child: _buildMonthCell(
                      context,
                      month: row * 3 + col + 1,
                      seconds: totals[row * 3 + col],
                      max: max,
                      primary: primary,
                      isThisMonth: today.year == _year && today.month == row * 3 + col + 1,
                    ),
                  ),
              ],
            ),
          if (_range == _Range.month && !_atToday)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _backToToday,
                icon: const Icon(Icons.today_outlined, size: 16),
                label: Text('webdav.stats_back_today'.tr(), style: const TextStyle(fontSize: 12.5)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMonthCell(
    BuildContext context, {
    required int month,
    required int seconds,
    required int max,
    required Color primary,
    required bool isThisMonth,
  }) {
    final selected = _range == _Range.month && month == _month;
    final Color fill;
    if (selected) {
      fill = AppUi.tint(context, primary, 0.24);
    } else if (seconds > 0 && max > 0) {
      fill = AppUi.tint(context, primary, 0.08 + 0.42 * (seconds / max));
    } else {
      fill = Colors.transparent;
    }
    final Border? border = selected
        ? Border.all(color: primary, width: 1.4)
        : isThisMonth
            ? Border.all(color: AppUi.textTertiary(context), width: 1)
            : null;
    return GestureDetector(
      key: ValueKey<String>('stats-month-$month'),
      behavior: HitTestBehavior.opaque,
      // 年模式下月份只是展示，点了不切换。
      onTap: _range == _Range.month ? () => setState(() => _month = month) : null,
      child: Container(
        margin: const EdgeInsets.all(3),
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
        decoration: BoxDecoration(color: fill, border: border, borderRadius: BorderRadius.circular(11)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _monthShort(month),
              style: TextStyle(
                fontSize: 14,
                fontWeight: selected || isThisMonth ? FontWeight.w700 : FontWeight.w500,
                color: AppUi.textPrimary(context),
              ),
            ),
            const SizedBox(height: 3),
            Text(
              seconds > 0 ? listenDurationText(seconds, compact: true) : '·',
              maxLines: 1,
              style: TextStyle(fontSize: 11, color: AppUi.textSecondary(context)),
            ),
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------ 柱状图 / 书目

  Widget _buildBars(BuildContext context, {required String title, required List<(String, int)> values, bool showValues = true}) {
    var max = 0;
    for (final (_, seconds) in values) {
      if (seconds > max) max = seconds;
    }
    final primary = Theme.of(context).colorScheme.primary;
    return AppCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textSecondary(context)),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 118,
            child: max == 0
                ? Center(
                    child: Text(
                      'webdav.stats_none'.tr(),
                      style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                    ),
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (final (label, seconds) in values)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 3),
                            // 这一列撑满整张图的高度：柱子的「按比例」要有一个确定的高度可比。
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                if (showValues)
                                  Text(
                                    seconds > 0 ? listenDurationText(seconds, compact: true) : '',
                                    maxLines: 1,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 10.5, color: AppUi.textSecondary(context)),
                                  ),
                                if (showValues) const SizedBox(height: 3),
                                // 最高的一根顶到头，其余按比例。
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.bottomCenter,
                                    child: FractionallySizedBox(
                                      heightFactor: seconds > 0 ? (0.08 + 0.92 * seconds / max) : 0.02,
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: seconds > 0 ? primary : AppUi.divider(context),
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  label,
                                  maxLines: 1,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context)),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  /// 年模式的小结：听得最多的一个月、最常听的一本书、最长的连续天数。
  Widget _buildYearReport(BuildContext context) {
    final months = _yearValues(_year);
    var best = months.first;
    for (final entry in months) {
      if (entry.$2 > best.$2) best = entry;
    }
    final yearBooks = WebDavListenLog.bookSecondsBetween(DateTime(_year, 1, 1), DateTime(_year, 12, 31)).entries.toList()
      // List.sort 不稳定：时长并列的书每次重建会随机换位，榜单看着在抖。按书名定次序。
      ..sort((a, b) => b.value != a.value ? b.value - a.value : a.key.compareTo(b.key));
    final names = WebDavListenLog.books();
    final topBook = yearBooks.isEmpty ? null : yearBooks.first;
    final topTitle = topBook == null ? '' : bookDisplayTitle(topBook.key, names[topBook.key]?.name ?? WebDavHref.nameOf(topBook.key));
    final streak = WebDavListenLog.longestStreakBetween(DateTime(_year, 1, 1), DateTime(_year, 12, 31));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle('webdav.stats_year_report'.tr()),
        AppCard(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _ReportRow(
                icon: Icons.event_available_rounded,
                label: 'webdav.stats_best_month'.tr(),
                value: best.$2 > 0 ? '${best.$1} · ${listenDurationText(best.$2, compact: true)}' : 'webdav.stats_none'.tr(),
              ),
              _ReportRow(
                icon: Icons.auto_stories_rounded,
                label: 'webdav.stats_top_book'.tr(),
                value: topTitle.isEmpty ? 'webdav.stats_none'.tr() : topTitle,
              ),
              _ReportRow(
                icon: Icons.local_fire_department_rounded,
                label: 'webdav.stats_longest_streak'.tr(namedArgs: {'n': '$streak'}),
                value: '',
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 日模式：这天听过的每一集（历史只留最近 1000 条，更早的日子可能没有记录可列）。
  Widget _buildDayRecords(BuildContext context, DateTime day) {
    final records = WebDavListenLog.recordsBetween(day, day);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle('webdav.stats_day_records'.tr(), trailing: '${records.length}'),
        AppCard(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: records.isEmpty
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    'webdav.stats_none'.tr(),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                  ),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final record in records)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 40,
                              child: Text(
                                hhmm(record.at),
                                style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    record.title.isEmpty ? '♪' : record.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                                  ),
                                  Text(
                                    bookDisplayTitle(record.bookPath, record.bookName),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  /// 成就卡：累计时长 / 完本数 / 听书天数 / 最长连续。数据都来自收听日志和进度，
  /// 没有阶段门槛，就是让数字自己说话。
  Widget _buildAchievements(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    // 累计收听：所有书自安装以来的总秒数。
    var totalSeconds = 0;
    WebDavListenLog.books().forEach((_, book) => totalSeconds += book.seconds);
    // 完本：进度记录里听满最后一集的。
    final finishedCount = WebDavStore.loadAllProgress().where((p) => p.isFinished).length;
    final dayKeys = WebDavListenLog.days().keys.toList()..sort();
    final validDayKeys = [
      for (final key in dayKeys)
        if (DateTime.tryParse(key) != null) key,
    ];
    final days = validDayKeys.length;
    final lastDay = validDayKeys.isEmpty ? null : DateTime.parse(validDayKeys.last);
    final streak = lastDay == null
        ? 0
        : WebDavListenLog.longestStreakBetween(
            DateTime.parse(validDayKeys.first),
            DateTime(lastDay.year, lastDay.month, lastDay.day + 1),
          );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle('webdav.ach_title'.tr()),
        AppCard(
          child: Row(
            children: [
              for (final (_, item) in [
                (Icons.schedule_rounded, 'webdav.ach_total', listenDurationText(totalSeconds, compact: true)),
                (Icons.auto_stories_rounded, 'webdav.ach_finished', '$finishedCount'),
                (Icons.calendar_month_rounded, 'webdav.ach_days', '$days'),
                (Icons.local_fire_department_rounded, 'webdav.ach_streak', '$streak'),
              ].indexed)
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(item.$1, size: 20, color: primary),
                      const SizedBox(height: 6),
                      Text(
                        item.$3,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.$2.tr(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context)),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildBooks(BuildContext context, DateTime from, DateTime to) {
    final sums = WebDavListenLog.bookSecondsBetween(from, to).entries.toList()
      // List.sort 不稳定：时长并列的书每次重建会随机换位，榜单看着在抖。按书名定次序。
      ..sort((a, b) => b.value != a.value ? b.value - a.value : a.key.compareTo(b.key));
    final names = WebDavListenLog.books();
    final top = sums.take(8).toList();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle('webdav.stats_top_books'.tr()),
        AppCard(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: top.isEmpty || top.first.value <= 0
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    'webdav.stats_none'.tr(),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                  ),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final entry in top)
                      _BookRow(
                        // 记录里存的是书目录名；显示时再套元数据（匹配过的书名、文件夹名认出来的书名）。
                        title: bookDisplayTitle(entry.key, names[entry.key]?.name ?? WebDavHref.nameOf(entry.key)),
                        seconds: entry.value,
                        max: top.first.value,
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

/// 「年度小结」里的一行：图标 + 标签 + 值。
class _ReportRow extends StatelessWidget {
  const _ReportRow({required this.icon, required this.label, required this.value});

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(icon, size: 16, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
            ),
          ),
          if (value.isNotEmpty)
            Flexible(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
              ),
            ),
        ],
      ),
    );
  }
}

/// 「听得最多的书」里的一行：书名 + 一条按比例的进度线 + 时长。
class _BookRow extends StatelessWidget {
  const _BookRow({required this.title, required this.seconds, required this.max});

  final String title;
  final int seconds;
  final int max;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: AppUi.textPrimary(context)),
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: max > 0 ? (seconds / max).clamp(0.0, 1.0) : 0,
                    minHeight: 4,
                    backgroundColor: AppUi.fillColor(context),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Text(
            listenDurationText(seconds),
            style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
          ),
        ],
      ),
    );
  }
}
