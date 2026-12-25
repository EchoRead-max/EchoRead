import 'package:echoread/business/widgets/lunar_weekday_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pumpHeader(
    WidgetTester tester,
    Locale locale, {
    double width = 220,
    double textScale = 1.0,
  }) {
    return tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Localizations.override(
          context: context,
          locale: locale,
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
              child: Scaffold(
                body: Center(
                  child: SizedBox(
                    width: width,
                    child: LunarWeekdayHeader(fixedNow: DateTime(2026, 12, 19)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ));
  }

  testWidgets('中文：公历 + 星期六 + 农历', (tester) async {
    await pumpHeader(tester, const Locale('zh'));
    expect(find.text('12月19日 · 星期六'), findsOneWidget);
    expect(find.text('农历冬月十一'), findsOneWidget);
  });

  testWidgets('英文：日期 + 星期 + Lunar', (tester) async {
    await pumpHeader(tester, const Locale('en'));
    expect(find.text('Dec 19 · Saturday'), findsOneWidget);
    expect(find.text('Lunar 11/11'), findsOneWidget);
  });

  testWidgets('窄宽度不溢出：整体等比缩小', (tester) async {
    await pumpHeader(tester, const Locale('zh'), width: 120);
    expect(find.text('12月19日 · 星期六'), findsOneWidget);
  });

  testWidgets('1.3 倍系统字号不溢出', (tester) async {
    await pumpHeader(tester, const Locale('zh'), width: 150, textScale: 1.3);
    expect(find.text('12月19日 · 星期六'), findsOneWidget);
    expect(find.text('农历冬月十一'), findsOneWidget);
  });
}
