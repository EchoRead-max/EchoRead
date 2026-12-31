part of 'webdav_playback.dart';

/// 由 webdav_playback.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavPlaybackTick {
  _WebDavPlaybackTick._();


  // ---------------------------------------------------------------- 跳过片头片尾

  /// 在播的内容用什么 key 存「跳过片头片尾」设置：书路径。没有在播内容返回 null。
  /// 百度网盘源用 `baidu:<目录>` 与 WebDAV 书路径区分开。
  static String? skipBookKey(Map<String, dynamic> extras) {
    final bookPath = extras['webdavBookPath'];
    if (bookPath is String && bookPath.isNotEmpty) return bookPath;
    final baiduFolder = extras['baiduFolderPath'];
    if (baiduFolder is String && baiduFolder.isNotEmpty) return 'baidu:$baiduFolder';
    return null;
  }

  /// 跳过片头片尾设置所属书库：WebDAV 用当前书库，百度网盘单独一个命名空间。
  static String? skipScopeKey(Map<String, dynamic> extras) {
    final rawScope = extras['webdavScopeKey'];
    if (rawScope is String && rawScope.isNotEmpty) return rawScope;
    final baiduFolder = extras['baiduFolderPath'];
    if (baiduFolder is String && baiduFolder.isNotEmpty) return 'baidu';
    return null;
  }

  /// 当前是不是百度网盘源（按 extras 里的 baiduFolderPath 判定）。
  static bool isBaiduExtras(Map<String, dynamic> extras) {
    final folder = extras['baiduFolderPath'];
    return folder is String && folder.isNotEmpty;
  }

  static String _skipItemKey(Map<String, dynamic> extras) {
    final path = extras['webdavFilePath'];
    if (path is String && path.isNotEmpty) return path;
    final index = extras['webdavFileIndex'];
    if (index is num) return '#${index.toInt()}';
    final baiduPath = extras['baiduFilePath'];
    if (baiduPath is String && baiduPath.isNotEmpty) return baiduPath;
    final baiduIndex = extras['baiduFileIndex'];
    if (baiduIndex is num) return '#${baiduIndex.toInt()}';
    return '';
  }

  /// 跳过片头片尾设置的缓存：positionStream 每秒一个节拍，不能每秒都去读
  /// SharedPreferences + 解一次 JSON（锁屏听书时纯耗电）。按「书库 + 书」缓存，
  /// 用户在面板里改过设置（revision 变化）立刻失效。
  static String? _skipCacheKey;
  static int _skipCacheRevision = -1;
  static WebDavSkipSettings? _skipCacheValue;

  static WebDavSkipSettings? _skipSettingsFor(String bookKey, Map<String, dynamic> extras) {
    final scope = skipScopeKey(extras);
    final cacheKey = '${scope ?? WebDavStore.currentScopeKey}|$bookKey';
    if (_skipCacheKey == cacheKey && _skipCacheRevision == WebDavStore.skipSettingsRevision) {
      return _skipCacheValue;
    }
    _skipCacheKey = cacheKey;
    _skipCacheRevision = WebDavStore.skipSettingsRevision;
    _skipCacheValue = WebDavStore.loadSkip(bookKey, scopeKey: scope);
    return _skipCacheValue;
  }

  /// positionStream 每个节拍都会进来：按这本书的设置自动跳过片头、片尾切下一集。
  /// 只在真的在播时生效；同一集各只跳一次。
  static void maybeAutoSkip(Map<String, dynamic> extras, Duration position) {
    if (!player.playing) return;
    // 已播完 / 正在连播推进 / 正在载入：切集逻辑自己会处理，别再插一脚
    // （否则片尾跳过与自动连播同时切一次，会直接跳过一整集）。
    if (player.processingState == ProcessingState.completed ||
        WebDavPlayback._advancingAfterCompleted ||
        WebDavPlayback._loading) {
      return;
    }
    final bookKey = skipBookKey(extras);
    if (bookKey == null) return;
    final settings = _skipSettingsFor(bookKey, extras);
    if (settings == null) return;
    final key = '$bookKey#${_skipItemKey(extras)}';
    final duration = player.duration;

    final introMs = skipIntroTargetMs(settings: settings, position: position, duration: duration);
    if (introMs != null && WebDavPlayback._skipIntroDone != key) {
      WebDavPlayback._skipIntroDone = key;
      LogUtils.log('WEBDAV', 'skip intro ${settings.introSeconds}s');
      final introKey = key;
      unawaited(() async {
        final ok = await PlayerUtils.seekWithResult(Duration(milliseconds: introMs));
        // 起播瞬间还在 loading/未就绪导致 seek 被丢弃：清掉标记，下一个节拍重试。
        if (!ok && WebDavPlayback._skipIntroDone == introKey) WebDavPlayback._skipIntroDone = null;
      }());
      return;
    }

    if (WebDavPlayback._skipOutroDone == key || WebDavPlayback._outroSkipGate.isDone(key)) return;
    final isBaidu = isBaiduExtras(extras);
    // 百度连播推进/错误恢复进行中：让位给它，避免两个状态机同时往下一集切。
    if (isBaidu && (BaiduPlayback.isTransitioning || !BaiduPlayback.isCurrentSource)) return;
    // outroArmed：本集见过的最小位置已落在片尾窗口内（留 1.5s
    // 保护）→ 本次禁用片尾跳过。从片尾附近恢复收听时，不被立刻踢去下一集。
    if (WebDavPlayback._outroArmKey != key) {
      WebDavPlayback._outroArmKey = key;
      WebDavPlayback._outroArmMinPos = position;
    } else if (position < WebDavPlayback._outroArmMinPos) {
      WebDavPlayback._outroArmMinPos = position;
    }
    final outroDur = Duration(seconds: settings.outroSeconds);
    // 判定规则在 PlaybackPolicy.outroArmed（纯函数，审计结论固化处）。
    final outroArmed = PlaybackPolicy.outroArmed(
      startPos: WebDavPlayback._outroArmMinPos,
      duration: duration,
      outro: outroDur,
    );
    // ❗不信 player.hasNext：completed/出错边界上平台偶尔给 hasNext=false，
    // WebDAV 用 _files + _currentQueueIndex 判定；百度源用登记的队列快照判定。
    final int index;
    final bool hasNext;
    if (isBaidu) {
      final folder = extras['baiduFolderPath'] as String;
      final queue = BaiduPlayback.rememberedQueue(folder);
      final current = player.sequenceState.currentIndex ?? player.currentIndex ?? -1;
      index = current;
      hasNext = queue != null && index + 1 < queue.length && index >= 0;
    } else {
      index = WebDavPlayback._currentQueueIndex();
      hasNext = index >= 0 && index + 1 < WebDavPlayback._files.length;
    }
    if (!shouldSkipOutro(
      settings: settings,
      position: position,
      duration: duration ?? Duration.zero,
      hasNext: hasNext,
      armed: outroArmed,
    )) {
      return;
    }
    if (index < 0 || !hasNext) return;
    // 单次切集门：占用后连续 position tick / 在途迟到的旧位置事件都进不来第二次。
    if (!WebDavPlayback._outroSkipGate.tryStart(
      key,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    )) {
      return;
    }
    WebDavPlayback._skipOutroDone = key;
    LogUtils.log('WEBDAV', 'skip outro ${settings.outroSeconds}s -> next');
    // 自动跳片尾不是用户主动播放意图：不能刷新 lastUserPlayAt / 清掉
    // 「用户已暂停」让位标记，也不能重置无操作睡眠计时（百度分支同样传 false）。
    unawaited(() async {
      var ok = false;
      try {
        ok = isBaidu
            ? await BaiduPlayback.skipEpisode(1, userInitiated: false)
            : await WebDavPlayback.next(userInitiated: false);
      } catch (e) {
        LogUtils.logw('WEBDAV', 'skip outro switch failed: $e');
        ok = false;
      }
      if (ok) {
        WebDavPlayback._outroSkipGate.complete(key);
      } else {
        // 失败回滚占位并进入短暂冷却：既不在 1s 后永久卡死不跳，也不每秒热重试。
        if (WebDavPlayback._skipOutroDone == key) WebDavPlayback._skipOutroDone = null;
        WebDavPlayback._outroSkipGate.fail(key, nowMs: DateTime.now().millisecondsSinceEpoch);
      }
    }());
  }

  /// 播放推进到新的一集：把自动缓存窗口往前推（只预取接下来几集）。
  ///
  /// 在 position tick 里调用，每秒一次；按当前下标去重，只有切集/拖动进度才真正
  /// 触发。锁屏后台也照常工作。
  static void _maybePrefetch(Map<String, dynamic> extras, String bookPath, int fileIndex) {
    if (WebDavPlayback._partial || WebDavPlayback._bookFullyCached) return;
    final config = WebDavPlayback._config;
    if (config == null || WebDavPlayback._files.isEmpty) return;
    if (WebDavPlayback._prefetchIndex == fileIndex) return;
    WebDavPlayback._prefetchIndex = fileIndex;
    WebDavCacheManager.downloadBook(
      config: config,
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? '',
      files: WebDavPlayback._files,
      priorityStartIndex: fileIndex,
      priority: true,
      autoAhead: WebDavCacheManager.autoCacheAhead,
    );
  }

  // ---------------------------------------------------------------- 进度

  /// 全局 positionStream 的 WebDAV 分支：节流落盘并广播进度。
  ///
  /// 返回 true 表示这条是 WebDAV 的，进度已处理。
  static bool handlePositionTick(Map<String, dynamic> extras, Duration position) {
    if (extras['sourceType'] != WebDavPlayback.sourceType) return false;
    final bookPath = extras['webdavBookPath'];
    if (bookPath is! String || bookPath.isEmpty) return false;
    final fileIndex = WebDavPlayback._asInt(extras['webdavFileIndex']);
    final positionSeconds = position.inMilliseconds / 1000.0;
    WebDavListenLog.notePosition(positionSeconds);
    final now = DateTime.now();
    // 播放推进到新的一集：把自动缓存窗口往前推。
    _maybePrefetch(extras, bookPath, fileIndex);
    // 已经真正播到别的集：completed 切集目标作废。
    if (WebDavPlayback._advanceFromIndex != null && fileIndex != WebDavPlayback._advanceFromIndex) {
      WebDavPlayback._advanceFromIndex = null;
    }
    // 切集目标已真的播起来：保护解除，之后的 tick 照常写恢复基准。
    if (WebDavPlayback._switchTargetIndex != null && fileIndex == WebDavPlayback._switchTargetIndex) {
      WebDavPlayback._clearSwitchTarget();
    }
    final hold = WebDavPlayback._holdPersistUntil;
    // 切集还没落定（目标未确认且未超时）：旧集的残余 tick 不能覆盖恢复基准。
    final switchPending = WebDavPlayback._switchTargetIndex != null &&
        fileIndex != WebDavPlayback._switchTargetIndex &&
        WebDavPlayback._switchTargetAt != null &&
        now.difference(WebDavPlayback._switchTargetAt!) < const Duration(seconds: 30);
    if (!WebDavPlayback._loading && !switchPending && (hold == null || now.isAfter(hold))) {
      WebDavPlayback._lastGood = (index: fileIndex, position: positionSeconds);
      // 睡眠定时开着但还没记上起点（先定定时、后按播放）：现在记。
      if (WebDavSleepTimer.needsStartPoint) {
        final point = WebDavPlayback.currentPoint();
        if (point != null) WebDavSleepTimer.noteStart(point);
      }
      final recoveredAt = WebDavPlayback._recoveredAt;
      if (recoveredAt != null && WebDavPlayback._recoveries > 0 && now.difference(recoveredAt) >= WebDavPlayback._settleTime) {
        WebDavPlayback._recoveries = 0;
        WebDavPlayback._recoveredAt = null;
      }
      final lastSavedAt = WebDavPlayback._lastSavedAt;
      final key = '$bookPath#$fileIndex';
      final saveInterval = AppLifecycle.backgrounded ? WebDavPlayback._saveIntervalBackground : WebDavPlayback._saveInterval;
      if (key != WebDavPlayback._lastSavedKey ||
          lastSavedAt == null ||
          now.difference(lastSavedAt) >= saveInterval) {
        WebDavPlayback._persist(extras, positionSeconds, now);
      } else {
        WebDavPlayback._dirty = true;
      }
    }
    // 进度只进界面（详情页/播放页的已播文本）。锁屏听书时没人看，后台不广播，
    // 免得每个进度节拍都把一串界面监听者叫醒——落盘和自动跳过片头片尾照常。
    if (!AppLifecycle.backgrounded) {
      eventBus.fire(PlayPositionEvent(
        playItemID: bookPath,
        playItemLibraryID: WebDavPlayback.sourceType,
        fileIno: '$fileIndex',
        chapterStartDuration: 0,
        mediaItem: WebDavPlayback.currentItem,
        currentSyncDuration: positionSeconds,
      ));
    }
    return true;
  }

  static void noteUserPause() {
    // 用户主动按停：撤销连播出声校验、清掉播放意图，避免 1 秒后校验把
    // 刚按停的下一集又拉起来。
    WebDavPlayback._advanceAudibleCheckTimer?.cancel();
    WebDavPlayback._advanceAudibleCheckTimer = null;
    // 用户明确暂停优先于内部 pause 的豁免窗口。
    WebDavPlayback._advancePauseAt = null;
    WebDavPlayback._wantPlaying = false;
    WebDavPlayback._pausedAtCompleted = player.processingState == ProcessingState.completed;
    AudioRouteGuard.noteUserPause();
    WebDavSleepTimer.noteInteraction();
  }

  /// 用户主动发起播放：恢复「中断结束后可自动续播」的资格。
  static void noteUserPlay() {
    WebDavPlayback._pausedAtCompleted = false;
    AudioRouteGuard.noteUserPlay();
    WebDavSleepTimer.noteInteraction();
  }

  /// 用户显式拖动进度（播放页进度条 / ±15 秒 / 锁屏进度条）后调用。
  ///
  /// * 位置是用户刚选的：清掉暂停时刻，恢复播放时不能再按「暂停超过阈值自动
  ///   回退」把位置往回拉；
  /// * 立刻落盘：暂停态拖动后杀进程 / 被系统回收，进度不会退回拖动前；
  /// * 出错恢复基准 [_lastGood] 对齐新位置，之后出错也从这里续。
  static void noteUserSeek(Duration position) {
    if (WebDavPlayback._loading) return;
    final extras = WebDavPlayback._currentExtras();
    if (extras['sourceType'] != WebDavPlayback.sourceType) return;
    final seconds = position.inMilliseconds / 1000.0;
    ResumeRewindTracker.shared.reset();
    WebDavPlayback._lastGood = (index: WebDavPlayback._currentQueueIndex(), position: seconds);
    WebDavPlayback._persist(extras, seconds, DateTime.now());
  }

  /// 测试用：暂停回退的基准时刻（拖进度后应被清掉）。
  @visibleForTesting
  static DateTime? get pausedAtForTesting => ResumeRewindTracker.shared.pausedAt;

  /// App 启动时调一次（幂等）；可 await，确保中断/路由订阅已挂好再建 AudioPlayer。
  static Future<void> watchInterruptions() => AudioRouteGuard.initAsync();

  // ---------------------------------------------------------------- 蓝牙重连

  /// 蓝牙断开重连的「继续听？」询问同样由 [AudioRouteGuard] 统一处理，
  /// 不再是 WebDAV 专属。AudioPlayer 创建后调用，补上 playingStream 订阅。
  static void watchBtResume() {
    AudioRouteGuard.attachPlayer();
  }

  /// 生产退订入口：App 热重启/上层显式卸载时调用。
  static void disposeBtWatch() {
    AudioRouteGuard.dispose();
  }

  /// 全局 playerStateStream 的 WebDAV 分支：暂停即落盘，恢复播放时按需要回退。
  /// 播放历史和收听时长：不是 WebDAV 的内容也要过一遍（在里面把计时结束掉）。
  /// 当前播放点所在内嵌章节的起点（同步读内存缓存，与睡眠定时的章节定位同口径）；
  /// 无内嵌章节或缓存未就绪时返回 null，由上层退化为不越文件起点。
  static Duration? _currentChapterStart() {
    final item = WebDavPlayback.currentItem;
    final extras = item?.extras;
    if (extras == null) return null;
    final bookPath = extras['webdavBookPath'] as String?;
    final filePath = extras['webdavFilePath'] as String?;
    if (bookPath == null || bookPath.isEmpty || filePath == null || filePath.isEmpty) return null;
    final scopeKey = extras['webdavScopeKey'] as String? ?? '';
    final book = bookPath == '/' ? '' : bookPath;
    final chapters = WebDavChapters.cached(scopeKey: scopeKey, hrefPath: '$book/$filePath');
    if (chapters == null || chapters.isEmpty) return null;
    final seconds = player.position.inMilliseconds / 1000.0;
    final index = chapterIndexAt(chapters, seconds);
    if (index < 0 || index >= chapters.length) return null;
    return Duration(milliseconds: chapters[index].startMs);
  }

  static void trackState(PlayerState state) {
    // 播放器在载入/缓冲：后台缓存/预取让路，先把首帧声音放出来。所有音源
    // （WebDAV/百度/本地）共用同一个播放器，这里不按来源过滤。
    PlaybackIoGate.setAwaitingPlayback(
      state.processingState == ProcessingState.loading ||
          state.processingState == ProcessingState.buffering,
    );
    final listenBuffering = state.processingState == ProcessingState.loading ||
        state.processingState == ProcessingState.buffering;
    WebDavListenLog.onPlayerState(
      state.playing,
      WebDavPlayback.currentItem,
      buffering: listenBuffering,
      positionSeconds: player.position.inMilliseconds / 1000.0,
    );
    if (!WebDavPlayback.isCurrentSource) return;
    // 用户手动恢复/任何方式重新出声：不再需要「网络恢复自动续播」。
    if (state.playing) {
      WebDavPlayback._resumeAfterNetworkGiveUp = false;
      WebDavPlayback._resumeAfterNetworkDeadline = null;
      WebDavPlayback._resumeRetryTimer?.cancel();
      WebDavPlayback._resumeRetryTimer = null;
      WebDavPlayback._resumeRetryTries = 0;
    }
    if (state.processingState == ProcessingState.completed) {
      // 睡眠定时阻断自动连播规则与百度共用 PlaybackPolicy.blocksCompletedAdvance：
      // 章末定时已武装，或定时器已收尾停播（倒计时到点/无操作/章末）。不能先 seek
      // 切到下一集再靠 pause——startPlayback 落在 pause 之后会把刚停下的播放又拉起。
      final chapterEndArmed = WebDavSleepTimer.chapterEndArmed.value;
      if (PlaybackPolicy.blocksCompletedAdvance(
        chapterEndArmed: chapterEndArmed,
        stoppedByTimer: WebDavSleepTimer.stoppedByTimer,
      )) {
        WebDavPlayback._persistOnCompleted();
        if (chapterEndArmed) unawaited(WebDavSleepTimer.notifyEpisodeCompleted());
        return;
      }
      // just_audio 播完时 playing 仍为 true：completed 必须放在 playing 分支之前，
      // 否则永远进不来，平台在 initialIndex>0 / 部分队列上不自动连播时就停在原地。
      // 不是最后一集就主动 seekToNext 兜底；最后一集 hasNext=false，不抢。
      // 没缓存随机起播时平台可能没算出 hasNext，但 WebDAV 自己的队列下标知道
      // 下一集，所以 canAdvance 要把 [_files]+当前集下标也算进去。
      // ❗先清「想要在播」的标记再安排连播：_advanceAfterCompleted 一进来就会
      // 同步把它置回 true（它在第一个 await 之前就设好）。若放在下面连播之后，
      // 会把刚置上的 true 又抹回 false——随后连播失败走 _recoverNow 时
      // wasPlaying=false，恢复出来的下一集就停在暂停态不自动出声。
      // 连播推进途中的内部 pause（见 _advanceAfterCompleted）会再发一次
      // (playing=false, completed) 状态事件回到这里：那不是「播完了」，同样不能把
      // 刚置上的 _wantPlaying 抹掉——否则 seek 到起播之间若走 _recoverNow /
      // _upgradePartial，会按 autoPlay=false 收尾在暂停态。与下面 ready 分支的
      // 豁免同口径。
      if (!WebDavPlayback._advancingAfterCompleted) {
        WebDavPlayback._wantPlaying = false;
        ResumeRewindTracker.shared.reset();
      }
      final currentIndex = WebDavPlayback._currentQueueIndex();
      final queueHasNext = currentIndex >= 0 && currentIndex + 1 < WebDavPlayback._files.length;
      final canAdvance = (player.hasNext || queueHasNext) && player.loopMode != LoopMode.one;
      // 列表循环播到末集且平台停在 completed（没自己回绕）时，主动回到第 1 集；
      // 与 PlaybackPolicy.nextIndexAfterComplete（百度用）口径一致。
      final loopAllWrap = !canAdvance &&
          player.loopMode == LoopMode.all &&
          currentIndex >= 0 &&
          (player.sequence.length > 1 || WebDavPlayback._files.length > 1);
      if (canAdvance && !WebDavPlayback._advancingAfterCompleted) {
        if (WebDavPlayback._loading) {
          // 载入/升级正好在跑：先记下「这集播完了」，载入结束再补切集。
          WebDavPlayback._pendingAdvanceIndex = currentIndex;
          WebDavPlayback._pendingAdvanceBookPath = WebDavPlayback._currentExtras()['webdavBookPath'] as String? ?? WebDavPlayback._loadedBookPath;
        } else {
          unawaited(WebDavPlayback._advanceAfterCompleted());
        }
      } else if (loopAllWrap && !WebDavPlayback._advancingAfterCompleted && !WebDavPlayback._loading) {
        unawaited(WebDavPlayback._advanceAfterCompleted(wrapToFirst: true));
      }
      // 服务器故障降级到缓存后，connectivity 一直没变就不会触发升级——
      // 借每集播完的时机检查一次：在线且 partial → 升级回完整队列。
      // 能自动切下一集时不能立刻重载：_upgradePartial 会按“当前集”重载并把
      // 刚起播的下一集掐掉；等下一集播起来后再在后台换队列。
      if (WebDavPlayback._partial && WebDavPlayback._files.isNotEmpty && player.loopMode != LoopMode.one && !WebDavPlayback._pausedAtCompleted) {
        if (canAdvance) {
          if (!WebDavNetwork.isOffline) {
            WebDavPlayback._schedulePartialUpgrade(delay: const Duration(seconds: 5));
          }
        } else {
          // 先把后来才缓存好的集从磁盘补进 partial 队列（不需要服务器）；
          // 补不进去且在线时，再尝试换成完整清单。
          if (WebDavPlayback._loading) {
            // partial 队列的载入/升级正在跑：等它结束后再补切集。
            WebDavPlayback._pendingPartialAdvanceIndex = currentIndex;
            WebDavPlayback._pendingPartialAdvanceBookPath = WebDavPlayback._currentExtras()['webdavBookPath'] as String? ?? WebDavPlayback._loadedBookPath;
          } else {
            unawaited(WebDavPlayback._extendPartialFromCache(advanceAfterCompleted: true).then((extended) {
              // 另一个补队列正在进行时它返回 false（重入保护），它的 .then 会
              // 负责失败后的升级；这里不能抢着再开一个 upgrade 任务。
              if (!extended && !WebDavPlayback._extendingPartial && WebDavPlayback._partial && !WebDavPlayback._loading && !WebDavNetwork.isOffline) {
                unawaited(WebDavPlayback._upgradePartial(advanceAfterCompleted: true));
              }
            }));
          }
        }
      }
      WebDavPlayback._persistOnCompleted();
      return;
    }
    if (state.playing) {
      WebDavPlayback._wantPlaying = true;
      // 真正重新出声了：末尾按过暂停的标记作废（否则后面播完不再连播）。
      WebDavPlayback._pausedAtCompleted = false;
      if (state.processingState == ProcessingState.idle) {
        // 出错后的死状态（显示在播、其实队列已经空了）：重新载入才能接着播。
        if (!WebDavPlayback._loading) unawaited(WebDavPlayback._recoverNow());
        return;
      }
      final item = WebDavPlayback.currentItem;
      // 这本书真的响起来了：睡眠定时那一篇翻过去了。不能只放在「从暂停恢复」
      // 分支里——从定时停下的位置点重播时 _pausedAt 已被主动清空，旧标记会一直
      // 留到下次启动，让已经重新听过的书不再自动续播。
      final playingBook = item?.extras?['webdavBookPath'];
      final playingScope = item?.extras?['webdavScopeKey'] as String? ?? '';
      if (playingBook is String && playingBook.isNotEmpty) {
        final stop = WebDavStore.loadSleepStop();
        final playingIdentity = BookIdentity(scopeKey: playingScope, bookPath: playingBook);
        if (stop != null && stop.identity.matches(playingIdentity, currentScopeKey: WebDavStore.currentScopeKey)) {
          WebDavStore.clearSleepStop();
        }
      }
      // 恢复回退与非 WebDAV 队列共用 ResumeRewindTracker.shared 与
      // PlaybackPolicy.resumeRewindTarget：打断分档优先且不叠加普通暂停回退，
      // 普通暂停按 60s 门槛 + Smart Rewind 四次方缓出（上限 rewindSeconds），
      // 均不越过内嵌本章起点。
      final interruptionFor = AudioRouteGuard.consumeInterruptionDuration();
      if (interruptionFor != null) {
        ResumeRewindTracker.shared.reset();
        if (WebDavPrefs.autoRewind) {
          final target = PlaybackPolicy.resumeRewindTarget(
            interruptedFor: interruptionFor,
            position: player.position,
            chapterStart: _currentChapterStart(),
          );
          if (target != null) {
            LogUtils.log('WEBDAV', 'interruption rewind ${(player.position - target).inSeconds}s after ${interruptionFor.inSeconds}s interruption');
            unawaited(PlayerUtils.seek(target));
          }
        }
        return;
      }
      final pausedFor = ResumeRewindTracker.shared.consumePause(now: DateTime.now(), itemId: item?.id);
      if (pausedFor == null || item == null || !WebDavPrefs.autoRewind) return;
      // Smart Rewind：四次方缓出曲线（停顿越久回退越多，上限为设置的最大秒数），
      // 保底 2s、不超过暂停时长，也不越过内嵌本章起点或文件开头。
      final target = PlaybackPolicy.resumeRewindTarget(
        pausedFor: pausedFor,
        position: player.position,
        chapterStart: _currentChapterStart(),
        minPause: WebDavPrefs.rewindThreshold,
        maxInterval: Duration(seconds: WebDavPrefs.rewindSeconds),
      );
      if (target != null) {
        LogUtils.log('WEBDAV', 'smart rewind ${(player.position - target).inSeconds}s after a ${pausedFor.inSeconds}s pause');
        unawaited(PlayerUtils.seek(target));
      }
    } else if (state.processingState == ProcessingState.ready) {
      // 真正的暂停（加载、缓冲不算）：把没落盘的进度补上，并记下暂停时刻。
      // 连播推进途中的 pause 是内部动作（先 pause 清 completed 残留的
      // playing=true，再 seek+play 破 just_audio 短路），不是用户暂停：
      // 绝不能把 _wantPlaying 抹掉，也不能记 _pausedAt / 覆盖 _lastGood，
      // 否则锁屏下切到下一集后一旦 play 未立刻生效、走 _recoverNow 时会按
      // autoPlay=false 恢复出「切过去了却停在暂停态」的下一集。
      // 内部 pause 的状态事件可能晚到（锁屏/原生异步），用 _advancePauseAt
      // 留一个短窗口，避免 _advancingAfterCompleted 已清后才到达的事件穿透。
      final internalAdvancePause = WebDavPlayback._advancePauseAt != null &&
          DateTime.now().difference(WebDavPlayback._advancePauseAt!) < const Duration(seconds: 10);
      if (!WebDavPlayback._advancingAfterCompleted &&
          WebDavPlayback._advanceAudibleCheckTimer == null &&
          !internalAdvancePause &&
          WebDavPlayback._verifyingManualSwitch == 0) {
        WebDavPlayback._wantPlaying = false;
        if (WebDavPlayback._dirty) {
          WebDavPlayback._persist(WebDavPlayback._currentExtras(), player.position.inMilliseconds / 1000.0, DateTime.now());
        }
        // 用 _currentQueueIndex 而不是 _asInt：extras 里没有集下标时 _asInt 回 0，
        // 恢复基准会被错记成第 0 集。
        WebDavPlayback._lastGood = (index: WebDavPlayback._currentQueueIndex(), position: player.position.inMilliseconds / 1000.0);
        ResumeRewindTracker.shared.notePaused(now: DateTime.now(), itemId: WebDavPlayback.currentItem?.id);
      }
    }
  }
}
