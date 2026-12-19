import 'dart:async';

import 'package:echoread/business/utils/lunar_calendar.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 书架顶栏的日期模块：公历日期 + 星期，下面一行农历。
///
/// 替代原来的 App 名称「EchoRead」。不是每次 build 都现算：跨过午夜后由定时器
/// 自己刷新（书架没有进度 ticker 时也不会停在昨天）。
class LunarWeekdayHeader extends StatefulWidget {
  const LunarWeekdayHeader({super.key, this.fixedNow});

  /// 测试用：固定一个日期，不启动跨天定时器。
  @visibleForTesting
  final DateTime? fixedNow;

  @override
  State<LunarWeekdayHeader> createState() => _LunarWeekdayHeaderState();
}

class _LunarWeekdayHeaderState extends State<LunarWeekdayHeader> {
  late DateTime _now = widget.fixedNow ?? DateTime.now();
  Timer? _midnight;

  @override
  void initState() {
    super.initState();
    if (widget.fixedNow == null) _scheduleRefresh();
  }

  @override
  void didUpdateWidget(covariant LunarWeekdayHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.fixedNow != oldWidget.fixedNow) {
      _midnight?.cancel();
      _now = widget.fixedNow ?? DateTime.now();
      if (widget.fixedNow == null) _scheduleRefresh();
    }
  }

  void _scheduleRefresh() {
    _midnight?.cancel();
    _midnight = Timer(LunarCalendar.untilNextDay(DateTime.now()), () {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
      _scheduleRefresh();
    });
  }

  @override
  void dispose() {
    _midnight?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode.toLowerCase().startsWith('zh');
    final dateLine =
        '${LunarCalendar.monthDay(_now, chinese: chinese)} · ${LunarCalendar.weekdayName(_now.weekday, chinese: chinese)}';
    final lunar = LunarCalendar.fromDate(_now);
    final lunarLine = chinese
        ? '农历${lunar.monthDayText}'
        : 'Lunar ${lunar.isLeap ? 'leap ' : ''}${lunar.month}/${lunar.day}';

    return Semantics(
      label: '$dateLine，$lunarLine',
      child: ExcludeSemantics(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                dateLine,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppUi.pageTitleStyle(context, size: 20),
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.brightness_2_outlined, size: 11.5, color: AppUi.textSecondary(context)),
                  const SizedBox(width: 4),
                  Text(
                    lunarLine,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.15,
                      letterSpacing: 0.2,
                      color: AppUi.textSecondary(context),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
