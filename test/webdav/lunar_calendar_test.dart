import 'package:echoread/business/utils/lunar_calendar.dart';
import 'package:flutter_test/flutter_test.dart';

/// 农历转换的已知日期回归：春节、端午、中秋、闰月；以及当前版本要显示的日期。
void main() {
  test('春节：正月初一', () {
    final cases = <(DateTime, int, int, int)>[
      (DateTime(2020, 1, 25), 2020, 1, 1),
      (DateTime(2021, 2, 12), 2021, 1, 1),
      (DateTime(2022, 2, 1), 2022, 1, 1),
      (DateTime(2023, 1, 22), 2023, 1, 1),
      (DateTime(2024, 2, 10), 2024, 1, 1),
      (DateTime(2025, 1, 29), 2025, 1, 1),
      (DateTime(2026, 2, 17), 2026, 1, 1),
    ];
    for (final (date, year, month, day) in cases) {
      final lunar = LunarCalendar.fromDate(date);
      expect((lunar.year, lunar.month, lunar.day, lunar.isLeap), (year, month, day, false), reason: '$date');
    }
  });

  test('端午 / 中秋 / 闰月', () {
    final dragonBoat = LunarCalendar.fromDate(DateTime(2024, 6, 10));
    expect((dragonBoat.month, dragonBoat.day), (5, 5));
    final midAutumn = LunarCalendar.fromDate(DateTime(2025, 10, 6));
    expect((midAutumn.month, midAutumn.day), (8, 15));
    final leap = LunarCalendar.fromDate(DateTime(2023, 3, 22));
    expect((leap.month, leap.day, leap.isLeap), (2, 1, true));
    expect(leap.monthDayText, '闰二月初一');
  });

  test('当前界面日期（2026-12-19）：冬月十一 · 星期六', () {
    final lunar = LunarCalendar.fromDate(DateTime(2026, 12, 19));
    expect(lunar.month, 11);
    expect(lunar.day, 11);
    expect(lunar.monthDayText, '冬月十一');
    expect(LunarCalendar.weekdayName(DateTime(2026, 12, 19).weekday, chinese: true), '星期六');
    expect(LunarCalendar.monthDay(DateTime(2026, 12, 19), chinese: true), '12月19日');
  });

  test('日名：初一……三十', () {
    expect(lunarDayName(1), '初一');
    expect(lunarDayName(10), '初十');
    expect(lunarDayName(11), '十一');
    expect(lunarDayName(19), '十九');
    expect(lunarDayName(20), '二十');
    expect(lunarDayName(21), '廿一');
    expect(lunarDayName(29), '廿九');
    expect(lunarDayName(30), '三十');
  });
}
