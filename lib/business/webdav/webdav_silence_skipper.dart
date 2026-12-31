import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/background/background_task_scheduler.dart';
import 'package:echoread/business/player/playback_controller.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_scan.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart' show AudioPlayer, PlayerState, ProcessingState;

/// 静音跳过 + 响度均衡（衰减式）的运行时。
///
/// 挂在全局唯一的 1 秒位置节拍（[WebDavPositionTicker]）上，每拍：
///   * 当前书开了「跳过静音」且段表已扫描 → 播放位置落进静音段就 seek 到段尾；
///   * 当前书开了「响度均衡」且扫描测得整册偏响 → 音量按比例压下来（每本书
///     只在开播/换书时设一次，不逐拍刷，跟睡眠定时的渐弱互不打架——渐弱把
///     当前音量当基准，基准就是均衡后的音量）。
///
/// 每书开关存在跳过片头片尾的同一份设置里（[WebDavSkipSettings]）。
class WebDavSilenceSkipper {
  WebDavSilenceSkipper._();

  static AudioPlayer? _player;
  static StreamSubscription<Duration>? _tickSub;
  static StreamSubscription<PlayerState>? _stateSub;

  /// 上一拍的书键：换书时重置音量/防抖状态。
  static String? _lastBookKey;

  /// 上一拍的文件：同书换集也要重置静音 seek 防抖（新集同毫秒目标不能被旧集吞）。
  static String? _lastFileKey;

  /// 刚 seek 过的目标（毫秒）：seek 生效前的重复节拍不再跳。
  static int? _lastSeekTarget;

  /// 已经排进统一播放器控制器的静音 seek 目标（毫秒）：同一目标在生效前不重复排队。
  static int? _pendingSeekTarget;

  /// 响度音量已经应用到的书键。
  static String? _loudnessAppliedKey;

  /// 当前是否真的把播放音量压低过（响度均衡）。和 [_loudnessAppliedKey] 分开：
  /// 改设置时会把 key 清空强制重算，但「曾经压低过」这个事实要留着，否则
  /// 关掉响度均衡后音量会一直停在低值。
  static bool _volumeAttenuated = false;

  /// 本次运行已经扫出来的段表（键：`书路径|相对文件路径`）。
  ///
  /// 不依赖磁盘缓存：刚打开开关、缓存还没落盘或写盘失败时，本进程也要能
  /// 立刻用它跳静音/压响度。
  static final Map<String, WebDavAudioScanTable> _tables = <String, WebDavAudioScanTable>{};

  /// 正在后台扫描的文件，避免每个节拍重复触发。
  static final Set<String> _scanning = <String>{};

  /// 扫过但没结果的键（文件还没缓存/损坏）：30 秒内不反复试。
  static final Map<String, DateTime> _scanTriedAt = <String, DateTime>{};

  /// 段表内存缓存只缓存命中：没有段表时（没缓存/版本对不上/平台不支持扫描）
  /// 磁盘上也不会有，却会在每个 1 秒节拍上重复同步读盘。这里记下落空的时间，
  /// [_tableMissTtl] 内不再重读。
  static final Map<String, DateTime> _tableMissAt = <String, DateTime>{};
  static const Duration _tableMissTtl = Duration(seconds: 30);

  static String _tableKey(String scope, String bookPath, String relPath, String version) =>
      '$scope|$bookPath|$relPath|$version';

  /// 段表的内存/负缓存键必须带文件版本：服务器原地换文件后，旧表不能再命中。
  static String _versionOf(WebDavEntry entry) =>
      '${entry.etag.trim()}|${entry.lastModified.trim()}|${entry.contentLength ?? 0}';

  static String _hrefOf(String bookPath, String relPath) =>
      relPath.startsWith('$bookPath/') ? relPath : '$bookPath/$relPath';

  /// 当前播放的书属于哪个书库：优先用播放队列里的 scope。切了服务器但还在
  /// 播上一台的书时，当前配置已经指向新服务器，不能拿它当这本书的身份——
  /// 否则两台服务器同路径的书会共用一份段表。
  static String? _scopeKeyOf() {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final scope = extras['webdavScopeKey'];
    if (scope is String && scope.isNotEmpty) return scope;
    final config = WebDavStore.loadConfig();
    return config == null ? null : WebDavApi(config).scopeKey;
  }

  /// 测试注入。
  @visibleForTesting
  static WebDavSkipSettings? Function(String bookKey)? settingsForTesting;

  @visibleForTesting
  static WebDavAudioScanTable? Function(String bookKey, String filePath)? tableForTesting;

  @visibleForTesting
  static Future<void> Function(double volume)? setVolumeForTesting;

  /// main() 里调一次。
  static void init(AudioPlayer player) {
    _player = player;
    WebDavPositionTicker.ensure(player);
    _tickSub?.cancel();
    _tickSub = WebDavPositionTicker.ticks.listen((position) => _onTick(position));
    _stateSub?.cancel();
    _stateSub = player.playerStateStream.listen((state) {
      // 每次开播都把当前书的响度系数重新套一遍（换书/重开都会走到这里）。
      if (state.playing) _applyLoudness();
    });
  }

  /// 测试/换书后复位运行态。
  /// 跳过设置缓存：1 秒一个位置节拍，不能每秒 SharedPreferences + JSON。
  /// 用户在面板里改过设置（revision 变化）立刻失效。
  static String? _settingsKey;
  static int _settingsRevision = -1;
  static WebDavSkipSettings? _settingsValue;

  @visibleForTesting
  static void resetRuntime() {
    _lastBookKey = null;
    _lastFileKey = null;
    _lastSeekTarget = null;
    _pendingSeekTarget = null;
    _loudnessAppliedKey = null;
    _volumeAttenuated = false;
    _lastAppliedMode = null;
    _tables.clear();
    _scanning.clear();
    _scanTriedAt.clear();
    _tableMissAt.clear();
    _settingsKey = null;
    _settingsRevision = -1;
    _settingsValue = null;
  }

  static String? _bookKey() {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    return WebDavPlayback.skipBookKey(extras);
  }

  /// 当前播放的书路径（段表缓存和内存表都按它区分，避免同名文件串表）。
  static String? _bookPathOf() {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final path = extras['webdavBookPath'];
    return path is String && path.isNotEmpty ? path : null;
  }

  static String? _filePath() {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final path = extras['webdavFilePath'];
    return path is String && path.isNotEmpty ? path : null;
  }

  static WebDavSkipSettings? _settingsOf(String? bookKey) {
    final override = settingsForTesting;
    if (override != null) return override(bookKey ?? '');
    if (bookKey == null) return null;
    final scope = _scopeKeyOf();
    final key = '${scope ?? ''}|$bookKey';
    if (_settingsKey == key && _settingsRevision == WebDavStore.skipSettingsRevision) {
      return _settingsValue;
    }
    _settingsKey = key;
    _settingsRevision = WebDavStore.skipSettingsRevision;
    _settingsValue = WebDavStore.loadSkip(bookKey, scopeKey: scope);
    return _settingsValue;
  }

  /// 当前文件带版本信息的 entry：段表缓存必须按 ETag/大小判断是否过期。
  static WebDavEntry _entryOf(String bookPath, String relPath) {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final current = extras['webdavFilePath'];
    final same = current is String && current == relPath;
    final etag = same && extras['webdavETag'] is String ? extras['webdavETag'] as String : '';
    final lm = same && extras['webdavLastModified'] is String ? extras['webdavLastModified'] as String : '';
    final size = same && extras['webdavContentLength'] is num
        ? (extras['webdavContentLength'] as num).toInt()
        : null;
    return WebDavEntry(
      hrefPath: _hrefOf(bookPath, relPath),
      name: relPath,
      isCollection: false,
      etag: etag,
      lastModified: lm,
      contentLength: size != null && size > 0 ? size : null,
    );
  }

  static WebDavAudioScanTable? _tableOf(String? bookKey, String? filePath) {
    final override = tableForTesting;
    if (override != null) return override(bookKey ?? '', filePath ?? '');
    if (bookKey == null || filePath == null) return null;
    final bookPath = _bookPathOf();
    if (bookPath == null) return null;
    final scope = _scopeKeyOf();
    if (scope == null) return null;
    final entry = _entryOf(bookPath, filePath);
    final version = _versionOf(entry);
    final key = _tableKey(scope, bookPath, filePath, version);
    final memory = _tables[key];
    if (memory != null) return memory;
    final now = DateTime.now();
    final missedAt = _tableMissAt[key];
    if (missedAt != null && now.difference(missedAt) < _tableMissTtl) return null;
    // 用整条 href 做缓存键：不同书里的 `01.mp3` 不能共用一份段表。
    final loaded = WebDavAudioScan.loadCached(scope, entry);
    // 读盘是同步的：每秒一个节拍不能每次都 readAsStringSync + JSON 解析。
    if (loaded != null) {
      if (_tables.length > 32) _tables.remove(_tables.keys.first);
      _tables[key] = loaded;
      return loaded;
    }
    // 长时间听书会累积很多「没有段表」的集：超上限淘汰最旧的，别无限涨。
    if (_tableMissAt.length > 64) _tableMissAt.remove(_tableMissAt.keys.first);
    _tableMissAt[key] = now;
    return null;
  }

  /// 换集/换书时如果这一集还没有段表，后台补扫一次（只扫已缓存的文件）。
  static void _scanIfNeeded(String scope, String bookPath, String filePath) {
    if (AppLifecycle.backgrounded) return;
    // 后台批量活统一走调度器：低电量让路、与自动缓存/备份/体检互斥；
    // 用户手动点开关触发的 scanCurrentBook 不受影响。
    if (!BackgroundTaskScheduler.policyAllows(BackgroundTaskKind.scan)) return;
    final entry = _entryOf(bookPath, filePath);
    final key = _tableKey(scope, bookPath, filePath, _versionOf(entry));
    if (_tables.containsKey(key) || _scanning.contains(key)) return;
    // 没缓存/扫不出结果的集每 30 秒才再试一次：不能每个节拍都去 stat 一遍。
    final triedAt = _scanTriedAt[key];
    if (triedAt != null && DateTime.now().difference(triedAt) < const Duration(seconds: 30)) return;
    if (_tables.length > 32) _tables.remove(_tables.keys.first);
    // 一次只扫一个：解码整集很吃 CPU，别在听书时同时跑几路。
    if (_scanning.isNotEmpty) return;
    _scanTriedAt[key] = DateTime.now();
    // 长时间听书会累积很多「扫不出结果」的集：超上限淘汰最旧的，别无限涨。
    if (_scanTriedAt.length > 64) _scanTriedAt.remove(_scanTriedAt.keys.first);
    unawaited(BackgroundTaskScheduler.instance.schedule(
      key: 'silence:$key',
      kind: BackgroundTaskKind.scan,
      task: () async {
        // 排队期间可能已被手动扫描/别的节拍扫完；真正开扫前必须复查并原子占位，
        // 否则原生层新扫描会取消正在跑的扫描，两路还会互写缓存。
        if (_tables.containsKey(key)) return;
        if (!_scanning.add(key)) return;
        try {
          await _scanOne(scope, bookPath, filePath, entry);
        } finally {
          _scanning.remove(key);
        }
      },
    ));
  }

  static Future<void> _scanOne(String scope, String bookPath, String relPath, WebDavEntry entry) async {
    final config = WebDavStore.loadConfig();
    if (config == null) return;
    try {
      final table = await WebDavAudioScan.scanFile(
        config,
        bookPath,
        entry,
        scopeKey: scope,
      );
      if (table != null) {
        final key = _tableKey(scope, bookPath, relPath, _versionOf(entry));
        _tables[key] = table;
      }
    } catch (_) {
      // 静默：没缓存/通道不在/文件损坏都只是这一集没有段表，不影响播放。
    }
  }

  /// 测试入口：直接打一拍位置节拍（与 1 秒位置流同一条链）。
  @visibleForTesting
  static void tickForTesting(Duration position) => _onTick(position);

  static void _onTick(Duration position) {
    final bookKey = _bookKey();
    final filePath = _filePath();
    final settings = _settingsOf(bookKey);
    // 换集（同书不同文件）也重置防抖：新集的静音段目标可能和上一集相同。
    if (filePath != _lastFileKey) {
      _lastFileKey = filePath;
      _lastSeekTarget = null;
      _pendingSeekTarget = null;
    }
    // 开关开着、这一集还没有段表：趁现在（本地已缓存时）后台扫一次，
    // 后续集数在播放/缓存推进时自然补齐。
    if (settings != null &&
        (settings.skipSilence || settings.loudnessNormalize || settings.volumeBoostLevel > 0) &&
        filePath != null) {
      final bookPath = _bookPathOf();
      final scope = _scopeKeyOf();
      if (bookPath != null && scope != null) _scanIfNeeded(scope, bookPath, filePath);
    }

    // 换书：清掉响度音量（回到默认），重置防抖。
    if (bookKey != _lastBookKey) {
      _lastBookKey = bookKey;
      _lastSeekTarget = null;
      if (_volumeAttenuated) {
        _volumeAttenuated = false;
        _loudnessAppliedKey = null;
        // 睡眠定时渐弱期间让位：由定时结束/取消时统一恢复音量。
        if (!WebDavSleepTimer.isFading) unawaited(PlayerUtils.setVolume(1.0));
      }
      // 换书/重启：语音增强要按这本书自己的设置重新套（不能只在面板里切）。
      applyVoiceEnhance(settings?.voiceEnhance == true);
    }

    // 跳静音：节拍只在播放时来，暂停时整条链自然停。
    if (settings != null && settings.skipSilence && bookKey != null && filePath != null) {
      final table = _tableOf(bookKey, filePath);
      final target = silenceSeekTargetMs(
        segmentsMs: table?.segments,
        positionMs: position.inMilliseconds,
        lastSeekTargetMs: _lastSeekTarget,
      );
      if (target != null) {
        final player = _player;
        if (player == null) return;
        // just_audio 的 seek 在 loading 态是静默空操作、completed 态不出声：
        // 别把目标记成「已跳」，下一拍再跳，否则静音段会漏过去。
        if (player.processingState == ProcessingState.loading ||
            player.processingState == ProcessingState.completed) {
          return;
        }
        // 同一目标已经排在队列里就不用再排一遍（位置节拍每秒一次）。
        if (_pendingSeekTarget == target) return;
        _pendingSeekTarget = target;
        // ❗静音跳转必须走统一播放器控制器（PlaybackController.serialized）：
        // 直接 player.seek() 会和切集/重连/起播的 seek 在原生层交错。
        // 而且目标只对「算它时的那一集」有效：等锁期间用户可能已经切集/换书，
        // 进队列后要再核一次身份，上一集的静音目标绝不能用在新集上。
        final expectItemId = PlayerUtils.getCurrentMediaItem()?.id;
        final expectBook = _bookPathOf();
        final expectFile = filePath;
        final queuedPositionMs = player.position.inMilliseconds;
        unawaited(PlaybackController.serialized('silence-skip', () async {
          if (_pendingSeekTarget == target) _pendingSeekTarget = null;
          // 目标集已经变了（切集/换书）：这个静音目标作废。
          if (_bookPathOf() != expectBook || _filePath() != expectFile) {
            LogUtils.logw('WEBDAV', 'silence skip dropped: episode changed while queued');
            return false;
          }
          final nowItemId = PlayerUtils.getCurrentMediaItem()?.id;
          if (expectItemId != null && nowItemId != expectItemId) {
            LogUtils.logw('WEBDAV', 'silence skip dropped: media item changed while queued');
            return false;
          }
          // 等锁期间位置大幅变了（用户拖动 / 自然播到别的段）：用当前真实位置重算
          // 目标，旧目标不再成立就作废（否则会把用户刚拖到的位置拉回旧静音段尾）。
          // 小于抖动阈值的位移不重算，避免正常播放推进的毫秒级抖动误丢目标。
          final nowPositionMs = player.position.inMilliseconds;
          if ((nowPositionMs - queuedPositionMs).abs() >= 200) {
            final stillTarget = silenceSeekTargetMs(
              segmentsMs: table?.segments,
              positionMs: nowPositionMs,
              lastSeekTargetMs: _lastSeekTarget,
            );
            if (stillTarget != target) {
              LogUtils.logw('WEBDAV', 'silence skip dropped: position changed while queued');
              return false;
            }
          }
          // loading 上 seek 会静默空操作、completed 上不出声：让下一拍再来。
          if (player.processingState == ProcessingState.loading ||
              player.processingState == ProcessingState.completed) {
            return false; // 下一拍再来
          }
          try {
            await player.seek(Duration(milliseconds: target));
          } catch (e) {
            // 切集边界上 seek 失败不能成为未捕获异步异常。
            LogUtils.logw('WEBDAV', 'silence skip seek failed: $e');
            return false;
          }
          _lastSeekTarget = target;
          return true;
        }));
        return;
      }
    }
    _applyLoudness();
  }

  /// 响度均衡：每本书只设一次音量；测不到响度或没开 → 回到默认音量。
  static void _applyLoudness() {
    // 睡眠定时最后 30 秒在渐弱：此时改音量（压低/恢复）会把快睡着的人吵醒。
    // 渐弱结束后由定时器恢复原始音量，下一拍再按需重新均衡。
    if (WebDavSleepTimer.isFading) return;
    final bookKey = _bookKey();
    final settings = _settingsOf(bookKey);
    final filePath = _filePath();
    // 响度均衡或音量增益开着时才需要段表里的平均响度。
    final needsMean = settings != null && (settings.loudnessNormalize || settings.volumeBoostLevel > 0);
    final meanDbfs = (needsMean && bookKey != null) ? _tableOf(bookKey, filePath)?.meanDbfs : null;
    final loudness = (settings?.loudnessNormalize ?? false) ? loudnessVolumeFactor(meanDbfs) : 1.0;
    final boostDb = settings == null ? null : volumeBoostGainDb(meanDbfs, boostLevel: settings.volumeBoostLevel);
    final boost = boostDb == null ? 1.0 : math.pow(10.0, boostDb / 20).toDouble();
    // iOS AVPlayer 音量上限是 1.0：boost 只能把「被响度均衡压低」的音量补回来，
    // 真正的放大要靠系统媒体音量/原生引擎（设置页已写明）。
    final want = (loudness * boost).clamp(0.0, 1.0).toDouble();
    if (want < 1.0) {
      // 按「书 + 集」判重：同一本书不同集的平均响度不同，换集必须重新设音量。
      final appliedKey = '$bookKey|${filePath ?? ''}';
      if (_loudnessAppliedKey == appliedKey) return;
      _loudnessAppliedKey = appliedKey;
      _volumeAttenuated = true;
      final setVolume = setVolumeForTesting;
      if (setVolume != null) {
        unawaited(setVolume(want));
      } else {
        unawaited(PlayerUtils.setVolume(want));
      }
    } else if (_volumeAttenuated) {
      _volumeAttenuated = false;
      _loudnessAppliedKey = null;
      final setVolume = setVolumeForTesting;
      if (setVolume != null) {
        unawaited(setVolume(1.0));
      } else {
        unawaited(PlayerUtils.setVolume(1.0));
      }
    }
  }

  /// 跳过面板改完设置：立刻重算音量/增益，并把语音增强模式套上。
  static void onSettingsChanged() {
    _loudnessAppliedKey = null;
    final settings = _settingsOf(_bookKey());
    applyVoiceEnhance(settings?.voiceEnhance == true);
    _applyLoudness();
  }

  /// 语音增强：切 iOS AudioSession 到 spokenAudio 模式（人声频段优化）。
  /// 走原生通道；通道不在（Android/测试）静默失败。
  /// 值没变就不发：原生侧对任意 setMode 都 setActive(true)，暂停/没在播时
  /// 重复发会白白抢占音频会话、打断别的 App 的声音（换书首拍曾每次都发）。
  static String? _lastAppliedMode;
  static void applyVoiceEnhance(bool enabled) {
    final mode = enabled ? 'spokenAudio' : 'default';
    if (mode == _lastAppliedMode) return;
    _lastAppliedMode = mode;
    const channel = MethodChannel('echoread/audio_mode');
    unawaited(channel
        .invokeMethod<void>('setMode', mode)
        .catchError((Object _) {}));
  }

  /// 打开「跳过静音 / 响度均衡」时触发一次扫描（本书已缓存才能扫；没缓存/
  /// 通道不在都静默失败——开关保持开，下次开播有表了自然生效）。
  static Future<void> scanCurrentBook(String bookPath) async {
    final config = WebDavStore.loadConfig();
    if (config == null) return;
    // 正在播的书可能属于上一台服务器：优先用播放队列里的 scope。
    final scope = _scopeKeyOf() ?? WebDavApi(config).scopeKey;
    final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scope);
    if (dir == null) return;
    final bookKey = _bookKey() ?? bookPath;
    final settings = _settingsOf(bookKey);
    if (settings == null || (!settings.skipSilence && !settings.loudnessNormalize && settings.volumeBoostLevel == 0)) return;
    // 只扫当前正在播的那个文件；整本扫太重，后续集数由播放节拍逐步补齐。
    final filePath = _filePath();
    if (filePath == null) return;
    final entry = _entryOf(bookPath, filePath);
    final key = _tableKey(scope, bookPath, filePath, _versionOf(entry));
    if (!_scanning.add(key)) return; // 原子占位：已有同文件在扫/在排，不重复
    try {
      await _scanOne(scope, bookPath, filePath, entry);
    } finally {
      _scanning.remove(key);
    }
  }
}
