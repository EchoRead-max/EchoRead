import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/utils/sp_utils.dart';

/// WebDAV 听书的行为开关。默认值就是推荐值，没设置过时读默认。
class WebDavPrefs {
  WebDavPrefs._();

  static const String _keyAutoCache = 'webdav_auto_cache';
  static const String _keyWifiOnly = 'webdav_wifi_only';
  static const String _keyAutoDeleteFinished = 'webdav_auto_delete_finished';
  static const String _keyResumeOnLaunch = 'webdav_autoplay_on_launch';
  static const String _keyAutoRewind = 'webdav_auto_rewind';
  static const String _keyRewindSeconds = 'webdav_rewind_seconds';
  static const String _keyShakeToExtendSleep = 'webdav_sleep_shake_extend';
  static const String _keyAutoSleepTimer = 'webdav_auto_sleep_timer';
  static const String _keyAutoSleepStart = 'webdav_auto_sleep_start';
  static const String _keyAutoSleepEnd = 'webdav_auto_sleep_end';
  static const String _keyAutoSleepMinutes = 'webdav_auto_sleep_minutes';
  static const String _keyWarnCellularDownload = 'webdav_warn_cellular_download';
  static const String _keyWarnCellularPlayback = 'webdav_warn_cellular_playback';
  static const String _keyLastSleepMinutes = 'webdav_last_sleep_minutes';

  /// 暂停超过这个时长再恢复播放，就自动回退几秒帮用户接上上文。
  static const Duration rewindThreshold = Duration(seconds: 60);

  /// 智能曲线回退的最大秒数（默认 10s，设置页可调）。
  static const List<int> rewindSecondsChoices = <int>[5, 10, 15, 30, 60];
  static const int defaultRewindSeconds = 10;

  static int get rewindSeconds {
    final value = SPUtils.prefs?.getInt(_keyRewindSeconds) ?? defaultRewindSeconds;
    return value < 1 || value > 120 ? defaultRewindSeconds : value;
  }

  static void setRewindSeconds(int value) => SPUtils.prefs?.setInt(_keyRewindSeconds, value);

  /// 睡眠定时摇一摇延时/唤醒：只在最后 30s 渐弱窗口与停播后 30s 内监听，
  /// 其余时间完全不接传感器，防夜间翻身误触。
  static bool get shakeToExtendSleep => _flag(_keyShakeToExtendSleep, true);

  static void setShakeToExtendSleep(bool value) =>
      SPUtils.prefs?.setBool(_keyShakeToExtendSleep, value);

  static bool _flag(String key, bool fallback) =>
      SPUtils.prefs?.getBool(key) ?? fallback;

  // ------------------------------------------------------------ 缓存

  /// 播放时在后台把整本书缓存下来。
  static bool get autoCache => _flag(_keyAutoCache, true);

  static void setAutoCache(bool value) => SPUtils.prefs?.setBool(_keyAutoCache, value);

  /// 自动缓存只在 Wi-Fi 下进行。手动点「缓存全书」不受此限制。
  static bool get wifiOnly => _flag(_keyWifiOnly, true);

  static void setWifiOnly(bool value) => SPUtils.prefs?.setBool(_keyWifiOnly, value);

  /// 在移动网络下手动点「缓存」要不要先问一句。默认问。
  /// （「仅 Wi-Fi」只管自动缓存；手动缓存可以走流量，只是提醒一下。）
  static bool get warnOnCellularDownload => _flag(_keyWarnCellularDownload, true);

  static void setWarnOnCellularDownload(bool value) =>
      SPUtils.prefs?.setBool(_keyWarnCellularDownload, value);

  /// 在移动网络下播放没缓存的书之前提醒一句（会耗流量）。默认提醒。
  static bool get warnOnCellularPlayback => _flag(_keyWarnCellularPlayback, true);

  static void setWarnOnCellularPlayback(bool value) =>
      SPUtils.prefs?.setBool(_keyWarnCellularPlayback, value);

  /// 整本听完的书，下次换书或重启时自动删掉缓存。
  static bool get autoDeleteFinished => _flag(_keyAutoDeleteFinished, true);

  static void setAutoDeleteFinished(bool value) =>
      SPUtils.prefs?.setBool(_keyAutoDeleteFinished, value);

  static const String _keyCacheLimitMb = 'webdav_cache_limit_mb';

  /// 缓存总量上限（MB）；0 = 不限（默认，避免静默删用户数据）。
  /// 设了上限后按最后收听时间淘汰旧缓存，正在播放/下载的书不动。
  static int get cacheLimitMb => SPUtils.prefs?.getInt(_keyCacheLimitMb) ?? 0;

  static void setCacheLimitMb(int value) => SPUtils.prefs?.setInt(_keyCacheLimitMb, value);

  // ------------------------------------------------------------ 播放

  /// 启动时恢复上次的书并直接播放；关掉时只恢复到暂停状态。
  static bool get resumeOnLaunch => _flag(_keyResumeOnLaunch, true);

  static void setResumeOnLaunch(bool value) =>
      SPUtils.prefs?.setBool(_keyResumeOnLaunch, value);

  /// 暂停超过 [rewindThreshold] 后恢复播放时回退 [rewindSeconds] 秒。
  static bool get autoRewind => _flag(_keyAutoRewind, true);

  static void setAutoRewind(bool value) => SPUtils.prefs?.setBool(_keyAutoRewind, value);

  static const String _keyPrivacyMode = 'webdav_privacy_mode';

  /// 隐私模式：锁屏/通知里不显示书名、集名和封面（下次开播生效）。
  static bool get privacyMode => _flag(_keyPrivacyMode, false);

  static void setPrivacyMode(bool value) => SPUtils.prefs?.setBool(_keyPrivacyMode, value);

  // ------------------------------------------------------------ 更新提醒

  static const String _keyChangeMonitor = 'webdav_change_monitor';

  /// 服务器上的书有更新（添了新的一集、换了文件、书架新来了书）时提醒。
  /// 只查在听的书和书架，每个目录先问标识、没变就不列。默认开。
  static bool get changeMonitor => _flag(_keyChangeMonitor, true);

  static void setChangeMonitor(bool value) => SPUtils.prefs?.setBool(_keyChangeMonitor, value);

  static const String _keyEnergySaver = 'webdav_energy_saver';

  /// 低电量模式（iOS 低电量 / Android 省电）时，自动缓存、更新检查、音频体检
  /// 这类后台批量网络活动自动让路；手动操作不受影响。默认开。
  static bool get energySaver => _flag(_keyEnergySaver, true);

  static void setEnergySaver(bool value) => SPUtils.prefs?.setBool(_keyEnergySaver, value);

  static const String _keySmartPower = 'webdav_smart_power';

  /// 智能节能：电量 ≤15% 且没充电、或设备明显发热时，自动缓存/更新检查/
  /// 体检/静音扫描也暂停；手动操作不受影响。默认开。
  static bool get smartPower => _flag(_keySmartPower, true);

  static void setSmartPower(bool value) => SPUtils.prefs?.setBool(_keySmartPower, value);

  static const String _keyCoverSync = 'webdav_cover_sync';

  /// 刮削/内嵌/自定义封面自动写回 WebDAV 书目录（cover.jpg）。默认开。
  static bool get coverSync => _flag(_keyCoverSync, true);

  static void setCoverSync(bool value) => SPUtils.prefs?.setBool(_keyCoverSync, value);

  static const String _keyCoverSyncOverwrite = 'webdav_cover_sync_overwrite';

  /// 允许覆盖服务器上已有的 cover.jpg。folder/front 永远不动。默认关。
  static bool get coverSyncOverwrite => _flag(_keyCoverSyncOverwrite, false);

  static void setCoverSyncOverwrite(bool value) => SPUtils.prefs?.setBool(_keyCoverSyncOverwrite, value);

  static const String _keyAutoBackup = 'webdav_auto_backup';

  /// 暂停播放后自动把进度备份到书库根目录（一天最多一次，只在自动下载放行的
  /// 网络下传）。手动「备份到服务器」不受这个开关限制。默认开。
  static bool get autoBackup => _flag(_keyAutoBackup, true);

  static void setAutoBackup(bool value) => SPUtils.prefs?.setBool(_keyAutoBackup, value);

  // ------------------------------------------------------------ 按集号重排

  static const String _keyEpisodeSort = 'webdav_episode_sort_';

  /// 某本书的「按集号重排播放顺序」开关（只影响本次播放清单的顺序，缓存/离线
  /// 重建的排序规则不动）。按书记忆，按书库隔离。
  static bool episodeSortOf(String bookPath, {required String scopeKey}) =>
      SPUtils.prefs?.getBool('$_keyEpisodeSort$scopeKey${WebDavApi.djb2Hex(bookPath)}') ?? false;

  static Future<void> setEpisodeSort(String bookPath, bool value, {required String scopeKey}) async {
    await SPUtils.prefs?.setBool('$_keyEpisodeSort$scopeKey${WebDavApi.djb2Hex(bookPath)}', value);
  }


  // ------------------------------------------------------ 睡前自动定时

  /// 在设定时段内开始播放时自动开启睡眠定时。
  static bool get autoSleepTimer => _flag(_keyAutoSleepTimer, false);

  static void setAutoSleepTimer(bool value) =>
      SPUtils.prefs?.setBool(_keyAutoSleepTimer, value);

  /// `HH:mm` 格式。
  static String get autoSleepStart => SPUtils.prefs?.getString(_keyAutoSleepStart) ?? '22:00';

  static String get autoSleepEnd => SPUtils.prefs?.getString(_keyAutoSleepEnd) ?? '06:00';

  static int get autoSleepMinutes => SPUtils.prefs?.getInt(_keyAutoSleepMinutes) ?? 30;

  static const String _keyIdleSleep = 'webdav_idle_sleep';
  static const String _keyIdleSleepMinutes = 'webdav_idle_sleep_minutes';

  /// 播放中长时间没有操作（播放/暂停/拖动）就自动暂停。默认关：听书本来就
  /// 很少碰手机，别默认把用户停掉。
  static bool get idleSleep => _flag(_keyIdleSleep, false);

  static void setIdleSleep(bool value) => SPUtils.prefs?.setBool(_keyIdleSleep, value);

  static int get idleSleepMinutes => SPUtils.prefs?.getInt(_keyIdleSleepMinutes) ?? 90;

  static void setIdleSleepMinutes(int value) => SPUtils.prefs?.setInt(_keyIdleSleepMinutes, value);

  /// 上次在睡眠定时面板里选的分钟数，面板里把它标成「上次」。
  static int get lastSleepMinutes => SPUtils.prefs?.getInt(_keyLastSleepMinutes) ?? 0;

  static Future<void> setLastSleepMinutes(int minutes) async =>
      SPUtils.prefs?.setInt(_keyLastSleepMinutes, minutes);

  static void setAutoSleepTimerConfig({
    required String start,
    required String end,
    required int minutes,
  }) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    prefs.setString(_keyAutoSleepStart, start);
    prefs.setString(_keyAutoSleepEnd, end);
    prefs.setInt(_keyAutoSleepMinutes, minutes);
  }

  static int _toMinutes(String hhmm) {
    final parts = hhmm.split(':');
    final hours = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 0;
    final minutes = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0;
    final total = hours * 60 + minutes;
    final lastMinuteOfDay = 24 * 60 - 1;
    return total < 0 ? 0 : (total > lastMinuteOfDay ? lastMinuteOfDay : total);
  }

  /// 当前时刻是否在自动定时的时段内。支持跨午夜（22:00 → 06:00）。
  static bool isWithinAutoSleepWindow(DateTime now) {
    final current = now.hour * 60 + now.minute;
    final start = _toMinutes(autoSleepStart);
    final end = _toMinutes(autoSleepEnd);
    if (start == end) return false;
    return start < end ? (current >= start && current < end) : (current >= start || current < end);
  }
}
