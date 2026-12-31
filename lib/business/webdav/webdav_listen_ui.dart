import 'package:echoread/business/webdav/webdav_metadata.dart';
import 'package:easy_localization/easy_localization.dart';

/// 播放历史和收听统计共用的小工具：时长/日期的文案。

/// 时长：「45 分钟」「1 小时 20 分」；[compact] 是日历格子里的短写（「45分」「1时20分」）。
String listenDurationText(int seconds, {bool compact = false}) {
  if (seconds < 60) {
    return compact ? 'webdav.dur_m_short'.tr(namedArgs: {'m': '0'}) : 'webdav.dur_under_minute'.tr();
  }
  final minutes = seconds ~/ 60;
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  if (compact) {
    return hours > 0
        ? (rest > 0
            ? 'webdav.dur_hm_short'.tr(namedArgs: {'h': '$hours', 'm': '$rest'})
            : 'webdav.dur_h_short'.tr(namedArgs: {'h': '$hours'}))
        : 'webdav.dur_m_short'.tr(namedArgs: {'m': '$rest'});
  }
  if (hours <= 0) return 'webdav.dur_minutes'.tr(namedArgs: {'n': '$rest'});
  return rest > 0
      ? 'webdav.dur_hours_minutes'.tr(namedArgs: {'h': '$hours', 'm': '$rest'})
      : 'webdav.dur_hours'.tr(namedArgs: {'h': '$hours'});
}

String _monthName(int month) => 'webdav.month_name_$month'.tr();

String _two(int value) => value.toString().padLeft(2, '0');

/// 「2026年12月」/「Dec 2026」。
String yearMonthText(DateTime date) => 'webdav.ym_fmt'.tr(namedArgs: {'y': '${date.year}', 'm': _monthName(date.month)});

/// 「12月12日」/「Dec 12」。
String monthDayText(DateTime date) => 'webdav.md_fmt'.tr(namedArgs: {'m': _monthName(date.month), 'd': '${date.day}'});

/// 「2026年12月12日」。
String fullDateText(DateTime date) => 'webdav.ymd_fmt'.tr(
      namedArgs: {'y': '${date.year}', 'm': _monthName(date.month), 'd': '${date.day}'},
    );

/// 历史列表里按天分组时的标题：今天 / 昨天 / 具体日期。
String historyDayText(DateTime day, {required DateTime now}) {
  final today = DateTime(now.year, now.month, now.day);
  final date = DateTime(day.year, day.month, day.day);
  // 用 UTC 日期相减算「差几天」：本地时间跨夏令时切换日只有 23 小时，
  // difference().inDays 会算成 0，把「昨天」显示成「今天」。
  final diff = DateTime.utc(today.year, today.month, today.day)
      .difference(DateTime.utc(date.year, date.month, date.day))
      .inDays;
  if (diff == 0) return 'webdav.today'.tr();
  if (diff == 1) return 'webdav.yesterday'.tr();
  return date.year == now.year ? monthDayText(date) : fullDateText(date);
}

String hhmm(DateTime time) => '${_two(time.hour)}:${_two(time.minute)}';

/// 这本书在界面上显示用的标题（匹配过的 → 文件夹名认出来的 → 文件夹名）。
String bookDisplayTitle(String bookPath, String bookName) => WebDavMetadata.display(bookPath, bookName).title;
