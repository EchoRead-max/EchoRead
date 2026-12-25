import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/foundation.dart' show visibleForTesting, VoidCallback;
import 'package:just_audio/just_audio.dart';

import 'package:echoread/business/baidu/baidu_audio_source.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/events/play_error_event.dart';
import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/utils/app_lifecycle.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_sleep_timer.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/utils/player_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/main.dart' show player, eventBus;

/// 百度网盘音频的播放收尾（不依赖 WebDAV 队列）。
///
/// 百度是普通 just_audio 队列（[MediaItem] tag，id 前缀 `baidu_`）：
/// * 切集/点播后必须先清掉 completed 残留的 playing=true，避免 just_audio
///   的 `if (playing) return` 本地短路（但不要重复 pause，也不要打断平台
///   已经无缝切好的下一集）；
/// * iOS `completed` 边界上 `player.hasNext` 常误报 false：优先用序列下标
///   判定下一集并直接 `seek(Duration.zero, index: next)`；
/// * 切换失败时做有限次数退避重试，避免锁屏偶发抖动直接停在末尾。
class BaiduPlayback {
  BaiduPlayback._();

  static bool _advancing = false;
  /// _recover 重入闸：trackState 的 idle 分支与退避定时器可能同时触发。
  static bool _recovering = false;
  /// 意图基准：错误发生时是否在播（暂停态触发的错误，恢复后保持暂停）。
  static bool _errorOccurredWhilePlaying = false;
  static Timer? _retryTimer;
  static int _retryTries = 0;
  static const int _maxRetries = 6;
  static const Duration _retryDelay = Duration(seconds: 5);

  /// 当前百度队列的快照：播放中途断流（dlink 过期/网络闪断/短读）时用它
  /// 就地重装队列续播——百度没有 WebDAV 那套 _reload/_downgradeToCache，
  /// 之前只能把错误抛给界面，播到一半就停住。
  static List<BaiduEntry>? _queue;
  static String? _queueFolder;

  static Timer? _errorTimer;
  static int _errorTries = 0;
  static const int _maxErrorRetries = 3;
  static List<Duration> _errorDelays = const [Duration(seconds: 2), Duration(seconds: 6), Duration(seconds: 15)];

  /// 恢复后自检：重装队列成功但播放器掉回 idle（原生载入失败且没走
  /// errorStream）时补一次退避，避免「界面像在播、实际没声」的静默状态。
  static Timer? _verifyTimer;

  /// 锁屏/后台自动连播后的一次性出声校验：just_audio 的 play() 在
  /// audioSession.setActive 返回 false 时会静默翻回 playing=false，
  /// fire-and-forget 的 startPlayback 捕不到，表现为下一集停在暂停态。
  static Timer? _advanceAudibleTimer;
  static int _advanceAudibleTries = 0;

  /// 这次错误发生的时刻：之后用户若主动按过暂停，退避到点不再自动续播。
  static DateTime? _lastErrorAt;

  /// 测试注入：缩短退避窗口。
  @visibleForTesting
  static void setErrorDelaysForTesting(List<Duration>? delays) {
    _errorDelays = delays ?? const [Duration(seconds: 2), Duration(seconds: 6), Duration(seconds: 15)];
  }

  static MediaItem? get currentItem {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem) return null;
    // BaiduStreamAudioSource 的 MediaItem id 固定为 baidu_<fsId>；extras 保持
    // 空（百度源与 WebDAV 进度体系解耦），这里用 id 前缀识别。
    return tag.id.startsWith('baidu_') ? tag : null;
  }

  static bool get isCurrentSource => currentItem != null;

  /// 装载队列时登记快照（baidu_folder_page 每次开播调用）。
  static void rememberQueue(String folderPath, List<BaiduEntry> entries) {
    _queueGeneration++;
    // 任何「用户主动开播/换书」都回到完整队列语义；离线子集由
    // resumeLastOnLaunch 在本方法之后显式置位。
    _partial = false;
    _fullQueue = null;
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTimer = null;
    _advanceAudibleTries = 0;
    _queue = List<BaiduEntry>.unmodifiable(entries);
    _queueFolder = folderPath;
    // 换书/重新开播：上一本的「已落盘下标」作废，否则新书恰好从同一集下标
    // （尤其 0）开始时会因为「下标没变」跳过落盘，冷启恢复成上一本。
    _lastPersistedIndex = null;
    // 用户重新开播/换书：上一本的「等网自动续播 / 重新授权续播」意图作废。
    _stoppedByError = false;
    _stoppedAt = null;
    _stoppedByAuthError = false;
    _resetErrorState();
  }

  // -------------------------------------------------------- 冷启恢复（上次在听）

  /// 「上次在听」的 SP 记录。百度开播时写入并清掉 WebDAV 的 lastPlaying
  /// （两者互斥：启动恢复只认「最后听的那个源」，否则听百度书杀 App 重开
  /// 会错播上一本 WebDAV 书）。
  static const String _lastKey = 'baidu_last_playing';

  /// 已落盘的「上次在听」集下标：currentIndex 变化时只写一次，避免
  /// 每次状态事件都序列化整份清单。
  static int? _lastPersistedIndex;

  /// 上次把播放位置落盘的时间：播放中按 5 秒节流，暂停/退后台立即补存。
  static DateTime? _lastPositionSavedAt;
  static const Duration _positionSaveGap = Duration(seconds: 5);

  /// 当前播放序列是不是「离线缓存子集」。[_fullQueue] 是升级回完整队列用的
  /// 快照。子集下标与完整队列无关：partial 期间禁止写「上次在听」（否则会
  /// 把完整快照覆盖成只剩缓存的那几集），网络恢复后按 fsId 找回当前集再升级。
  static bool _partial = false;
  static List<BaiduEntry>? _fullQueue;
  static bool _upgrading = false;

  /// 队列代数：rememberQueue/forgetQueue 每次 +1。异步升级用它判断
  /// 「升级期间用户是不是换了书」，避免升级结果覆盖新书。
  static int _queueGeneration = 0;

  /// 串行化所有会改写播放器队列的异步装载（冷启恢复 / 离线子集升级 / 用户开播），
  /// 避免两个 await setAudioSources 交错时后完成的旧队列把新书盖掉。
  static Future<void> _queueWriteTail = Future.value();

  static Future<T> runQueueWrite<T>(Future<T> Function() body) {
    final previous = _queueWriteTail;
    final done = Completer<void>();
    _queueWriteTail = done.future;
    return Future<T>.sync(() async {
      try {
        await previous;
        return await body();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    });
  }

  @visibleForTesting
  static bool get partialForTesting => _partial;

  @visibleForTesting
  static int get queueLengthForTesting => _queue?.length ?? 0;

  /// 是否存有「上次在听」的百度书（main 启动分流用）。
  static bool get hasLastPlaying {
    final raw = SPUtils.prefs?.getString(_lastKey);
    return raw != null && raw.isNotEmpty;
  }

  /// 清掉「上次在听」记录（退出登录、记录损坏时用）。
  static void clearLastPlaying() {
    SPUtils.prefs?.remove(_lastKey);
  }

  static void saveLastPlaying({
    required String folderPath,
    required List<BaiduEntry> entries,
    required int index,
    Duration position = Duration.zero,
  }) {
    final prefs = SPUtils.prefs;
    if (prefs == null || entries.isEmpty) return;
    _lastPersistedIndex = index;
    // 换集/换书后立刻允许 5 秒节流窗口重开，让新集的位置尽快落盘，
    // 否则切集后紧接着被杀会恢复成上一次的秒数。
    _lastPositionSavedAt = null;
    final payload = <String, dynamic>{
      'folder': folderPath,
      'index': index,
      'positionMs': position.inMilliseconds,
      'at': DateTime.now().toIso8601String(),
      'entries': [
        for (final e in entries)
          {'fsId': e.fsId, 'path': e.path, 'name': e.name, 'size': e.size},
      ],
    };
    prefs.setString(_lastKey, jsonEncode(payload));
    _lastPositionSavedAt = DateTime.now();
    WebDavStore.clearLastPlaying();
  }

  /// 播放中/暂停/退后台时保存当前集位置。离线缓存子集（_partial）的下标与
  /// 完整队列无关，期间禁止写盘，避免把完整快照覆盖成子集下标。
  static void saveProgress({bool force = false}) {
    final prefs = SPUtils.prefs;
    if (prefs == null || !isCurrentSource || _partial) return;
    final folder = _queueFolder;
    final queue = _queue;
    if (folder == null || folder.isEmpty || queue == null || queue.isEmpty) return;
    final now = DateTime.now();
    if (!force &&
        _lastPositionSavedAt != null &&
        now.difference(_lastPositionSavedAt!) < _positionSaveGap) {
      return;
    }
    final raw = prefs.getString(_lastKey);
    if (raw == null || raw.isEmpty) return;
    Map<String, dynamic>? payload;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) payload = decoded;
    } catch (_) {
      return;
    }
    if (payload == null || payload['folder'] != folder) return;
    final entries = payload['entries'];
    if (entries is! List || entries.isEmpty || entries.length != queue.length) return;
    if (entries.first is Map && entries.first['fsId'] != queue.first.fsId) return;
    payload['positionMs'] = player.position.inMilliseconds;
    payload['at'] = now.toIso8601String();
    prefs.setString(_lastKey, jsonEncode(payload));
    _lastPositionSavedAt = now;
  }

  /// 退到后台/被系统回收前调用：立刻补存当前位置。
  static Future<void> flush() async {
    saveProgress(force: true);
  }

  /// 当前集变化时刷新「上次在听」；同一集不重复写盘。
  static void _persistIndexIfChanged(int? index) {
    // 子集队列的下标写回快照，会把「完整队列」覆盖成只剩缓存的那几集。
    if (_partial) return;
    if (index == null || index < 0 || index == _lastPersistedIndex) return;
    final queue = _queue;
    final folder = _queueFolder;
    if (queue == null || queue.isEmpty || folder == null || folder.isEmpty || index >= queue.length) {
      return;
    }
    // 装载/切集的过渡态会短暂报 currentIndex=0：此时还没真正落在这一集上，
    // 写盘会把用户刚听的集数覆盖成 0。只认音源已经对上当前集、且播放器
    // 已离开 idle/loading 的时刻。
    final state = player.processingState;
    if (state == ProcessingState.idle || state == ProcessingState.loading) return;
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.id != 'baidu_${queue[index].fsId}') return;
    saveLastPlaying(folderPath: folder, entries: queue, index: index);
  }

  static Map<String, dynamic>? _loadLastPlaying() {
    final raw = SPUtils.prefs?.getString(_lastKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final folder = decoded['folder'];
      final index = decoded['index'];
      final entries = decoded['entries'];
      if (folder is! String ||
          folder.isEmpty ||
          index is! int ||
          entries is! List ||
          entries.isEmpty) {
        return null;
      }
      final restored = <BaiduEntry>[];
      for (final item in entries) {
        if (item is! Map) continue;
        final m = Map<String, dynamic>.from(item);
        final fsId = m['fsId'];
        final path = m['path'] is String ? m['path'] as String : '';
        final size = m['size'] is int ? m['size'] as int : 0;
        // 空路径/0 字节是坏记录：恢复出来也播不了，跳过。
        if (path.isEmpty || size <= 0) continue;
        restored.add(BaiduEntry(
          fsId: fsId is int ? fsId : int.tryParse('$fsId') ?? 0,
          path: path,
          name: m['name'] is String ? m['name'] as String : '',
          isDirectory: false,
          size: size,
        ));
      }
      if (restored.isEmpty) return null;
      final start = index.clamp(0, restored.length - 1);
      final posMs = decoded['positionMs'];
      final positionMs = posMs is int && posMs > 0 ? posMs : 0;
      return {'folder': folder, 'index': start, 'positionMs': positionMs, 'entries': restored};
    } catch (_) {
      return null;
    }
  }

  /// 冷启恢复上次的百度书：装载队列（不自动播，除非 [autoPlay]），
  /// 登记连播快照与预取窗口。启动时被占用/没有记录就安静返回。
  ///
  /// 离线（或明确没网）时只用**有本地缓存**的集建临时队列：整条队列里没缓存
  /// 的集一请求就会失败，装进去只会让首播立刻报错。上次那一集没缓存就退回
  /// 第一个缓存集（从 0 秒，兜底不是错播）；一集都没缓存则返回 false 等网。
  /// 网络恢复后按 fsId 找回当前集并升级回完整队列。
  static Future<bool> resumeLastOnLaunch({required bool autoPlay}) async {
    final saved = _loadLastPlaying();
    if (saved == null) return false;
    // 已有别的源占住播放器：不顶掉。
    if (player.sequenceState.currentSource?.tag is MediaItem) return false;
    return runQueueWrite(() async {
      // 等锁期间可能已有别的源/用户开播占住播放器：再核一次，不顶掉。
      if (player.sequenceState.currentSource?.tag is MediaItem) return false;
      final folder = saved['folder'] as String;
      final entries = saved['entries'] as List<BaiduEntry>;
      final index = saved['index'] as int;
      final savedPositionMs = saved['positionMs'] as int;

      var queue = entries;
      var start = index;
      var partial = false;
      var initialPosition = Duration(milliseconds: savedPositionMs);
      if (WebDavNetwork.isOffline) {
        final cached = await BaiduCacheManager.instance.cachedSubsetOf(folder, entries);
        if (cached.isEmpty) {
          LogUtils.log('BAIDU', 'offline cold start: no cached episode for $folder');
          return false;
        }
        final at = cached.indexWhere((e) => e.fsId == entries[index].fsId);
        start = at >= 0 ? at : 0;
        // 子集退回第一个缓存集时不能套用上次那一集的位置，否则会从中间
        // 开始播另一集；同一集才恢复秒数。
        if (at < 0) initialPosition = Duration.zero;
        queue = cached;
        partial = true;
        LogUtils.log('BAIDU', 'offline cold start: ${cached.length}/${entries.length} cached');
      }

      final sources = <BaiduStreamAudioSource>[
        for (var i = 0; i < queue.length; i++)
          BaiduStreamAudioSource(
            fsId: queue[i].fsId,
            path: queue[i].path,
            name: queue[i].name,
            size: queue[i].size,
            privacy: WebDavPrefs.privacyMode,
            privacyTitle: '♪ ${i + 1}/${queue.length}',
          ),
      ];
      await player.setAudioSources(sources, initialIndex: start, initialPosition: initialPosition);
      rememberQueue(folder, queue);
      _partial = partial;
      _fullQueue = partial ? List<BaiduEntry>.of(entries) : null;
      _lastPersistedIndex = start;
      BaiduCacheManager.instance.setPlaylist(folderPath: folder, entries: queue, startIndex: start);
      if (autoPlay) {
        // 装载完成 playing=false：直接 play 不短路，但走 ensureAudible 统一口径。
        await PlayerUtils.ensureAudibleAfterSkip();
      }
      LogUtils.log('BAIDU', 'cold-start resume at $folder #$start${partial ? ' (cache subset)' : ''}');
      return true;
    });
  }


  /// 重新授权成功后由登录页调用：如果上一回是因授权失效停下的，
  /// 自动重装当前队列从原位置续播；否则什么都不做（不劫持其它音源）。
  static void onReauthorized() {
    if (!_stoppedByAuthError) return;
    _stoppedByAuthError = false;
    if (WebDavNetwork.isOffline || !isCurrentSource || (_queue?.isEmpty ?? true)) return;
    _errorTries = 0;
    LogUtils.log('BAIDU', 'reauthorized, auto resume playback');
    unawaited(_recover());
  }

  static void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  static Duration _errorDelayFor(int attempt) =>
      _errorDelays[attempt < _errorDelays.length ? attempt : _errorDelays.length - 1];

  static void _cancelErrorRetry() {
    _errorTimer?.cancel();
    _errorTimer = null;
  }

  static void _resetErrorState() {
    _errorTries = 0;
    _lastErrorAt = null;
    _cancelErrorRetry();
    _verifyTimer?.cancel();
    _verifyTimer = null;
  }

  static void _armErrorRetry(int attempt) {
    _cancelErrorRetry();
    _errorTimer = Timer(_errorDelayFor(attempt), () {
      _errorTimer = null;
      unawaited(_recover());
    });
  }

  /// 重试额度耗尽后挂「等网自动续播」标记并压掉残留 playing=true 假播放态。
  static void _markStoppedByError() {
    _stoppedByError = true;
    _stoppedAt = DateTime.now();
    if (player.playing) unawaited(PlayerUtils.pause());
    _resetErrorState();
  }

  /// 播放中途出错（dlink 过期/断流/短读）：重装当前集并从原位置续播，
  /// 有限次数退避（2s/6s/15s）。处理得了返回 true，界面不用弹错提示。
  static bool handleError(PlayerException error) {
    if (!isCurrentSource || (_queue?.isEmpty ?? true)) return false;
    // 授权被吊销/刷新失败：重试同一份流不会变好，直接停下并提示重新授权。
    // 优先认音源抛 BaiduAuthRequired 时打下的显式信号，字符串匹配仅作兜底。
    if (BaiduStore.consumeAuthRequired() || (error.message ?? '').contains('BaiduAuthRequired')) {
      LogUtils.loge('BAIDU', 'playback BaiduAuthRequired, stop auto retry');
      _stoppedByError = false;
      _stoppedAt = null;
      _stoppedByAuthError = true;
      if (player.playing) unawaited(PlayerUtils.pause());
      _resetErrorState();
      eventBus.fire(PlayErrorEvent('webdav.baidu_need_reauth'.tr()));
      return true;
    }
    // 已彻底离线：不用 2/6/15s 连撞 3 次注定失败的 API，直接挂等网标记，
    // 回网时由 _onNetworkChanged 自动续播。
    if (WebDavNetwork.isOffline) {
      LogUtils.log('BAIDU', 'playback error while offline: wait for network');
      _markStoppedByError();
      return true;
    }
    if (_errorTries >= _maxErrorRetries) {
      LogUtils.loge('BAIDU', 'playback error 放弃恢复 code=${error.code}: ${error.message}');
      // 退避烧完还没好（典型：断网）：挂「等网」标记，网络恢复自动续播——
      // WebDAV 有 _resumeWhenOnline 同款；百度没有的话，地铁/电梯断网后
      // 回到网上播放也不会自己回来，用户必须手动点播放。
      _stoppedByError = true;
      // _resetErrorState 会清 _lastErrorAt（用户暂停守卫的比较基准）：
      // 等网续播的守卫改用放弃时刻，否则「放弃后按过暂停」会失明。
      _stoppedAt = DateTime.now();
      // 出错时在播（残留 playing=true 的死状态）：把播放态压下去，
      // 别让 UI/锁屏永远显示「播放中」而实际无声。
      if (player.playing) unawaited(PlayerUtils.pause());
      _resetErrorState();
      return false;
    }
    final attempt = _errorTries;
    _errorTries++;
    _lastErrorAt = DateTime.now();
    // 意图基准：错误发生时是否在播（暂停态下 seek/快进触发的错误，
    // 恢复后必须保持暂停，不能自己响起来）。
    _errorOccurredWhilePlaying = player.playing;
    LogUtils.log(
      'BAIDU',
      'playback error, retry #$_errorTries in ${_errorDelayFor(attempt).inSeconds}s (code=${error.code})',
    );
    _armErrorRetry(attempt);
    return true;
  }

  /// 出错之后用户主动按过暂停（且之后没有按过播放）：退避到点也不许自动响，
  /// 否则「我明明暂停了它又自己播」。
  static bool _userPausedAfterError() => PlaybackPolicy.userPausedSince(
        pauseAt: AudioRouteGuard.lastUserPauseAt,
        playAt: AudioRouteGuard.lastUserPlayAt,
        eventAt: _lastErrorAt,
      );

  static Future<void> _recover() async {
    if (_recovering) return;
    _recovering = true;
    // 立即恢复（idle 分支/网络恢复）要走这条路时，把还没触发的退避定时器
    // 取消掉：否则恢复成功一两秒后旧定时器又跑一次，正在播的队列会被无谓重装。
    _cancelErrorRetry();
    try {
      if (_userPausedAfterError()) {
        LogUtils.log('BAIDU', 'user paused after error, skip auto recovery');
        _resetErrorState();
        return;
      }
      final queue = _queue;
      if (queue == null || queue.isEmpty || !isCurrentSource) return;
      final index = player.sequenceState.currentIndex ?? player.currentIndex ?? 0;
      if (index < 0 || index >= queue.length) return;
      // 用户已经手动换集/换书：不劫持新的播放意图。
      final tag = player.sequenceState.currentSource?.tag;
      if (tag is! MediaItem || tag.id != 'baidu_${queue[index].fsId}') return;
      final position = player.position > Duration.zero ? player.position : Duration.zero;
      try {
        final sources = <BaiduStreamAudioSource>[
          for (var i = 0; i < queue.length; i++)
            BaiduStreamAudioSource(
              fsId: queue[i].fsId,
              path: queue[i].path,
              name: queue[i].name,
              size: queue[i].size,
              privacy: WebDavPrefs.privacyMode,
              privacyTitle: '♪ ${i + 1}/${queue.length}',
            ),
        ];
        await player.setAudioSources(sources, initialIndex: index, initialPosition: position).timeout(
              const Duration(seconds: 15),
            );
        // 出错后 playing 常残留 true：直接 play() 会在 just_audio 本地短路，
        // 必须先 pause 翻掉标志（与 WebDAV 切集收尾同一招）。
        // ❗意图基准：错误发生在暂停态（用户暂停后 seek/快进触发）→ 恢复后
        // 保持暂停，不能自己响起来。
        if (_errorOccurredWhilePlaying || player.playing) {
          await PlayerUtils.ensureAudibleAfterSkip();
        }
        _verifyTimer?.cancel();
        _verifyTimer = Timer(const Duration(seconds: 4), () {
          _verifyTimer = null;
          if (!isCurrentSource) return;
          // 只有掉回 idle（原生载入失败）才补重试；用户手动暂停是 ready，不打扰。
          if (player.processingState != ProcessingState.idle) return;
          if (_errorTries >= _maxErrorRetries) {
            // 最后一次重载超时掉回 idle：同样挂等网标记，否则回网永不自动续播。
            LogUtils.loge('BAIDU', 'recover verify exhausted retries, mark stoppedByError');
            _markStoppedByError();
            return;
          }
          LogUtils.loge('BAIDU', 'recover did not start playback (idle), retry');
          _armErrorRetry(_errorTries);
          _errorTries++;
        });
        LogUtils.log('BAIDU', 'recovered after error at ${position.inSeconds}s (folder=$_queueFolder)');
      } catch (e) {
        LogUtils.loge('BAIDU', 'recover failed: ${e.runtimeType}');
        if (_errorTries < _maxErrorRetries) {
          _armErrorRetry(_errorTries);
          _errorTries++;
        } else {
          // 最后一次重载直接抛错（典型：切网后超时/连接拒绝）：必须挂等网标记。
          _markStoppedByError();
        }
      }
    } finally {
      _recovering = false;
    }
  }

  /// 断网放弃后的「等网自动续播」：网络恢复且用户没在中途暂停过 → 重试。
  /// main() 里调一次；可安全重复调用。
  static VoidCallback? _networkListener;
  static bool _networkWatched = false;
  static bool _stoppedByError = false;
  static DateTime? _stoppedAt;

  /// 是否因授权被吊销/刷新失败而停下：只有这种停法才在「重新授权成功」后
  /// 自动恢复播放；用户单纯去绑定账号时不该把别处正在播的源顶掉。
  static bool _stoppedByAuthError = false;

  static void init() {
    if (_networkWatched) return;
    _networkWatched = true;
    _networkListener = _onNetworkChanged;
    WebDavNetwork.status.addListener(_networkListener!);
  }

  static void _onNetworkChanged() {
    if (WebDavNetwork.isOffline) return;
    // 离线冷启用的是缓存子集：先把完整队列换回来（按 fsId 保住当前集与进度）。
    if (_partial) {
      var resume = player.playing;
      if (_stoppedByError) {
        // 放弃恢复后用户主动按过暂停（且没再按播放）：等网也不自动响。
        final pause = AudioRouteGuard.lastUserPauseAt;
        final stoppedAt = _stoppedAt;
        final userPaused = pause != null &&
            (stoppedAt == null || !pause.isBefore(stoppedAt)) &&
            (AudioRouteGuard.lastUserPlayAt == null ||
                AudioRouteGuard.lastUserPlayAt!.isBefore(pause));
        resume = !userPaused;
        _stoppedByError = false;
        _stoppedAt = null;
      }
      unawaited(_upgradePartial(resume: resume));
      return;
    }
    if (!_stoppedByError) return;
    if (!isCurrentSource || (_queue?.isEmpty ?? true)) {
      _stoppedByError = false;
      return;
    }
    _stoppedByError = false;
    // 用户在放弃之后主动按过暂停（且没再按播放）：等网也不自动响。
    // ❗比较基准用放弃时刻（_stoppedAt）而不是 _lastErrorAt——放弃分支里
    // _resetErrorState 已把它清空，拿它比较会让守卫永远失明。
    final pause = AudioRouteGuard.lastUserPauseAt;
    final stoppedAt = _stoppedAt;
    final userPaused = pause != null &&
        (stoppedAt == null || !pause.isBefore(stoppedAt)) &&
        (AudioRouteGuard.lastUserPlayAt == null ||
            AudioRouteGuard.lastUserPlayAt!.isBefore(pause));
    if (userPaused) {
      LogUtils.log('BAIDU', 'network back but user paused, skip auto resume');
      return;
    }
    LogUtils.log('BAIDU', 'network back, auto resume after error give-up');
    _errorTries = 0;
    unawaited(_recover());
  }

  /// 网络恢复：把离线冷启的缓存子集升级回完整队列（按 fsId 找回当前集，
  /// 保留播放位置；[resume] 决定升级后要不要继续出声）。
  static Future<void> _upgradePartial({required bool resume}) async {
    if (_upgrading) return;
    final full = _fullQueue;
    final folder = _queueFolder;
    if (!_partial || full == null || folder == null || full.isEmpty) return;
    if (WebDavNetwork.isOffline) return;
    _upgrading = true;
    final generation = _queueGeneration;
    try {
      await runQueueWrite(() async {
        // 等锁期间用户可能已经换书/恢复，重新确认升级前提。
        if (generation != _queueGeneration || !_partial || WebDavNetwork.isOffline) return;
        final fsId = _currentFsId();
        if (fsId == null) return;
        final index = full.indexWhere((e) => e.fsId == fsId);
        if (index < 0) return;
        final position = player.position;
        // 升级期间用户换书：队列代数变了就不要再动播放器。
        if (generation != _queueGeneration) return;
        final sources = <BaiduStreamAudioSource>[
          for (var i = 0; i < full.length; i++)
            BaiduStreamAudioSource(
              fsId: full[i].fsId,
              path: full[i].path,
              name: full[i].name,
              size: full[i].size,
              privacy: WebDavPrefs.privacyMode,
              privacyTitle: '♪ ${i + 1}/${full.length}',
            ),
        ];
        await player.setAudioSources(sources, initialIndex: index, initialPosition: position);
        if (generation != _queueGeneration) return;
        rememberQueue(folder, full);
        _partial = false;
        _fullQueue = null;
        _lastPersistedIndex = index;
        BaiduCacheManager.instance.setPlaylist(folderPath: folder, entries: full, startIndex: index);
        if (resume) await PlayerUtils.ensureAudibleAfterSkip();
        LogUtils.log('BAIDU', 'queue upgraded from cache subset to full (${full.length}) at #$index');
      });
    } catch (e) {
      LogUtils.loge('BAIDU', 'queue upgrade failed: ${e.runtimeType}');
    } finally {
      _upgrading = false;
    }
  }

  /// 当前集在队列里的 fsId（从音源 tag 读，不靠下标）。
  static int? _currentFsId() {
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem) return null;
    final id = tag.id;
    if (!id.startsWith('baidu_')) return null;
    return int.tryParse(id.substring('baidu_'.length));
  }

  /// 测试入口：清空队列快照、退避计时器与计数器。
  @visibleForTesting
  static void resetForTesting() {
    forgetQueue();
    setErrorDelaysForTesting(null);
    _stoppedByError = false;
    _stoppedAt = null;
    _stoppedByAuthError = false;
    _lastPositionSavedAt = null;
    _queueWriteTail = Future.value();
  }

  /// 退出登录/切号：丢掉队列快照与进行中的恢复，不再用旧授权自动续播。
  static void forgetQueue() {
    _advancing = false;
    _retryTries = 0;
    _cancelRetry();
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTimer = null;
    _advanceAudibleTries = 0;
    _queue = null;
    _queueFolder = null;
    _lastPersistedIndex = null;
    _lastPositionSavedAt = null;
    _stoppedByAuthError = false;
    _partial = false;
    _fullQueue = null;
    _upgrading = false;
    _queueGeneration++;
    _resetErrorState();
    // 退出登录后旧号的书不该在下次启动被恢复出来。
    clearLastPlaying();
  }

  /// 按当前序列与循环模式推导下一集下标（不盲信 `player.hasNext`）。
  static int? _nextIndexOf(int? currentIndex) {
    // 顺播/循环/停的判定在 PlaybackPolicy（纯函数，审计结论固化处）；
    // 这里只兜底「序列拿不到」的退化路径（player.hasNext 同样常误报）。
    final byPolicy = PlaybackPolicy.nextIndexAfterComplete(
      currentIndex: currentIndex,
      sequenceLength: player.sequenceState.sequence.length,
      loopMode: player.loopMode,
    );
    if (currentIndex != null) return byPolicy;
    return player.hasNext ? -1 : null;
  }

  /// 全局 playerStateStream 的百度分支；不是百度源时直接忽略。
  static void trackState(PlayerState state) {
    if (!isCurrentSource) {
      _advancing = false;
      _retryTries = 0;
      _cancelRetry();
      _resetErrorState();
      return;
    }
    // 连播/切集后「上次在听」跟着走：冷启恢复到当前集，而不是开播时的集。
    _persistIndexIfChanged(player.sequenceState.currentIndex ?? player.currentIndex);
    if (state.processingState != ProcessingState.completed) {
      // 用户/系统暂停时立即落盘当前位置（播放中由 1 秒节拍节流保存）。
      if (!state.playing) saveProgress(force: true);
      _advancing = false;
      // ❗idle + playing=true 是出错后的死状态：errorStream 先于
      // playerStateStream 触发，handleError 刚武装的退避定时器会被下面
      // 「playing=true 就当恢复成功」的旧逻辑当场取消——恢复链从此无人执行，
      // 界面永远显示播放中、实际无声。就地立即恢复（同 WebDAV idle 分支）。
      if (state.playing && state.processingState == ProcessingState.idle) {
        // handleError 已武装退避定时器时尊重退避窗口，别立即抢跑（_recover
        // 开头会 _cancelErrorRetry()，切网抖动期会把重试次数瞬间打光）。
        if (!_recovering &&
            (_queue?.isNotEmpty ?? false) &&
            !(_errorTimer?.isActive ?? false)) {
          unawaited(_recover());
        }
        return;
      }
      if (state.playing) {
        if (state.processingState == ProcessingState.ready ||
            state.processingState == ProcessingState.buffering) {
          // 恢复成功真正出声了（ready/buffering）：错误退避的计数清零。
          // 同时清掉「等网自动续播」标记：已经出声就不需要在网络事件里再恢复。
          _stoppedByError = false;
          _stoppedAt = null;
          _retryTries = 0;
          _cancelRetry();
          _resetErrorState();
        }
      }
      return;
    }
    // 睡眠定时「章节结束暂停」armed 时让位：连播推进与切集触发暂停在
    // 毫秒级交错，若 startPlayback 落在 pause 之后 = 定时器已解除而播放
    // 继续 → 通宵播放。chapter_end 语义就是「这集播完停」。
    if (WebDavSleepTimer.chapterEndArmed.value) {
      // 百度队列靠这里的连播推进，completed 不切下一集就是「停住了」；
      // 但定时器本身也要收尾（暂停 + 解除武装），不然它会一直挂在 armed，
      // 用户再点播放后整本书都不会自动连播了。
      unawaited(WebDavSleepTimer.notifyEpisodeCompleted());
      return;
    }
    final completedIndex = player.sequenceState.currentIndex ?? player.currentIndex;
    final nextIndex = _nextIndexOf(completedIndex);
    if (_advancing || nextIndex == null) return;
    _advancing = true;
    unawaited(_advance(completedIndex: completedIndex, targetIndex: nextIndex));
  }

  static void _scheduleRetry() {
    if (_retryTries >= _maxRetries || _retryTimer != null) return;
    _retryTries++;
    _retryTimer = Timer(_retryDelay, () {
      _retryTimer = null;
      if (!isCurrentSource || _advancing) return;
      if (player.processingState != ProcessingState.completed) return;
      final completedIndex = player.sequenceState.currentIndex ?? player.currentIndex;
      final nextIndex = _nextIndexOf(completedIndex);
      if (nextIndex == null) return;
      _advancing = true;
      unawaited(_advance(completedIndex: completedIndex, targetIndex: nextIndex));
    });
  }

  static Future<void> _advance({required int? completedIndex, required int targetIndex}) async {
    var advanced = false;
    try {
      // 平台可能已经自己无缝切到下一集：若已切走且正在播，不要再 pause 打断它。
      final nowIndex = player.sequenceState.currentIndex ?? player.currentIndex;
      if (nowIndex != completedIndex) {
        if (player.processingState == ProcessingState.completed || player.playing) {
          if (player.processingState == ProcessingState.completed) {
            await PlayerUtils.pause().timeout(const Duration(seconds: 5));
            PlayerUtils.startPlayback();
            _scheduleAdvanceAudibleCheck(targetIndex);
          }
          advanced = true;
          return;
        }
        PlayerUtils.startPlayback();
        _scheduleAdvanceAudibleCheck(targetIndex);
        advanced = true;
        return;
      }

      // completed 后 playing 可能是残留 true：只在这里 pause 一次清标志，避免双重 pause。
      if (player.processingState == ProcessingState.completed && player.playing) {
        await PlayerUtils.pause().timeout(const Duration(seconds: 5));
      }

      var moved = false;
      if (targetIndex >= 0) {
        moved = await PlayerUtils.seekWithResult(Duration.zero, index: targetIndex);
      }
      if (!moved && player.hasNext) {
        await PlayerUtils.next();
        moved = true;
      }
      if (!moved) {
        LogUtils.loge('BAIDU', 'advance failed: could not move from $completedIndex to $targetIndex');
        _scheduleRetry();
        return;
      }

      // 避免双重 pause：仅当 playing 仍为 true（残留标志）时才走 pause+play。
      if (player.playing) {
        await PlayerUtils.ensureAudibleAfterSkip();
      } else {
        PlayerUtils.startPlayback();
      }
      _scheduleAdvanceAudibleCheck(targetIndex);
      advanced = true;
    } catch (e) {
      LogUtils.loge('BAIDU', 'advance failed: ${e.runtimeType}');
      _scheduleRetry();
    } finally {
      _advancing = false;
      if (advanced) {
        _retryTries = 0;
        _cancelRetry();
      }
    }
  }

  /// 锁屏/后台自动连播后的出声校验；用户主动暂停或定时收尾时自动让位。
  static void _scheduleAdvanceAudibleCheck(int expectedIndex) {
    if (!AppLifecycle.backgrounded || expectedIndex < 0) return;
    _advanceAudibleTimer?.cancel();
    _advanceAudibleTries = 0;
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    var transientWaits = 0;
    void check() {
      _advanceAudibleTimer = null;
      if (!isCurrentSource) return;
      if ((player.sequenceState.currentIndex ?? player.currentIndex) != expectedIndex) return;
      if (player.playing) return;
      // 用户主动暂停优先于自动补播。睡眠定时收尾/来电抢占同理。
      if (AudioRouteGuard.lastUserPauseAt != pauseAtStart) return;
      if (WebDavSleepTimer.fires != firesAtStart ||
          AudioRouteGuard.isInterrupted ||
          _stoppedByError) {
        return;
      }
      if (_advancing || _recovering) {
        if (transientWaits < 5) {
          transientWaits++;
          _advanceAudibleTimer = Timer(const Duration(seconds: 1), check);
        }
        return;
      }
      if (_advanceAudibleTries >= 2) return;
      _advanceAudibleTries++;
      LogUtils.log('BAIDU', 'advance play not audible, retry pause+play at $expectedIndex');
      PlayerUtils.ensureAudibleAfterSkip();
      _advanceAudibleTimer = Timer(const Duration(seconds: 2), check);
    }
    _advanceAudibleTimer = Timer(const Duration(seconds: 1), check);
  }
}
