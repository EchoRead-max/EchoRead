import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// 「睡前定时」子页：自动定时开关、起止时间选择、时长档位。
/// 逻辑自旧版 `webdav_config_page.dart` 迁移，prefs 键不变。
class WebDavSettingsSleepPage extends StatefulWidget {
  const WebDavSettingsSleepPage({super.key});

  @override
  State<WebDavSettingsSleepPage> createState() => _WebDavSettingsSleepPageState();
}

class _WebDavSettingsSleepPageState extends State<WebDavSettingsSleepPage> {
  static const List<int> _autoSleepChoices = [30, 60, 90, 120];

  Future<void> _pickTime({required bool start}) async {
    final current = _parseHHmm(start ? WebDavPrefs.autoSleepStart : WebDavPrefs.autoSleepEnd);
    final picked = await showTimePicker(context: context, initialTime: current);
    if (picked == null || !mounted) return;
    final text = _formatHHmm(picked);
    WebDavPrefs.setAutoSleepTimerConfig(
      start: start ? text : WebDavPrefs.autoSleepStart,
      end: start ? WebDavPrefs.autoSleepEnd : text,
      minutes: WebDavPrefs.autoSleepMinutes,
    );
    setState(() {});
  }

  static TimeOfDay _parseHHmm(String text) {
    final parts = text.split(':');
    final hour = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 22;
    final minute = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0;
    // 存储被写坏时别把非法时间塞给 TimeOfDay（它会在调试模式下直接断言）。
    return TimeOfDay(hour: hour.clamp(0, 23), minute: minute.clamp(0, 59));
  }

  static String _formatHHmm(TimeOfDay time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        toolbarHeight: 64,
        titleSpacing: AppUi.gutter,
        title: Text('webdav.sleep_page_title'.tr(), style: AppUi.pageTitleStyle(context)),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppSwitchRow(
                  icon: Icons.bedtime_outlined,
                  title: 'webdav.auto_sleep'.tr(),
                  subtitle: 'webdav.auto_sleep_sub'.tr(),
                  value: WebDavPrefs.autoSleepTimer,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoSleepTimer(value)),
                ),
                if (WebDavPrefs.autoSleepTimer) ...[
                  _divider(context),
                  AppNavRow(
                    icon: Icons.bedtime_outlined,
                    title: 'webdav.auto_sleep_start'.tr(),
                    trailingText: WebDavPrefs.autoSleepStart,
                    onTap: () => _pickTime(start: true),
                  ),
                  AppNavRow(
                    icon: Icons.wb_twilight_rounded,
                    title: 'webdav.auto_sleep_end'.tr(),
                    trailingText: WebDavPrefs.autoSleepEnd,
                    onTap: () => _pickTime(start: false),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Row(
                      children: [
                        Text('webdav.auto_sleep_minutes'.tr(), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context))),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final minutes in _autoSleepChoices)
                                ChoiceChip(
                                  label: Text(
                                    '$minutes',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: WebDavPrefs.autoSleepMinutes == minutes
                                          ? Theme.of(context).colorScheme.primary
                                          : AppUi.textSecondary(context),
                                    ),
                                  ),
                                  selected: WebDavPrefs.autoSleepMinutes == minutes,
                                  selectedColor: AppUi.primaryContainer(context),
                                  backgroundColor: AppUi.fillColor(context),
                                  showCheckmark: false,
                                  side: BorderSide(
                                    color: WebDavPrefs.autoSleepMinutes == minutes
                                        ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.5)
                                        : Colors.transparent,
                                  ),
                                  onSelected: (_) => setState(
                                    () => WebDavPrefs.setAutoSleepTimerConfig(
                                      start: WebDavPrefs.autoSleepStart,
                                      end: WebDavPrefs.autoSleepEnd,
                                      minutes: minutes,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                _divider(context),
                AppSwitchRow(
                  icon: Icons.visibility_off_outlined,
                  title: 'webdav.idle_sleep'.tr(),
                  subtitle: 'webdav.idle_sleep_sub'.tr(),
                  value: WebDavPrefs.idleSleep,
                  onChanged: (value) {
                    setState(() => WebDavPrefs.setIdleSleep(value));
                    WebDavSleepTimer.refreshIdleTimer();
                  },
                ),
                if (WebDavPrefs.idleSleep) ...[
                  _divider(context),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Row(
                      children: [
                        Text(
                          'webdav.idle_sleep_minutes'.tr(),
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final minutes in _autoSleepChoices)
                                ChoiceChip(
                                  label: Text(
                                    '$minutes',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: WebDavPrefs.idleSleepMinutes == minutes
                                          ? Theme.of(context).colorScheme.primary
                                          : AppUi.textSecondary(context),
                                    ),
                                  ),
                                  selected: WebDavPrefs.idleSleepMinutes == minutes,
                                  selectedColor: AppUi.primaryContainer(context),
                                  backgroundColor: AppUi.fillColor(context),
                                  showCheckmark: false,
                                  side: BorderSide(
                                    color: WebDavPrefs.idleSleepMinutes == minutes
                                        ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.5)
                                        : Colors.transparent,
                                  ),
                                  onSelected: (_) {
                                    setState(() => WebDavPrefs.setIdleSleepMinutes(minutes));
                                    WebDavSleepTimer.refreshIdleTimer();
                                  },
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                _divider(context),
                AppSwitchRow(
                  icon: Icons.vibration,
                  title: 'webdav.shake_extend_sleep'.tr(),
                  subtitle: 'webdav.shake_extend_sleep_sub'.tr(),
                  value: WebDavPrefs.shakeToExtendSleep,
                  onChanged: (value) {
                    setState(() => WebDavPrefs.setShakeToExtendSleep(value));
                    WebDavSleepTimer.refreshShakeSetting();
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _divider(BuildContext context) =>
      Padding(padding: const EdgeInsets.only(left: 72), child: Divider(height: 1, color: AppUi.divider(context)));
}
