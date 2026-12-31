import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 睡眠定时面板：30 / 60 / 90 / 120 分钟后暂停，或「当前这一集播完暂停」。
class WebDavSleepSheet extends StatelessWidget {
  const WebDavSleepSheet({super.key});

  static const List<int> _minutes = [30, 60, 90, 120];

  static Future<void> show(BuildContext context) {
    return showAppSheet<void>(context, builder: (_) => const WebDavSleepSheet());
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return SafeArea(
      top: false,
      child: ValueListenableBuilder<bool>(
        valueListenable: WebDavSleepTimer.chapterEndArmed,
        builder: (context, chapterArmed, _) => ValueListenableBuilder<Duration?>(
          valueListenable: WebDavSleepTimer.remaining,
          builder: (context, left, _) {
            final active = WebDavSleepTimer.isActive;
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      AppIconBox(icon: Icons.nights_stay_rounded, color: primary, size: 42),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'webdav.sleep_title'.tr(),
                          style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                        ),
                      ),
                      if (active)
                        AppChip(
                          chapterArmed ? 'webdav.sleep_chapter_armed'.tr() : AppUi.formatDuration(left ?? Duration.zero),
                          color: primary,
                        ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      for (var i = 0; i < _minutes.length; i++) ...[
                        if (i > 0) const SizedBox(width: 10),
                        Expanded(child: _buildMinutesButton(context, _minutes[i])),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  _buildChapterEndOption(context, selected: chapterArmed),
                  if (active) ...[
                    const SizedBox(height: 10),
                    // 「+10 分钟」：只在倒计时模式可延长（章节结束模式没有时间轴）。
                    if (!chapterArmed)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: primary,
                          side: BorderSide(color: primary.withValues(alpha: 0.45)),
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                        onPressed: () {
                          WebDavSleepTimer.extend(const Duration(minutes: 10));
                          Navigator.of(context).pop();
                        },
                        icon: const Icon(Icons.update_rounded, size: 18),
                        label: Text('webdav.sleep_extend'.tr()),
                      ),
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppUi.danger(context),
                        side: BorderSide(color: AppUi.danger(context).withValues(alpha: 0.45)),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                      onPressed: () {
                        WebDavSleepTimer.cancel();
                        Navigator.of(context).pop();
                      },
                      icon: const Icon(Icons.close_rounded, size: 18),
                      label: Text('webdav.sleep_cancel'.tr()),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildMinutesButton(BuildContext context, int minutes) {
    final primary = Theme.of(context).colorScheme.primary;
    final isLast = minutes == WebDavPrefs.lastSleepMinutes;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () {
        // 记住这次选的时长，下次打开面板把同一个标成「上次」。
        WebDavPrefs.setLastSleepMinutes(minutes);
        WebDavSleepTimer.start(Duration(minutes: minutes));
        Navigator.of(context).pop();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: isLast ? AppUi.primaryContainer(context) : AppUi.fillColor(context),
          borderRadius: BorderRadius.circular(14),
          border: isLast ? Border.all(color: primary.withValues(alpha: 0.55)) : null,
        ),
        child: Stack(
          children: [
            Column(
              children: [
                Text(
                  '$minutes',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: isLast ? primary : AppUi.textPrimary(context),
                  ),
                ),
                Text('min', style: TextStyle(fontSize: 11, color: AppUi.textTertiary(context))),
              ],
            ),
            if (isLast)
              Positioned(
                top: -4,
                right: 2,
                child: AppChip('webdav.sleep_last'.tr(), color: primary),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildChapterEndOption(BuildContext context, {required bool selected}) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () {
        WebDavSleepTimer.armChapterEnd();
        Navigator.of(context).pop();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: selected ? AppUi.primaryContainer(context) : AppUi.fillColor(context),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            Icon(Icons.skip_next_rounded, size: 20, color: selected ? primary : AppUi.textSecondary(context)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'webdav.sleep_chapter_end'.tr(),
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? primary : AppUi.textPrimary(context),
                ),
              ),
            ),
            Icon(
              selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
              size: 20,
              color: selected ? primary : AppUi.textTertiary(context),
            ),
          ],
        ),
      ),
    );
  }
}
