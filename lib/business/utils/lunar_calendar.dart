import 'dart:math' as math;

/// 一个农历日期（月、日、是否闰月）。
class LunarDate {
  const LunarDate({
    required this.year,
    required this.month,
    required this.day,
    this.isLeap = false,
  });

  final int year;
  final int month;
  final int day;
  final bool isLeap;

  static const List<String> _monthNames = [
    '正',
    '二',
    '三',
    '四',
    '五',
    '六',
    '七',
    '八',
    '九',
    '十',
    '冬',
    '腊',
  ];

  /// 月份名：正月、二月……冬月、腊月；闰月前面带「闰」。
  String get monthName {
    final base = month >= 1 && month <= 12 ? '${_monthNames[month - 1]}月' : '$month月';
    return isLeap ? '闰$base' : base;
  }

  /// 日名：初一……初十、十一……十九、二十、廿一……廿九、三十。
  String get dayName => lunarDayName(day);

  /// 例：冬月初七 / 闰二月初一。
  String get monthDayText => '$monthName$dayName';
}

/// 初一……三十。
String lunarDayName(int day) {
  const digits = ['', '一', '二', '三', '四', '五', '六', '七', '八', '九', '十'];
  if (day == 10) return '初十';
  if (day > 0 && day < 10) return '初${digits[day]}';
  if (day == 20) return '二十';
  if (day > 10 && day < 20) return '十${digits[day - 10]}';
  if (day == 30) return '三十';
  if (day > 20 && day < 30) return '廿${digits[day - 20]}';
  return '$day';
}

/// 公历转农历（1900–2100）。
///
/// 用通行的 1900–2100 农历年编码表：每年一个 16 位整数，低 4 位是闰月月份
/// （0 = 无闰月），0x10000 位是闰月大小，其余 12 位是正月到腊月的大小。
/// 只依赖公历日期，不联网、不读系统区域设置。
class LunarCalendar {
  LunarCalendar._();

  static const int _baseYear = 1900;
  static final DateTime _baseDate = DateTime.utc(1900, 1, 31);

  /// 1900–2100 的农历年编码表（常见公开实现）。
  static const List<int> _yearInfo = [
    0x04bd8, 0x04ae0, 0x0a570, 0x054d5, 0x0d260, 0x0d950, 0x16554, 0x056a0, 0x09ad0, 0x055d2, // 1900-1909
    0x04ae0, 0x0a5b6, 0x0a4d0, 0x0d250, 0x1d255, 0x0b540, 0x0d6a0, 0x0ada2, 0x095b0, 0x14977, // 1910-1919
    0x04970, 0x0a4b0, 0x0b4b5, 0x06a50, 0x06d40, 0x1ab54, 0x02b60, 0x09570, 0x052f2, 0x04970, // 1920-1929
    0x06566, 0x0d4a0, 0x0ea50, 0x06e95, 0x05ad0, 0x02b60, 0x186e3, 0x092e0, 0x1c8d7, 0x0c950, // 1930-1939
    0x0d4a0, 0x1d8a6, 0x0b550, 0x056a0, 0x1a5b4, 0x025d0, 0x092d0, 0x0d2b2, 0x0a950, 0x0b557, // 1940-1949
    0x06ca0, 0x0b550, 0x15355, 0x04da0, 0x0a5b0, 0x14573, 0x052b0, 0x0a9a8, 0x0e950, 0x06aa0, // 1950-1959
    0x0aea6, 0x0ab50, 0x04b60, 0x0aae4, 0x0a570, 0x05260, 0x0f263, 0x0d950, 0x05b57, 0x056a0, // 1960-1969
    0x096d0, 0x04dd5, 0x04ad0, 0x0a4d0, 0x0d4d4, 0x0d250, 0x0d558, 0x0b540, 0x0b6a0, 0x195a6, // 1970-1979
    0x095b0, 0x049b0, 0x0a974, 0x0a4b0, 0x0b27a, 0x06a50, 0x06d40, 0x0af46, 0x0ab60, 0x09570, // 1980-1989
    0x04af5, 0x04970, 0x064b0, 0x074a3, 0x0ea50, 0x06b58, 0x055c0, 0x0ab60, 0x096d5, 0x092e0, // 1990-1999
    0x0c960, 0x0d954, 0x0d4a0, 0x0da50, 0x07552, 0x056a0, 0x0abb7, 0x025d0, 0x092d0, 0x0cab5, // 2000-2009
    0x0a950, 0x0b4a0, 0x0baa4, 0x0ad50, 0x055d9, 0x04ba0, 0x0a5b0, 0x15176, 0x052b0, 0x0a930, // 2010-2019
    0x07954, 0x06aa0, 0x0ad50, 0x05b52, 0x04b60, 0x0a6e6, 0x0a4e0, 0x0d260, 0x0ea65, 0x0d530, // 2020-2029
    0x05aa0, 0x076a3, 0x096d0, 0x04afb, 0x04ad0, 0x0a4d0, 0x1d0b6, 0x0d250, 0x0d520, 0x0dd45, // 2030-2039
    0x0b5a0, 0x056d0, 0x055b2, 0x049b0, 0x0a577, 0x0a4b0, 0x0aa50, 0x1b255, 0x06d20, 0x0ada0, // 2040-2049
    0x14b63, 0x09370, 0x049f8, 0x04970, 0x064b0, 0x168a6, 0x0ea50, 0x06b20, 0x1a6c4, 0x0aae0, // 2050-2059
    0x0a2e0, 0x0d2e3, 0x0c960, 0x0d557, 0x0d4a0, 0x0da50, 0x05d55, 0x056a0, 0x0a6d0, 0x055d4, // 2060-2069
    0x052d0, 0x0a9b8, 0x0a950, 0x0b4a0, 0x0b6a6, 0x0ad50, 0x055a0, 0x0aba4, 0x0a5b0, 0x052b0, // 2070-2079
    0x0b273, 0x06930, 0x07337, 0x06aa0, 0x0ad50, 0x14b55, 0x04b60, 0x0a570, 0x054e4, 0x0d160, // 2080-2089
    0x0e968, 0x0d520, 0x0daa0, 0x16aa6, 0x056d0, 0x04ae0, 0x0a9d4, 0x0a2d0, 0x0d150, 0x0f252, // 2090-2099
    0x0d520, // 2100
  ];

  static int _yearDays(int year) {
    var sum = 348;
    final info = _yearInfo[year - _baseYear];
    for (var bit = 0x8000; bit > 0x8; bit >>= 1) {
      if (info & bit != 0) sum++;
    }
    return sum + _leapDays(year);
  }

  static int _leapMonth(int year) => _yearInfo[year - _baseYear] & 0xf;

  static int _leapDays(int year) {
    if (_leapMonth(year) == 0) return 0;
    return (_yearInfo[year - _baseYear] & 0x10000) != 0 ? 30 : 29;
  }

  static int _monthDays(int year, int month) =>
      (_yearInfo[year - _baseYear] & (0x10000 >> month)) != 0 ? 30 : 29;

  /// [date] 只取年月日，时间部分忽略。
  static LunarDate fromDate(DateTime date) {
    // 用 UTC 日期算天数：本地时区跨夏令时的一天是 23/25 小时，用本地
    // difference 会把某些日期算早/算晚一天。
    final day = DateTime.utc(date.year, date.month, date.day);
    var offset = day.difference(_baseDate).inDays;
    if (offset < 0) return const LunarDate(year: 1900, month: 1, day: 1);
    var year = _baseYear;
    while (year <= 2100) {
      final days = _yearDays(year);
      if (offset < days) break;
      offset -= days;
      year++;
    }
    if (year > 2100) return const LunarDate(year: 2100, month: 12, day: 30);

    final leap = _leapMonth(year);
    var month = 1;
    var isLeap = false;
    while (month <= 12) {
      final days = isLeap ? _leapDays(year) : _monthDays(year, month);
      if (offset < days) break;
      offset -= days;
      if (leap == month && !isLeap) {
        isLeap = true;
      } else {
        isLeap = false;
        month++;
      }
    }
    return LunarDate(year: year, month: month, day: offset + 1, isLeap: isLeap);
  }

  /// 农历月和日的文字（不带「农历」前缀）：冬月初七。
  static String monthDayText(DateTime date) => fromDate(date).monthDayText;

  /// 从今天到下一个凌晨还有多久；`00:00:05` 之类跨天刷新用。
  static Duration untilNextDay(DateTime now) {
    // 用「日期 +1」而不是 +24 小时：夏令时切换日一天不是 24 小时，加固定
    // 时长会算到 23:00/01:00。
    final next = DateTime(now.year, now.month, now.day + 1);
    return next.difference(now) + const Duration(seconds: 1);
  }

  /// 一周的显示名（周一 = 1）。
  static String weekdayName(int weekday, {required bool chinese}) {
    const zh = ['星期一', '星期二', '星期三', '星期四', '星期五', '星期六', '星期日'];
    const en = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
    final list = chinese ? zh : en;
    return list[(weekday - 1).clamp(0, 6)];
  }

  /// `12月19日` / `Dec 19`。
  static String monthDay(DateTime date, {required bool chinese}) {
    if (chinese) return '${date.month}月${date.day}日';
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${months[math.max(0, math.min(11, date.month - 1))]} ${date.day}';
  }
}
