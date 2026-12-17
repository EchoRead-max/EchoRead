import 'package:echoread/business/utils/sp_utils.dart';

/// WebDAV 听书的行为开关。默认值就是推荐值，没设置过时读默认。
class WebDavPrefs {
  WebDavPrefs._();

  static const String _keyAutoCache = 'webdav_auto_cache';
  static const String _keyWifiOnly = 'webdav_wifi_only';
  static const String _keyAutoDeleteFinished = 'webdav_auto_delete_finished';
  static const String _keyResumeOnLaunch = 'webdav_autoplay_on_launch';
  static const String _keyAutoRewind = 'webdav_auto_rewind';
  static const String _keyAutoSleepTimer = 'webdav_auto_sleep_timer';
  static const String _keyAutoSleepStart = 'webdav_auto_sleep_start';
  static const String _keyAutoSleepEnd = 'webdav_auto_sleep_end';
  static const String _keyAutoSleepMinutes = 'webdav_auto_sleep_minutes';
  static const String _keyWarnCellularDownload = 'webdav_warn_cellular_download';
  static const String _keyWarnCellularPlayback = 'webdav_warn_cellular_playback';
  static const String _keyLastSleepMinutes = 'webdav_last_sleep_minutes';

  /// 暂停超过这个时长再恢复播放，就自动回退几秒帮用户接上上文。
  static const Duration rewindThreshold = Duration(seconds: 60);

  /// 回退秒数。
  static const int rewindSeconds = 10;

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

  // ------------------------------------------------------ 睡前自动定时

  /// 在设定时段内开始播放时自动开启睡眠定时。
  static bool get autoSleepTimer => _flag(_keyAutoSleepTimer, false);

  static void setAutoSleepTimer(bool value) =>
      SPUtils.prefs?.setBool(_keyAutoSleepTimer, value);

  /// `HH:mm` 格式。
  static String get autoSleepStart => SPUtils.prefs?.getString(_keyAutoSleepStart) ?? '22:00';

  static String get autoSleepEnd => SPUtils.prefs?.getString(_keyAutoSleepEnd) ?? '06:00';

  static int get autoSleepMinutes => SPUtils.prefs?.getInt(_keyAutoSleepMinutes) ?? 30;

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
