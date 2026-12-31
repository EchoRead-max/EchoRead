part of 'baidu_playback.dart';

/// 真正替换队列前才停旧队列：必须在业务体完成「请求是否仍有效 / 是否换书 /
/// 用户是否暂停」检查之后调用；否则过期的后台升级/恢复任务会先把用户刚切过去的
/// WebDAV 队列停掉再发现自己过期返回。失败时抛 [PlayerQueueBusyException]。
Future<void> _stopOldQueueForWrite() async {
  // stopForNewQueue 内部先 settle 已发出未确认的 stop，再发新 stop 并等平台确认；
  // 确认不了就拒绝继续装队列（不能把迟到 stop 的风险留给新队列）。
  if (!await PlayerQueueCoordinator.stopForNewQueue()) {
    throw const PlayerQueueBusyException('old queue stop not confirmed');
  }
}

/// 队列替换失败时把原生播放器恢复成旧百度队列（带下标/位置与身份后置校验）。
/// 必须在全局队列写锁任务体内调用；返回是否真正恢复成功。
Future<bool> _restoreNativeBaiduQueue(
  List<BaiduEntry> entries,
  int index,
  Duration position, {
  String? folderPath,
}) async {
  if (entries.isEmpty || index < 0 || index >= entries.length) return false;
  try {
    final sources = <BaiduStreamAudioSource>[
      for (var i = 0; i < entries.length; i++)
        BaiduStreamAudioSource(
          fsId: entries[i].fsId,
          path: entries[i].path,
          name: entries[i].name,
          size: entries[i].size,
          folderPath: folderPath,
          fileIndex: i,
          fileCount: entries.length,
          privacy: WebDavPrefs.privacyMode,
          privacyTitle: '♪ ${i + 1}/${entries.length}',
          dlinkCache: BaiduPlayback._dlinkCache,
        ),
    ];
    await player
        .setAudioSources(
          sources,
          initialIndex: index,
          initialPosition: position,
        )
        .timeout(BaiduPlayback._loadTimeout);
    final tag = player.sequenceState.currentSource?.tag;
    final liveIndex = player.sequenceState.currentIndex ?? player.currentIndex;
    return player.sequence.length == entries.length &&
        liveIndex == index &&
        tag is MediaItem &&
        tag.id == 'baidu_${entries[index].fsId}';
  } catch (e) {
    LogUtils.loge('BAIDU', 'restore old native queue failed: ${e.runtimeType}');
    return false;
  }
}

/// 当前集变化时刷新「上次在听」；同一集不重复写盘。
void _persistIndexIfChanged(int? index) {
  // 子集队列的下标写回快照，会把「完整队列」覆盖成只剩缓存的那几集。
  if (BaiduPlayback._partial) return;
  if (index == null || index < 0 || index == BaiduPlayback._lastPersistedIndex) {
    return;
  }
  final queue = BaiduPlayback._queue;
  final folder = BaiduPlayback._queueFolder;
  if (queue == null ||
      queue.isEmpty ||
      folder == null ||
      folder.isEmpty ||
      index >= queue.length) {
    return;
  }
  // 装载/切集的过渡态会短暂报 currentIndex=0：此时还没真正落在这一集上，
  // 写盘会把用户刚听的集数覆盖成 0。只认音源已经对上当前集、且播放器
  // 已离开 idle/loading 的时刻。
  final state = player.processingState;
  if (state == ProcessingState.idle || state == ProcessingState.loading) return;
  final tag = player.sequenceState.currentSource?.tag;
  if (tag is! MediaItem || tag.id != 'baidu_${queue[index].fsId}') return;
  BaiduPlayback.saveLastPlaying(
    folderPath: folder,
    entries: queue,
    index: index,
  );
}

Map<String, dynamic>? _loadLastPlaying() {
  final raw = SPUtils.prefs?.getString(BaiduPlayback._lastKey);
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
      restored.add(
        BaiduEntry(
          fsId: fsId is int ? fsId : int.tryParse('$fsId') ?? 0,
          path: path,
          name: m['name'] is String ? m['name'] as String : '',
          isDirectory: false,
          size: size,
        ),
      );
    }
    if (restored.isEmpty) return null;
    // index 是相对保存时那份完整清单的：坏记录被跳过后下标会整体前移，
    // 直接 clamp 会拿着 A 集的进度从中间播 B 集。先按 fsId 找回原来那一集。
    final rawFsId =
        index >= 0 && index < entries.length && entries[index] is Map
        ? (entries[index] as Map)['fsId']
        : null;
    final wantedFsId = rawFsId is int ? rawFsId : int.tryParse('$rawFsId');
    var start = wantedFsId == null
        ? -1
        : restored.indexWhere((e) => e.fsId == wantedFsId);
    if (start < 0) start = index.clamp(0, restored.length - 1).toInt();
    final posMs = decoded['positionMs'];
    final positionMs = posMs is int && posMs > 0 ? posMs : 0;
    return {
      'folder': folder,
      'index': start,
      'positionMs': positionMs,
      'entries': restored,
    };
  } catch (_) {
    return null;
  }
}

void _cancelRetry() {
  BaiduPlayback._retryTimer?.cancel();
  BaiduPlayback._retryTimer = null;
}

Duration _errorDelayFor(int attempt) =>
    BaiduPlayback._errorDelays[attempt < BaiduPlayback._errorDelays.length
        ? attempt
        : BaiduPlayback._errorDelays.length - 1];

void _cancelErrorRetry() {
  BaiduPlayback._errorTimer?.cancel();
  BaiduPlayback._errorTimer = null;
}

void _resetErrorState() {
  BaiduPlayback._errorTries = 0;
  BaiduPlayback._lastErrorAt = null;
  _cancelErrorRetry();
  BaiduPlayback._verifyTimer?.cancel();
  BaiduPlayback._verifyTimer = null;
}

void _armErrorRetry(int attempt) {
  _cancelErrorRetry();
  BaiduPlayback._errorTimer = Timer(_errorDelayFor(attempt), () {
    BaiduPlayback._errorTimer = null;
    unawaited(_recover());
  });
}

/// 重试额度耗尽后挂「等网自动续播」标记并压掉残留 playing=true 假播放态。
void _markStoppedByError() {
  BaiduPlayback._stoppedByError = true;
  BaiduPlayback._stoppedAt = DateTime.now();
  if (player.playing) unawaited(PlayerUtils.pause());
  _resetErrorState();
}

Future<void> _recover() async {
  if (BaiduPlayback._recovering) return;
  // 睡眠定时已经把播放停下：错误恢复不能借机把播放重新拉起来。
  if (WebDavSleepTimer.stoppedByTimer) {
    _resetErrorState();
    return;
  }
  // 用户在末尾按过暂停：错误恢复不能借机把下一集/本集重新拉起来。
  if (BaiduPlayback._pausedAtCompleted) {
    _resetErrorState();
    return;
  }
  BaiduPlayback._recovering = true;
  // 重装队列有多个 await：期间用户暂停 / 睡眠定时收尾时不能再起播。
  final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
  final firesAtStart = WebDavSleepTimer.fires;
  bool stoppedByUser() =>
      BaiduPlayback._pausedAtCompleted ||
      AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
      WebDavSleepTimer.fires != firesAtStart ||
      WebDavSleepTimer.stoppedByTimer;
  // 立即恢复（idle 分支/网络恢复）要走这条路时，把还没触发的退避定时器
  // 取消掉：否则恢复成功一两秒后旧定时器又跑一次，正在播的队列会被无谓重装。
  _cancelErrorRetry();
  try {
    if (BaiduPlayback._userPausedAfterError()) {
      LogUtils.log('BAIDU', 'user paused after error, skip auto recovery');
      _resetErrorState();
      return;
    }
    final queue = BaiduPlayback._queue;
    if (queue == null || queue.isEmpty || !BaiduPlayback.isCurrentSource) {
      return;
    }
    final expectedFolder = BaiduPlayback._queueFolder;
    final generation = BaiduPlayback._queueGeneration;
    final index = player.sequenceState.currentIndex ?? player.currentIndex ?? 0;
    if (index < 0 || index >= queue.length) return;
    // 用户已经手动换集/换书：不劫持新的播放意图。
    final tag = player.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.id != 'baidu_${queue[index].fsId}') return;
    final position = player.position > Duration.zero
        ? player.position
        : Duration.zero;
    var reloaded = false;
    try {
      // 错误恢复也是队列写操作，必须进全局队列写锁：否则它和用户切 WebDAV /
      // 换书并发的 setAudioSources 会互相顶队列。锁内重新核对身份、意图与暂停。
      await BaiduPlayback.runQueueWrite(() async {
        bool stillValid() =>
            generation == BaiduPlayback._queueGeneration &&
            expectedFolder == BaiduPlayback._queueFolder &&
            identical(BaiduPlayback._queue, queue) &&
            BaiduPlayback.isCurrentSource &&
            !stoppedByUser();
        if (!stillValid()) return;
        // 先验证本次恢复仍是当前意图，确认后才停旧队列；stop 回来后再次复核。
        await _stopOldQueueForWrite();
        if (!stillValid()) return;
        final liveIndex =
            player.sequenceState.currentIndex ?? player.currentIndex ?? 0;
        if (liveIndex < 0 || liveIndex >= queue.length) return;
        final liveTag = player.sequenceState.currentSource?.tag;
        if (liveTag is! MediaItem ||
            liveTag.id != 'baidu_${queue[liveIndex].fsId}') {
          return;
        }
        final livePosition = player.position > Duration.zero
            ? player.position
            : position;
        final sources = <BaiduStreamAudioSource>[
          for (var i = 0; i < queue.length; i++)
            BaiduStreamAudioSource(
              fsId: queue[i].fsId,
              path: queue[i].path,
              name: queue[i].name,
              size: queue[i].size,
              folderPath: expectedFolder,
              fileIndex: i,
              fileCount: queue.length,
              privacy: WebDavPrefs.privacyMode,
              privacyTitle: '♪ ${i + 1}/${queue.length}',
              dlinkCache: BaiduPlayback._dlinkCache,
            ),
        ];
        await player
            .setAudioSources(
              sources,
              initialIndex: liveIndex,
              initialPosition: livePosition,
            )
            .timeout(const Duration(seconds: 15));
        final afterTag = player.sequenceState.currentSource?.tag;
        final afterIndex =
            player.sequenceState.currentIndex ?? player.currentIndex;
        if (afterTag is! MediaItem ||
            afterTag.id != 'baidu_${queue[liveIndex].fsId}' ||
            afterIndex != liveIndex ||
            player.sequence.length != queue.length) {
          throw StateError('baidu recover queue postcondition failed');
        }
        reloaded = true;
      });
      if (!reloaded) return;
      // 出错后 playing 常残留 true：直接 play() 会在 just_audio 本地短路，
      // 必须先 pause 翻掉标志（与 WebDAV 切集收尾同一招）。
      // ❗意图基准：错误发生在暂停态（用户暂停后 seek/快进触发）→ 恢复后
      // 保持暂停，不能自己响起来。
      if ((BaiduPlayback._errorOccurredWhilePlaying || player.playing) &&
          !stoppedByUser()) {
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: stoppedByUser);
      }
      BaiduPlayback._verifyTimer?.cancel();
      BaiduPlayback._verifyTimer = Timer(const Duration(seconds: 4), () {
        BaiduPlayback._verifyTimer = null;
        if (!BaiduPlayback.isCurrentSource) return;
        // 只有掉回 idle（原生载入失败）才补重试；用户手动暂停是 ready，不打扰。
        if (player.processingState != ProcessingState.idle) return;
        if (BaiduPlayback._errorTries >= BaiduPlayback._maxErrorRetries) {
          // 最后一次重载超时掉回 idle：同样挂等网标记，否则回网永不自动续播。
          LogUtils.loge(
            'BAIDU',
            'recover verify exhausted retries, mark stoppedByError',
          );
          _markStoppedByError();
          return;
        }
        LogUtils.loge('BAIDU', 'recover did not start playback (idle), retry');
        _armErrorRetry(BaiduPlayback._errorTries);
        BaiduPlayback._errorTries++;
      });
      LogUtils.log(
        'BAIDU',
        'recovered after error at ${position.inSeconds}s (folder=$BaiduPlayback._queueFolder)',
      );
    } catch (e) {
      LogUtils.loge('BAIDU', 'recover failed: ${e.runtimeType}');
      if (BaiduPlayback._errorTries < BaiduPlayback._maxErrorRetries) {
        _armErrorRetry(BaiduPlayback._errorTries);
        BaiduPlayback._errorTries++;
      } else {
        // 最后一次重载直接抛错（典型：切网后超时/连接拒绝）：必须挂等网标记。
        _markStoppedByError();
      }
    }
  } finally {
    BaiduPlayback._recovering = false;
  }
}

void _onNetworkChanged() {
  if (WebDavNetwork.isOffline) return;
  // 离线冷启用的是缓存子集：先把完整队列换回来（按 fsId 保住当前集与进度）。
  if (BaiduPlayback._partial) {
    var resume = player.playing;
    if (BaiduPlayback._stoppedByError) {
      // 放弃恢复后用户主动按过暂停（且没再按播放）：等网也不自动响。
      final pause = AudioRouteGuard.lastUserPauseAt;
      final stoppedAt = BaiduPlayback._stoppedAt;
      final userPaused =
          pause != null &&
          (stoppedAt == null || !pause.isBefore(stoppedAt)) &&
          (AudioRouteGuard.lastUserPlayAt == null ||
              AudioRouteGuard.lastUserPlayAt!.isBefore(pause));
      resume = !userPaused;
      BaiduPlayback._stoppedByError = false;
      BaiduPlayback._stoppedAt = null;
    }
    // 睡眠定时已把播放停下：升级只换队列，不自动续播。
    unawaited(
      BaiduPlayback._upgradePartial(
        resume: resume && !WebDavSleepTimer.stoppedByTimer,
      ),
    );
    return;
  }
  if (!BaiduPlayback._stoppedByError) return;
  if (!BaiduPlayback.isCurrentSource ||
      (BaiduPlayback._queue?.isEmpty ?? true)) {
    BaiduPlayback._stoppedByError = false;
    return;
  }
  BaiduPlayback._stoppedByError = false;
  // 睡眠定时已把播放停下：回网不能自动响。
  if (WebDavSleepTimer.stoppedByTimer) {
    LogUtils.log(
      'BAIDU',
      'network back but stopped by sleep timer, skip auto resume',
    );
    return;
  }
  // 用户在末尾按过暂停：回网也不能自动续播。
  if (BaiduPlayback._pausedAtCompleted) return;
  // 用户在放弃之后主动按过暂停（且没再按播放）：等网也不自动响。
  // ❗比较基准用放弃时刻（_stoppedAt）而不是 _lastErrorAt——放弃分支里
  // _resetErrorState 已把它清空，拿它比较会让守卫永远失明。
  final pause = AudioRouteGuard.lastUserPauseAt;
  final stoppedAt = BaiduPlayback._stoppedAt;
  final userPaused =
      pause != null &&
      (stoppedAt == null || !pause.isBefore(stoppedAt)) &&
      (AudioRouteGuard.lastUserPlayAt == null ||
          AudioRouteGuard.lastUserPlayAt!.isBefore(pause));
  if (userPaused) {
    LogUtils.log('BAIDU', 'network back but user paused, skip auto resume');
    return;
  }
  LogUtils.log('BAIDU', 'network back, auto resume after error give-up');
  BaiduPlayback._errorTries = 0;
  unawaited(_recover());
}

/// 当前集在队列里的 fsId（从音源 tag 读，不靠下标）。
int? _currentFsId() {
  final tag = player.sequenceState.currentSource?.tag;
  if (tag is! MediaItem) return null;
  final id = tag.id;
  if (!id.startsWith('baidu_')) return null;
  return int.tryParse(id.substring('baidu_'.length));
}

/// 在线列目录得到的权威播放清单（按集序）；离线或失败返回 null。
Future<List<BaiduEntry>?> _onlineEntries(String folderPath) async {
  if (WebDavNetwork.isOffline) return null;
  try {
    final api = BaiduPanApi(
      tokenProvider: () async {
        final token = await BaiduStore.validAccessToken();
        if (token == null) throw const BaiduAuthRequired();
        return token;
      },
    );
    return BaiduAudioFilter.audioEntriesOf(await api.list(folderPath));
  } catch (_) {
    // 授权失效/网络失败：调用方退回本地缓存子集，不阻塞缓存点播。
    return null;
  }
}

/// 两份队列是不是同一批集（按 fsId 顺序比）。
bool _sameFsIds(List<BaiduEntry>? a, List<BaiduEntry>? b) {
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].fsId != b[i].fsId) return false;
  }
  return true;
}

/// 实际播放器序列与业务队列逐项按 fsId 核对，避免持有旧书/离线子集的队列。
bool _canReuseQueue(String folderPath, List<BaiduEntry> audio) {
  if (!BaiduPlayback.isCurrentSource ||
      BaiduCacheManager.instance.playlistFolder != folderPath) {
    return false;
  }
  if (player.processingState == ProcessingState.idle) return false;
  final sequence = player.sequenceState.sequence;
  if (sequence.length != audio.length) return false;
  for (var i = 0; i < audio.length; i++) {
    final tag = sequence[i].tag;
    if (tag is! MediaItem || tag.id != 'baidu_${audio[i].fsId}') return false;
  }
  return true;
}
