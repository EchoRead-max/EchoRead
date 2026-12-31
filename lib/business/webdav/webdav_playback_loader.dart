part of 'webdav_playback.dart';

/// 由 webdav_playback.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavPlaybackLoader {
  _WebDavPlaybackLoader._();


  // ---------------------------------------------------------------- 加载

  /// 「同一份播放请求」的身份键：覆盖配置、起播参数和整份清单（路径/大小/
  /// 版本）。只比首尾路径会把「集数相同但中间一集或版本变了」误判成同一份，
  /// 复用出旧队列。
  @visibleForTesting
  static String playRequestKey({
    required WebDavConfig config,
    required String bookPath,
    required List<WebDavEntry> audioFiles,
    int startIndex = 0,
    double seekSeconds = 0,
    bool autoPlay = true,
    bool resume = false,
    bool partialList = false,
    bool preferLocalCache = false,
  }) {
    final buffer = StringBuffer(WebDavApi(config).scopeKey)
      ..write('|')
      ..write(bookPath)
      ..write('|')
      ..write(startIndex)
      ..write('|')
      ..write(seekSeconds.toStringAsFixed(3))
      ..write('|')
      ..write(autoPlay)
      ..write('|')
      ..write(resume)
      ..write('|')
      ..write(partialList)
      ..write('|')
      ..write(preferLocalCache);
    for (final entry in audioFiles) {
      buffer
        ..write('|')
        ..write(entry.hrefPath)
        ..write('|')
        ..write(entry.contentLength ?? -1)
        ..write('|')
        ..write(entry.etag)
        ..write('|')
        ..write(entry.lastModified);
    }
    return buffer.toString();
  }

  /// 载入播放队列。
  ///
  /// [resume] 为 true 时忽略 [startIndex] / [seekSeconds]，改用保存的进度。
  /// [partialList] 为 true 表示 [audioFiles] 只是已缓存的子集（离线），这种进度
  /// 不会被当成「整本听完」，联网后队列会自动换成完整的。
  ///
  /// 返回 [WebDavPlayResult.failed] 才需要提示用户；被后来的请求顶掉的那种不用管。
  static Future<WebDavPlayResult> play({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> audioFiles,
    int startIndex = 0,
    double seekSeconds = 0,
    bool autoPlay = true,
    bool resume = false,
    bool partialList = false,
    bool preferLocalCache = false,
  }) async {
    // 同一份请求已经在装载：复用它的结果。重复调用如果继续走下面的
    // _interruptLoad + ++_generation，会把正在列目录/装队列的那次打断，
    // 用户连点两下播放反而起不来。只有最新一次请求能命中这个缓存。
    final requestKey = playRequestKey(
      config: config,
      bookPath: bookPath,
      audioFiles: audioFiles,
      startIndex: startIndex,
      seekSeconds: seekSeconds,
      autoPlay: autoPlay,
      resume: resume,
      partialList: partialList,
      preferLocalCache: preferLocalCache,
    );
    final pending = WebDavPlayback._pendingPlay;
    if (pending != null && pending.key == requestKey && pending.seq == WebDavPlayback._playRequestSeq) {
      LogUtils.log('WEBDAV', 'play($bookPath) reuses in-flight request');
      return pending.future;
    }
    final requestSeq = ++WebDavPlayback._playRequestSeq;
    final completer = Completer<WebDavPlayResult>();
    // 无人复用的常见情况（单次调用）下 future 没有监听者：出错时 completeError
    // 会变成未捕获异步异常。挂一个忽略结果的监听，复用方仍能收到同一错误。
    completer.future.ignore();
    WebDavPlayback._pendingPlay = (key: requestKey, seq: requestSeq, future: completer.future);
    try {
      ++WebDavPlayback._generation;
      final generation = WebDavPlayback._generation;
      WebDavPlayback._lastErrorIndex = null;
      WebDavPlayback._recoveries = 0;
      WebDavPlayback._resumeWhenOnline = false;
      WebDavPlayback._resumeWaitStartedAt = null;
      WebDavPlayback._holdPartialUpgrade = false;
      // 用户主动选新书/新队列：上一集遗留的连播意图作废。
      WebDavPlayback._pendingAdvanceIndex = null;
      WebDavPlayback._pendingPartialAdvanceIndex = null;
      WebDavPlayback._pendingAdvanceBookPath = null;
      WebDavPlayback._pendingPartialAdvanceBookPath = null;
      WebDavPlayback._advanceRetryTimer?.cancel();
      WebDavPlayback._advanceRetryTimer = null;
      // 新一次播放请求要重置连播重试计数：否则上一次失败烧完 12 次后，
      // 本次会话里所有自动连播失败都不再重试。
      WebDavPlayback._advanceRetryTries = 0;
      // ❗不能在这里取消连播的出声校验：自动连播后的缓存升级 / 网络恢复重载
      // 都会递增 generation 并走到 play()，取消校验会把上一集刚挂的兜底抹掉，
      // 表现为「下一集已切过去却停住」（与 _scheduleAdvanceAudibleCheck 不再
      // 绑定 generation 的设计直接冲突）。校验按书路径 + 集下标自行判断过期，
      // 用户主动暂停由 noteUserPause() 单独取消。
      WebDavPlayback._advanceFromIndex = null;
      WebDavPlayback._advancePauseAt = null;
      WebDavPlayback._resumeAfterNetworkGiveUp = false;
      WebDavPlayback._resumeAfterNetworkDeadline = null;
      WebDavPlayback._resumeRetryTimer?.cancel();
      WebDavPlayback._resumeRetryTimer = null;
      WebDavPlayback._resumeRetryTries = 0;
      if (WebDavPlayback._loading) unawaited(_interruptLoad());
      // 睡眠定时可能恰好在排队/装载期间到点：这次载入完成时不能再自动开播。
      final sleepFiresAtStart = WebDavSleepTimer.fires;
      // 用户可能在排队/装载期间按了暂停：载入完成同样不能自动开播。
      final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
      final pauseSeqAtStart = AudioRouteGuard.userPauseSeq;
      final result = await _exclusiveLoad(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            audioFiles: audioFiles,
            startIndex: startIndex,
            seekSeconds: seekSeconds,
            autoPlay: autoPlay,
            resume: resume,
            partialList: partialList,
            preferLocalCache: preferLocalCache,
            generation: generation,
            sleepFiresAtStart: sleepFiresAtStart,
            pauseAtStart: pauseAtStart,
            pauseSeqAtStart: pauseSeqAtStart,
          );
      completer.complete(result);
      return result;
    } catch (e, stack) {
      completer.completeError(e, stack);
      rethrow;
    } finally {
      if (WebDavPlayback._pendingPlay?.seq == requestSeq) WebDavPlayback._pendingPlay = null;
    }
  }

  /// 用当前清单重新载入（出错恢复、离线子集换完整队列用）。
  /// 流式装载失败时的兜底：只把当前这一集缓存下来，返回本地文件路径。

  /// 轮询 .part 转正（上限 120 秒）；失败返回 null，调用方照常报错。

  static Future<String?> _cacheCurrentForPlayback(
    WebDavConfig config,
    String bookPath,
    String bookName,
    WebDavEntry entry, {
    int? generation,
    int? queueEpoch,
  }) async {
    // 代际必须在第一个 await 之前定下来：等目录/起下载期间用户可能换书，
    // 那时代际已经变了，若等到下面才读 _generation，拿到的是新值，循环里的
    // 「代际变了就放弃」永远不成立——旧加载会抱着闸门干等最多 120 秒。
    final gen = generation ?? WebDavPlayback._generation;
    try {
      WebDavCacheManager.downloadBook(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        files: [entry],
        manual: true,
        limit: 1,
        priorityStartIndex: 0,
        priority: true,
        // 兜底不是「整本缓存」：只补这一集，不能把清单改写成「这本书只有 1 集」。
        authoritativeList: false,
        playbackRecovery: true,
      );

      final scope = WebDavApi(config).scopeKey;
      // 确定性路径：新书没有任何缓存时 existingBookDir 会返回 null（目录到下载
      // 任务 create 才建出来），兜底在最需要它的场景（新书全远程）反而失效。
      // 直接构造路径，让轮询等到自动缓存把文件写进来。
      final cacheRoot = await WebDavCacheManager.cacheRoot();
      final bookDirName = WebDavCacheManager.bookDirName(bookPath);
      final dir = Directory('${cacheRoot.path}${Platform.pathSeparator}$scope${Platform.pathSeparator}$bookDirName');
      final path = WebDavCacheManager.localFilePath(dir, entry.relPathUnder(bookPath));
      final file = File(path);
      final want = entry.contentLength ?? 0;
      final relPath = entry.relPathUnder(bookPath);
      // 记住进闸时的代际：这段轮询跑在 _exclusive 闸门任务体里，一旦用户
      // 换书/发起下一次播放，立刻放弃等待——否则新书要干等最多 120 秒才起播。
      for (var i = 0; i < 240; i++) {
        if (await file.exists() && await file.length() > 0 && (want <= 0 || await file.length() >= want)) {
          // 文件先于清单落盘（rename 在提交 manifest 之前）：只看到文件就返回
          // 会让重装时版本状态还是 UNKNOWN，在线策略又把这一集打回网络流，
          // 兜底白等。等清单提交到 VALID 再交回去，严格保证重装走本地缓存。
          final snap = await WebDavCacheManager.localCacheSnapshot(bookPath, [entry], scopeKey: scope);
          if (snap.states[relPath] == CacheFileVersionState.valid) return path;
        }
        // 用户在「仅 Wi-Fi / 低电量」下不让自动下载：别在这里干等 120 秒，
        // 直接回去走原来的错误提示/恢复流程。与自动缓存共用同一套后台策略。
        if (!BackgroundTaskScheduler.policyAllows(BackgroundTaskKind.autoCache)) return null;
        if (gen != WebDavPlayback._generation) return null;
        // 另一个音源（百度）在这期间排了队列写请求：让位，别抱阀等完再抢回去。
        if (queueEpoch != null && PlayerQueueCoordinator.epoch != queueEpoch) return null;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'auto-cache before retry failed: $e');
    }
    return null;
  }

  static Future<bool> _reload({
    required bool autoPlay,
    int startIndex = 0,
    double seekSeconds = 0,
    bool resume = false,
    bool? preferLocalCache,
  }) async {
    final config = WebDavPlayback._config;
    final files = WebDavPlayback._files;
    if (config == null || files.isEmpty) return false;
    final extras = WebDavPlayback._currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : WebDavPlayback._loadedBookPath;
    final extraName = extras['webdavBookName'] as String? ?? '';
    final bookName = extraName.isNotEmpty ? extraName : WebDavPlayback._loadedBookName;
    if (bookPath.isEmpty) return false;
    ++WebDavPlayback._generation;
    final sleepFiresAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final pauseSeqAtStart = AudioRouteGuard.userPauseSeq;
    final result = await _exclusiveLoad(
          config: config,
          bookPath: bookPath,
          bookName: bookName,
          audioFiles: files,
          startIndex: startIndex,
          seekSeconds: seekSeconds,
          autoPlay: autoPlay,
          resume: resume,
          // 当前队列本来就是部分清单时，重载后仍然是部分清单：不能因为「重新
          // 载入」就把它当完整书，否则听完判定/自动缓存都会失真。
          partialList: WebDavPlayback._partial,
          // 部分队列本来就是「本地缓存兜底」：重载时继续优先用磁盘上已有的
          // 文件，不能因为 connectivity 还显示在线就把它们换成网络流。
          preferLocalCache: preferLocalCache ?? WebDavPlayback._partial,
          generation: WebDavPlayback._generation,
          sleepFiresAtStart: sleepFiresAtStart,
          pauseAtStart: pauseAtStart,
          pauseSeqAtStart: pauseSeqAtStart,
        );
    return result == WebDavPlayResult.ok;
  }

  /// 停掉正在进行的载入。超时的那一次其实还在后台跑，不停掉的话它晚点完成时
  /// 会顶掉现在的队列；用户换书时同理。
  static Future<void> _interruptLoad() async {
    try {
      // 打断在途装载：stop 同样进账本（超过 5 秒没回话就继续挂账），
      // 下一次装队列会先等它，不会在旧 stop 还在途时叠 setAudioSources。
      await PlayerQueueCoordinator.stopOnInterrupt();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'interrupt load failed: $e');
    }
  }

  /// 续播前先把清单备好。
  ///
  /// 缓存已经是整本：直接用缓存，不用等网络，没网也一样。否则联网取完整清单；
  /// 取不到（断网、服务器没响应）退回缓存里有的那几集，[partial] 标成不完整。
  static Future<({List<WebDavEntry> files, bool partial, int cachedCount, bool usedCache})> prepareResume(
    WebDavConfig config,
    String bookPath,
  ) async {
    // 缓存按书库（服务器/账号）隔离，读写都带这份配置的 scope。
    final scopeKey = WebDavApi(config).scopeKey;
    final progress = WebDavStore.loadProgress(bookPath, scopeKey: scopeKey);
    // 一次 reconcile 同时拿条目和统计：启动恢复以前要为此扫两遍缓存目录。
    final snapshot = await WebDavCacheManager.cacheSnapshot(bookPath, scopeKey: scopeKey);
    // iOS 可播口径（legacy 无清单缓存里可能混着 ogg/wma——AVPlayer 必炸）。
    final cached = (snapshot?.entries ?? const <WebDavEntry>[])
        // 按当前平台的可播口径过滤：iOS 排除 AVPlayer 必炸的 ogg/wma，
        // Android 不应跟着排除（原先硬编码 true 会误伤 Android 的缓存续播）。
        .where((e) => book_files.isPlayableEntry(e, ios: Platform.isIOS))
        .toList();
    final summary = snapshot?.summary;
    final plan = planLaunch(
      progress: progress,
      cached: cached,
      cacheTotal: summary?.total,
      cacheComplete: summary?.complete,
      offline: WebDavNetwork.isOffline,
    );
    if (plan.useCache) {
      return (
        files: WebDavPlayback.applyEpisodeSort(bookPath, cached, scopeKey: scopeKey),
        partial: plan.partial,
        cachedCount: cached.length,
        usedCache: true,
      );
    }
    try {
      final playlist = await WebDavPlayback.listBookPlaylist(config, bookPath).timeout(WebDavPlayback._listTimeout);
      // 目录展开超限/列目录失败的书清单不完整：照常续播，但要按部分列表
      // 传下去，不能当整本书——听完判定/自动缓存都会失真。
      return (
        files: WebDavPlayback.applyEpisodeSort(bookPath, playlist.files, scopeKey: scopeKey, groups: playlist.groups),
        partial: !playlist.complete,
        cachedCount: cached.length,
        usedCache: false,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'list for resume failed, fall back to cache: $e');
      // 本地一份缓存都没有时（第一次听/换的新书），回退只会给出空清单，
      // 让用户看到的是「没有音频」这种假原因。把真实原因（超时/HTTP错误）
      // 抛出去，界面才能提示重试；有缓存的书才走回退。
      if (cached.isEmpty) rethrow;
      return (
        files: WebDavPlayback.applyEpisodeSort(bookPath, cached, scopeKey: scopeKey),
        partial: true,
        cachedCount: cached.length,
        usedCache: true,
      );
    }
  }

  /// 启动时恢复上次的书：[autoPlay] 决定直接播还是停在原位等用户点。
  ///
  /// 用户在这期间手动选了书就直接让位（[play] 一被调用这里就作废）。
  /// 睡眠定时停在半夜里的那种，第二天打开不自己响起来，停在原地等用户点。
  static Future<void> resumeLastOnLaunch({required bool autoPlay}) async {
    try {
      if (WebDavPlayback._generation != 0) return;
      final last = WebDavStore.loadLastPlaying();
      final config = WebDavStore.loadConfig();
      final bookPath = last?['bookPath'];
      if (last == null || config == null || bookPath == null) return;
      final bookName = last['bookName'] ?? '';
      final progress = WebDavStore.loadProgress(bookPath, scopeKey: WebDavApi(config).scopeKey);
      final prepared = await prepareResume(config, bookPath);
      if (WebDavPlayback._generation != 0) return;
      // 启动续播在名单/缓存上可能要等几秒：这期间用户点了百度网盘的书，
      // 播放器已经被别的源占住，不能再拿上次的 WebDAV 队列把人家顶掉。
      if (player.sequenceState.currentSource?.tag is MediaItem) return;
      if (prepared.files.isEmpty) return;
      final sleepStop = WebDavStore.loadSleepStop();
      final launchIdentity = BookIdentity(scopeKey: WebDavApi(config).scopeKey, bookPath: bookPath);
      final stoppedByTimer =
          sleepStop != null && sleepStop.identity.matches(launchIdentity, currentScopeKey: launchIdentity.scopeKey);
      final result = await play(
        config: config,
        bookPath: bookPath,
        bookName: bookName,
        audioFiles: prepared.files,
        autoPlay: autoPlay && !stoppedByTimer && progress?.isFinished != true,
        resume: true,
        partialList: prepared.partial,
        // 整本缓存续播：prepareResume 返回的是从缓存清单重建的条目（不带
        // ETag/LM），在线时会被判成 UNKNOWN 而回退网络流。这里明确要求
        // 优先本地，否则「缓存已整本，不用等网络」的承诺会被悄悄破坏。
        preferLocalCache: prepared.usedCache,
      );
      // 缓存的“完整”只能证明清单里的路径都下过，不能证明服务器没换过内容。
      // 已经用缓存起播后，后台再对一次清单：内容变了/增删集时用新清单重载。
      if (result == WebDavPlayResult.ok && prepared.usedCache && !WebDavNetwork.isOffline) {
        unawaited(revalidateCacheResume(config, bookPath));
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'resume on launch failed: $e');
    }
  }

  /// 用完整性缓存起播后的后台校验：网络清单和本地缓存不一致时重载到新清单。
  ///
  /// 不阻塞启动/播放；网络失败、用户换书、正在载入时直接放弃。只处理完整清单，
  /// 截断清单不能替换当前播放队列。
  static Future<void> revalidateCacheResume(WebDavConfig config, String bookPath) async {
    final generation = WebDavPlayback._generation;
    final extras = WebDavPlayback._currentExtras();
    if (extras['webdavBookPath'] != bookPath || WebDavPlayback._partial || WebDavPlayback._loading || WebDavNetwork.isOffline) return;
    final book_files.WebDavBookPlaylist playlist;
    try {
      playlist = await WebDavPlayback.listBookPlaylist(config, bookPath).timeout(WebDavPlayback._listTimeout);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'revalidate cache resume failed: $e');
      return;
    }
    if (generation != WebDavPlayback._generation || WebDavPlayback._partial || WebDavPlayback._loading || WebDavNetwork.isOffline) return;
    final nowExtras = WebDavPlayback._currentExtras();
    if (nowExtras['webdavBookPath'] != bookPath || !playlist.complete) return;
    final currentPath = nowExtras['webdavFilePath'] as String? ?? '';
    final scopeKey = WebDavApi(config).scopeKey;
    final files = WebDavPlayback.applyEpisodeSort(bookPath, playlist.files, scopeKey: scopeKey, groups: playlist.groups);
    final decision = book_files.decidePartialUpgrade(
      current: WebDavPlayback._files,
      next: files,
      bookPath: bookPath,
      playingPath: currentPath,
    );
    final stale = await WebDavCacheManager.stalePathsFor(bookPath, files, scopeKey: scopeKey);
    if (decision == book_files.PartialUpgrade.none && stale.isEmpty) return;
    await WebDavPlayback.flush();
    if (generation != WebDavPlayback._generation) return;
    await play(
      config: config,
      bookPath: bookPath,
      bookName: nowExtras['webdavBookName'] as String? ?? '',
      audioFiles: files,
      autoPlay: WebDavPlayback._wantPlaying,
      resume: true,
      partialList: false,
    );
  }

  /// 手动缓存从哪一集开始：正在播的书用当前集（按相对路径校验），否则用保存的进度。
  /// 已经听过的集不再缓存；整本听完时也从最后一集开始，而不是回到第 0 集。
  static int cacheStartIndex(WebDavConfig config, String bookPath, List<WebDavEntry> files) {
    if (files.isEmpty) return 0;
    final scopeKey = WebDavApi(config).scopeKey;
    final now = WebDavPlayback.nowPlaying();
    // 同路径的书可能在两台服务器上：正在播的必须属于同一书库，不能拿另一台的
    // 当前集来定起点（旧数据没有 scopeKey 时按兼容处理）。
    final target = BookIdentity(scopeKey: scopeKey, bookPath: bookPath);
    if (now != null && now.identity.matches(target, currentScopeKey: scopeKey)) {
      final byPath = files.indexWhere((file) => file.relPathUnder(bookPath) == now.filePath);
      if (byPath >= 0) return byPath;
      if (now.fileIndex >= 0 && now.fileIndex < files.length) return now.fileIndex;
    }
    final progress = WebDavStore.loadProgress(bookPath, scopeKey: scopeKey);
    return WebDavProgress.cacheStartIndex(progress, files, bookPath);
  }

  /// 在线流装载失败、当前集还没缓存：「先自动缓存这一集再重试一次」的请求。
  ///
  /// 自动缓存要等下载落盘（最长 120 秒）：这段等待**绝不能占着全局队列写锁**，
  /// 否则期间用户的暂停/切集/其他音源的队列写全被堵在锁后面。所以 [_load]
  /// 只登记这份请求并结束本次写锁任务，由 [_exclusiveLoad] 在锁外等缓存，
  /// 再重新进锁装载（这次走本地文件）。
  /// 按 generation 隔离：重试登记属于某一次装载，别的代际进入装载不能把它清掉。
  static final Map<int, ({WebDavEntry entry, int queueEpoch})> _pendingCacheRetries = {};

  /// 装队列（写锁内）——[allowCacheRetry] 为 true 时，在线流打不开且当前集
  /// 没缓存会登记 [_pendingCacheRetries] 并返回 failed，由调用方在锁外处理。
  static Future<WebDavPlayResult> _load({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> audioFiles,
    required int startIndex,
    required double seekSeconds,
    required bool autoPlay,
    required bool resume,
    required bool partialList,
    required bool preferLocalCache,
    required int generation,
    int? sleepFiresAtStart,
    DateTime? pauseAtStart,
    int? pauseSeqAtStart,
    bool allowCacheRetry = true,
  }) async {
    // 排在后面的请求已经作废（用户又选了别的书）。
    if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;
    // 绑定本次装载所属的播放意图：装载期间用户暂停/切集会 beginIntent，
    // 这里排入的 play 必须因 token 过期作废，不能重新把播放拉起来。
    final loadIntent = PlaybackController.intent;
    // 同一代际上一轮留下的重试登记不属于这一次装载。
    _pendingCacheRetries.remove(generation);
    // 上一次切集/连播的目标保护随重载作废：装载完成后队列 extras 就是权威。
    WebDavPlayback._clearSwitchTarget();
    // 队列请求序号：进锁时它就是本次请求的号。全局锁是 FIFO 的（后叫号的
    // 请求后执行，所以「最新意图」天然最后生效）；这个序号只用来让**长等待**
    // （失败后自动缓存当前集再重试，最长 120 秒）提前让位，见 _cacheCurrentForPlayback。
    // 不在主路径上拿它作废整次装载：别的音源只是排了个队列写请求（可能落空，
    // 比如百度离线子集升级的前提已经不成立）就把 WebDAV 这次正常装载打断，
    // 会变成「用户点了书却什么都没播」。
    final queueEpoch = PlayerQueueCoordinator.epoch;
    try {
      // 只有当前代才拥有 loading 状态：旧加载的 finally 不能把新加载的 loading 清掉。
      // 放进 try 里：空清单/任何早退都由下面的 finally 负责清掉，不能把
      // _loading 永久留在 true（界面会一直显示加载中，恢复/重试都被挡住）。
      // 先置 loading 再处理 completed：这期间 errorStream 的恢复不能被放进来
      // 抢 generation，把刚排队的新载入顶掉。
      WebDavPlayback._loading = true;
      // 上一轮/上一本书留下的源错误类型不能影响这一代的恢复判断。
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
      if (audioFiles.isEmpty) return WebDavPlayResult.failed;
      // 上一本（或文件夹队列）播到了末尾：just_audio 播完后 playing 仍保持 true、
      // play() 会直接返回，此时只 setAudioSources 不会出声（界面还显示「在播」）。
      // 先把播放态清零，装好新队列后再 play() 才真正开始播。
      if (player.processingState == ProcessingState.completed) {
        try {
          // 已在全局队列写锁任务体内：直接走不排队的 pause 变体，避免与
          // 统一 FIFO 自己等自己死锁。
          await PlaybackController.pauseWithinQueueLock(timeout: const Duration(seconds: 5));
        } catch (e) {
          LogUtils.loge('WEBDAV', 'reset completed state failed: $e');
        }
      }
      WebDavProgress? saved;
      var index = startIndex;
      var position = seekSeconds < 0 ? 0.0 : seekSeconds;
      if (resume) {
        saved = WebDavStore.loadProgress(bookPath, scopeKey: WebDavApi(config).scopeKey);
        final start = WebDavProgress.resolveStart(saved, audioFiles, bookPath, allowIndexFallback: !partialList);
        index = start.index;
        position = start.position;
      } else if (index < 0 || index >= audioFiles.length) {
        index = 0;
      }
      // 越界防御（兜底保险）：resolveStart 和上面的分支都已把值收在安全范围，
      // 这里在真正使用前再夹一道，防后续改动引入越界下标；position 还要防
      // NaN/∞——它们会让下面的 Duration 构造直接抛异常。
      final clamped = WebDavProgress.clampStart(index, position, audioFiles.length);
      index = clamped.index;
      position = clamped.position;

      final scopeKey = WebDavApi(config).scopeKey;
      final meta = WebDavMetadata.display(bookPath, bookName);
      final title = meta.title.isNotEmpty ? meta.title : bookName;
      final author = meta.author;
      final metaCover = meta.coverUrl;
      final savedCoverHref = metaCover.isNotEmpty
          ? WebDavStore.noCover
          : (WebDavStore.loadCoverHref(bookPath, scopeKey: scopeKey) ?? WebDavStore.noCover);
      final hasDavCover = savedCoverHref != WebDavStore.noCover;
      // 封面优先级：用户自定义 > 刮削（公开图床）> 书目录（只用本地安全缓存）。
      // 绝不把 WebDAV 认证头交给通知栏/Image 的图片加载器：它们会跟随跨域重定向
      // 并继续把 Authorization 发出去，等于把账号密码送给第三方（与音频源的
      // 安全重定向是同一个必须守住的边界）。书目录封面由 BookCover 走
      // WebDavApi.downloadBytes（同源才带认证）落到本地缓存，这里只读本地文件。
      final customCoverPath = WebDavStore.customCoverVersionOf(bookPath, scopeKey: scopeKey) > 0
          ? await WebDavStore.loadCustomCover(bookPath, scopeKey: scopeKey)
          : null;
      final isAutoVector = customCoverPath != null &&
          WebDavStore.isAutoCustomCover(bookPath, scopeKey: scopeKey);
      Uri? artUri;
      Map<String, String>? artHeaders;
      if (customCoverPath != null && !isAutoVector) {
        // 用户亲手挑的封面最高优先级；自动矢量书封只是占位兜底，让位给真实封面。
        artUri = Uri.file(customCoverPath);
      } else if (metaCover.isNotEmpty) {
        // 刮削封面只接受网络图片：file/content 等协议不交给通知栏的图片加载器。
        final parsed = Uri.tryParse(metaCover);
        if (parsed != null && (parsed.scheme == 'http' || parsed.scheme == 'https')) {
          artUri = parsed;
          artHeaders = WebDavMetadata.coverHeaders(metaCover);
        }
      } else if (hasDavCover) {
        final localCover = await WebDavCacheManager.cachedCoverFile(savedCoverHref, scopeKey: scopeKey);
        if (localCover != null) artUri = Uri.file(localCover.path);
      }
      if (artUri == null && customCoverPath != null) artUri = Uri.file(customCoverPath);

      final cachedDir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      final local = await WebDavCacheManager.localCacheSnapshot(bookPath, audioFiles, scopeKey: scopeKey);
      final cached = local.files;
      final states = local.states;
      // 服务器原地换过内容（ETag/Last-Modified/大小变了）：本地那份不能再用。
      // 删掉过期文件并回退成网络源；自动缓存会在后续窗口重新下载它。
      var stalePaths = const <String>{};
      final stale = <String>{
        for (final item in states.entries)
          if (item.value == CacheFileVersionState.stale) item.key,
      };
      if (stale.isNotEmpty) {
        await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: scopeKey);
        for (final relPath in stale) {
          cached.remove(relPath);
          states.remove(relPath);
        }
        stalePaths = stale;
      }
      // 当前这一集的本地文件做一次完整性校验：大小相同但尾部损坏/截断的
      // 文件不能当有效缓存（edge_fp 是下载时记的首尾指纹）。
      final startRel = audioFiles[index].relPathUnder(bookPath);
      // 当前集 + 下一集一起做指纹校验：连播/手动切集马上要用的就是下一集，
      // 损坏的 VALID 文件拖到切集才暴露，恢复链还要先吃几秒退避。
      final checkRels = <String>{startRel};
      if (index + 1 < audioFiles.length) {
        checkRels.add(audioFiles[index + 1].relPathUnder(bookPath));
      }
      for (final rel in checkRels) {
        if (states[rel] != CacheFileVersionState.valid) continue;
        try {
          final broken = await WebDavCacheManager.verifyIntegrity(
            bookPath,
            scopeKey: scopeKey,
            only: {rel},
          );
          if (broken.isNotEmpty) {
            LogUtils.logw('WEBDAV', 'cached file integrity broken: ${broken.first.reason}');
            // 指纹「读不了」可能是临时锁/IO 抖动：保留文件只当无效本轮走流，
            // 真损坏（缺失/大小不一致/指纹不一致）才删残片。
            final unreadable = broken.any((b) => b.reason == '边缘指纹无法读取');
            if (!unreadable) {
              await WebDavCacheManager.discardCachedFiles(bookPath, {rel}, scopeKey: scopeKey);
              stalePaths = {...stalePaths, rel};
            }
            cached.remove(rel);
            states.remove(rel);
          }
        } catch (e) {
          LogUtils.loge('WEBDAV', 'verify current cache failed: $e');
        }
      }
      final offline = WebDavNetwork.isOffline;
      // 部分队列是缓存兜底：即使 connectivity 还显示在线（NAS 关机/路由没外网
      // 时很常见），也必须优先用磁盘上已有的文件，否则缓存等于白下。
      final allowUnverified = offline || preferLocalCache || partialList;
      bool usable(String relPath) {
        final state = states[relPath];
        if (state == CacheFileVersionState.valid) return true;
        // 离线/缓存兜底：版本不明/清单丢失的旧缓存允许播放（标成未验证）；
        // 在线走流时不能把旧文件当成服务器当前版本。
        return allowUnverified &&
            (state == CacheFileVersionState.unknown || state == CacheFileVersionState.invalid);
      }

      // 这一份队列里还有多少集要本地播：在线只算 VALID，离线允许 UNKNOWN 降级。
      final allCached = audioFiles.every((entry) => usable(entry.relPathUnder(bookPath)));
      WebDavPlayback._bookFullyCached = !partialList && allCached;
      WebDavPlayback._queueHasRemote = !allCached;

      final fileCount = audioFiles.length;
      // 播放决策追踪（排查「明明有缓存却走网络/下一集没声」用）：一行看懂这代
      // 队列每集判了什么状态、各选了什么源。v=版本证实 u=未知 i=无效 s=过期。
      var vCount = 0, uCount = 0, iCount = 0, sCount = 0;
      for (final entry in audioFiles) {
        switch (states[entry.relPathUnder(bookPath)]) {
          case CacheFileVersionState.valid: vCount++;
          case CacheFileVersionState.unknown: uCount++;
          case CacheFileVersionState.invalid: iCount++;
          case CacheFileVersionState.stale: sCount++;
          case null: break;
        }
      }
      LogUtils.log(
        'WEBDAV',
        'queue decision: total=$fileCount offline=$offline v=$vCount u=$uCount i=$iCount s=$sCount',
      );
      final sources = <AudioSource>[];
      // AudioSource 基类不暴露 tag，下标对应的 MediaItem 另存一份。
      final items = <MediaItem>[];
      // 隐私模式：锁屏和通知里不露书名/集名/封面。
      final privacy = WebDavPrefs.privacyMode;
      for (var i = 0; i < fileCount; i++) {
        final entry = audioFiles[i];
        final relPath = entry.relPathUnder(bookPath);
        final isLocal = usable(relPath);
        final unverified = isLocal && states[relPath] != CacheFileVersionState.valid;
        if (unverified) LogUtils.logw('WEBDAV', 'playing unverified cache: $relPath');
        final tag = MediaItem(
          id: 'webdav_${WebDavApi.djb2Hex(bookPath)}_$i',
          title: privacy ? '♪ ${i + 1}/$fileCount' : WebDavPlayback.episodeTitle(entry, bookPath),
          album: privacy ? 'EchoRead' : title,
          artist: privacy ? '' : author,
          artUri: privacy ? null : artUri,
          artHeaders: privacy ? null : artHeaders,
          extras: {
            'sourceType': WebDavPlayback.sourceType,
            'webdavBookPath': bookPath,
            'webdavBookName': bookName,
            'webdavScopeKey': scopeKey,
            'webdavFileIndex': i,
            'webdavFileCount': fileCount,
            'webdavFileName': entry.name,
            'webdavFilePath': relPath,
            // 文件版本指纹：静音/响度段表按它判断缓存是否过期；不带上的话
            // 服务器原地换文件后旧段表还会继续用。
            'webdavETag': entry.etag,
            'webdavLastModified': entry.lastModified,
            'webdavContentLength': entry.contentLength ?? 0,
            'webdavIsLocal': isLocal,
            'webdavCacheUnverified': unverified,
            'webdavPartial': partialList,
            'webdavPrivacy': privacy,
            'webdavCoverUrl': artUri?.toString() ?? '',
            // 封面认证头已不再交给通知栏/图片加载器，这里恒为 false（保留字段兼容旧读取方）。
            'webdavCoverAuth': false,
          },
        );
        final AudioSource source;
        if (isLocal && cachedDir != null) {
          source = AudioSource.file(
            WebDavCacheManager.localFilePath(cachedDir, relPath),
            tag: tag,
          );
        } else {
          // 不能把认证头直接交给 just_audio：它的本地代理在跨域重定向后仍会
          // 带原始 Authorization。改走 WebDavStreamAudioSource，由 WebDavApi
          // 统一做「同源才带认证」的安全重定向和 Range 校验。
          //
          // 边播边缓存：这一集还没缓存时，把流里已经收到的字节顺手写进缓存
          // （旁路写盘，不额外发请求）。跳到中途开始播/用户拖进度时会自动放弃。
          final writer = WebDavCacheManager.streamWriter(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            entry: entry,
          );
          source = WebDavStreamAudioSource(
            config: config,
            entry: entry,
            tag: tag,
            onChunk: writer?.accept,
            onWindowEnd: writer?.pause,
          );
        }
        sources.add(source);
        items.add(tag);
      }
      if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;

      // 启动续播时把「上次暂停时刻」设成进度保存时间，第一次按播放才知道要回退多少。
      ResumeRewindTracker.shared.restoreBaseline(
        pausedAt: saved != null && saved.updatedAt.isNotEmpty ? DateTime.tryParse(saved.updatedAt) : null,
        itemId: items[index].id,
      );
      WebDavPlayback._lastSavedAt = null;
      WebDavPlayback._lastSavedKey = null;
      WebDavPlayback._dirty = false;

      try {
        // 切书/重载前必须先确认为旧队列真的停住：只依赖 setAudioSources 自动
        // 替换时，平台层的旧回调/旧原生队列可能晚到，把新队列顶掉——表现就是
        // 「切书后无法播放、必须重启 App」。
        //
        // 这里绝不能像旧版那样「stop 超时就当完成、接着 setAudioSources」：
        // `stop()` 的 Future 超时不等于原生操作已取消，那条 stop 还在原生层
        // 跑，新队列装好之后它才落地 → 新集显示在播、实际被停成 idle（无声）。
        // stopForNewQueue 没等到平台回话就返回 false，此时不允许继续装队列，
        // 直接走失败恢复（旧 stop 迟到时没什么新队列能被它停）。
        final stopped = await PlayerQueueCoordinator.stopForNewQueue();
        if (!stopped) {
          LogUtils.loge('WEBDAV', 'old queue stop not confirmed, refuse to install new queue');
          return generation != WebDavPlayback._generation ? WebDavPlayResult.superseded : WebDavPlayResult.failed;
        }
        if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;
        await player
            .setAudioSources(
              sources,
              initialIndex: index,
              initialPosition: Duration(milliseconds: (position * 1000).round()),
            )
            .timeout(WebDavPlayback._loadTimeout);
      } on TimeoutException {
        await _interruptLoad();
        return generation == WebDavPlayback._generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
      } on PlayerInterruptedException {
        return WebDavPlayResult.superseded;
      } on PlayerException catch (e) {
        // 音源装载失败（服务器/代理的 Range、TLS、连接问题、格式不支持、解码器
        // 出错等）：不外抛打断加载流程，停掉半装的队列、记日志，走 failed 让既有
        // errorStream → handleError 链路提示用户，可重试换集。外层 catch 仍是最后兜底。
        LogUtils.loge('WEBDAV', 'setAudioSources failed: ${e.code} ${e.message}');
        await _interruptLoad();
        if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;
        // 在线流打不开而这一集还没缓存：登记「自动缓存当前集再重试一次」，
        // 由 [_exclusiveLoad] 在写锁外等下载（避免堵塞用户命令与其它音源）。
        final currentRel = audioFiles[index].relPathUnder(bookPath);
        if (allowCacheRetry && !cached.containsKey(currentRel)) {
          _pendingCacheRetries[generation] = (entry: audioFiles[index], queueEpoch: queueEpoch);
        }
        return WebDavPlayResult.failed;
      }
      // 加载期间用户又选了别的书（或换了音源）：这一份不播。
      if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;

      WebDavPlayback._config = config;
      WebDavPlayback._loadedBookPath = bookPath;
      WebDavPlayback._loadedBookName = bookName;
      // 容量淘汰时保护正在播放的这本书（按它自己的书库身份）。
      WebDavCacheManager.notePlaying(bookPath, WebDavApi(config).scopeKey);
      WebDavPlayback._files = List<WebDavEntry>.unmodifiable(audioFiles);
      WebDavPlayback._partial = partialList;
      if (!partialList) {
        WebDavPlayback._partialUpgradeTries = 0;
      } else if (!WebDavNetwork.isOffline) {
        // 在线却装进了部分队列（旧的离线子集/截断列表/缓存兜底）：尽快重列完整
        // 播放清单，否则用户会看到「只有 6 集、下一集播不了」。
        WebDavPlayback._partialUpgradeTries = 0;
        WebDavPlayback._schedulePartialUpgrade();
      }
      // 刚换书/重载：先把「上一集/上一位置」对齐到这次的起点。否则换书后
      // 一秒内出错，降级缓存会拿旧书的 _lastGood 下标去找另一集。
      WebDavPlayback._lastGood = (index: index, position: position);
      final sleepStopped = sleepFiresAtStart != null && WebDavSleepTimer.fires != sleepFiresAtStart;
      // 装载/排队期间用户按了暂停：这次载入只装队列，不自动开播。
      // 时间戳在快速测试/同毫秒连按时可能相同，用户暂停序号兜底。
      final userPaused = (pauseAtStart != null && AudioRouteGuard.lastUserPauseAt != pauseAtStart) ||
          (pauseSeqAtStart != null && AudioRouteGuard.userPauseSeq != pauseSeqAtStart);
      final stopped = sleepStopped || userPaused;
      WebDavPlayback._wantPlaying = autoPlay && !stopped;
      WebDavPlayback._holdPersistUntil = DateTime.now().add(const Duration(seconds: 2));
      WebDavPlayback._skipIntroDone = null;
      WebDavPlayback._skipOutroDone = null;
      WebDavPlayback._outroSkipGate.reset();
      // 片尾武装按「本集见过的最小位置」判定：换书/重载必须清掉上一轮的最小值，
      // 否则上一次正常从 0 播过的同一集会让「从片尾附近恢复」被误判为已武装。
      WebDavPlayback._outroArmKey = null;
      WebDavPlayback._outroArmMinPos = Duration.zero;
      WebDavPlayback._ensureWatchingNetwork();
      if (autoPlay && !stopped) {
        // 播放启动 fire-and-forget：只发起播放并立即返回，加载流程不再挂在
        // 「播放中」——_loading 长期为 true、最近在听/自动缓存/清理全部被推迟。
        // 源此刻已装好，播放启动失败不回滚加载（用户手点播放键即可重试），
        // 错误经这里记日志并走既有 errorStream 链路。
        PlaybackController.startPlayback(intentToken: loadIntent);
        // 锁屏/后台的重载也走这条起播路径（completed 后队列只剩当前一集、
        // 缓存后重载下一集等）。just_audio 的 play() 在 audioSession.setActive
        // 返回 false 时会静默翻回 playing=false，必须同样挂出声校验；否则只有
        // 直接 seek 的连播有兜底，重载路径会出现「下一集已切过去却暂停」。
        // 原生暂停还挂着（早已发出但平台未回话）时 startPlayback 会拒绝发 play：
        // 同样挂出声校验，由它等确认后补 pause+play，不能停在无一声状态。
        if (AppLifecycle.backgrounded || PlaybackController.hasPendingNativePause) {
          WebDavPlayback._scheduleAdvanceAudibleCheck(index, bookPath);
        }
      }

      // 载入成功才记「最近在听」：加载失败的书不该下次启动又被恢复出来。
      // 不等播放启动——加载成功即保存，保证最近在听/自动缓存数秒内就位。
      WebDavStore.saveLastPlaying(bookPath: bookPath, bookName: bookName);
      if (!partialList) {
        // 不变式：只有完整清单才允许自动缓存。部分列表（离线兜底子集、目录
        // 截断）缺哪些集是未知的，自动缓存会把缺角清单记成「整本已缓存」，
        // 之后离线恢复就会拿它当完整书。截断/离线的书让用户手动按需缓存。
        // 自动缓存只预取当前集之后的几集：当前集正在流式播放，不重复下载。
        WebDavPlayback._prefetchIndex = index;
        if (!allCached) {
          WebDavCacheManager.downloadBook(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            files: audioFiles,
            priorityStartIndex: index,
            priority: true,
            autoAhead: WebDavCacheManager.autoCacheAhead,
            refreshPaths: stalePaths,
            knownCached: cached,
          );
        }
      } else {
        WebDavPlayback._prefetchIndex = index;
      }
      // 换了书，之前听完的那些可以清缓存了（它们已经不在播放器里）。
      unawaited(WebDavCacheManager.cleanupFinishedIfEnabled(
        exceptBookPath: bookPath,
        exceptScopeKey: WebDavApi(config).scopeKey,
      ));
      // 这一代已经装好：上一次源错误的类型不应再影响后续恢复判断。
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
      return WebDavPlayResult.ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'load $bookPath failed: $e');
      return generation == WebDavPlayback._generation ? WebDavPlayResult.failed : WebDavPlayResult.superseded;
    } finally {
      // 旧代加载结束时新一代可能已经在跑：不能把新的 _loading 清掉。
      if (generation == WebDavPlayback._generation) {
        WebDavPlayback._loading = false;
        _runPendingAdvanceIfAny();
      }
    }
  }

  /// 进全局队列写锁装队列；在线流打不开而当前集还没缓存时，在**锁外**等
  /// 自动缓存落盘，再重新进锁装卸一次（这一次走本地文件）。
  ///
  /// 自动缓存最长等 120 秒，绝不能占着写锁等：否则用户的暂停 / 切集 / 另一个
  /// 音源的队列写全部堵在锁后面。等待期间仍算「在装载」（[_loading] = true）：
  /// 其它恢复 / 子集升级路径不能趁机插进来。
  static Future<WebDavPlayResult> _exclusiveLoad({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> audioFiles,
    required int startIndex,
    required double seekSeconds,
    required bool autoPlay,
    required bool resume,
    required bool partialList,
    required bool preferLocalCache,
    required int generation,
    int? sleepFiresAtStart,
    DateTime? pauseAtStart,
    int? pauseSeqAtStart,
  }) async {
    final result = await _exclusive(() => _load(
          config: config,
          bookPath: bookPath,
          bookName: bookName,
          audioFiles: audioFiles,
          startIndex: startIndex,
          seekSeconds: seekSeconds,
          autoPlay: autoPlay,
          resume: resume,
          partialList: partialList,
          preferLocalCache: preferLocalCache,
          generation: generation,
          sleepFiresAtStart: sleepFiresAtStart,
          pauseAtStart: pauseAtStart,
          pauseSeqAtStart: pauseSeqAtStart,
        ));
    final retry = _pendingCacheRetries.remove(generation);
    if (retry == null) return result;
    if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;
    LogUtils.logw('WEBDAV', 'stream load failed, auto-cache current file and retry (outside queue lock)');
    // 等待缓存期间仍算「在装载」：其它恢复 / 升级路径不得插进来抢这一代。
    WebDavPlayback._loading = true;
    var restarted = false;
    try {
      final localPath = await _cacheCurrentForPlayback(
        config,
        bookPath,
        bookName,
        retry.entry,
        generation: generation,
        queueEpoch: retry.queueEpoch,
      );
      if (generation != WebDavPlayback._generation) return WebDavPlayResult.superseded;
      if (localPath == null) return WebDavPlayResult.failed;
      LogUtils.log('WEBDAV', 'auto-cache current file done, retry load with local file');
      restarted = true;
      return await _exclusive(() => _load(
            config: config,
            bookPath: bookPath,
            bookName: bookName,
            audioFiles: audioFiles,
            startIndex: startIndex,
            seekSeconds: seekSeconds,
            autoPlay: autoPlay,
            resume: resume,
            partialList: partialList,
            preferLocalCache: preferLocalCache,
            generation: generation,
            sleepFiresAtStart: sleepFiresAtStart,
            pauseAtStart: pauseAtStart,
            pauseSeqAtStart: pauseSeqAtStart,
            // 重试只做一次：再装不上就按失败收尾（不循环缓存）。
            allowCacheRetry: false,
          ));
    } finally {
      // 没能走到第二次 _load 时，_loading 要自己清掉（第二次 _load 会在自己的
      // finally 里清）；代际已变则说明新一代装载接手了，不能碰。
      if (!restarted && generation == WebDavPlayback._generation) WebDavPlayback._loading = false;
    }
  }

  /// completed 事件被 _loading 挡住时，载入结束后在这里补一次切集。
  ///
  /// 电梯/Wi-Fi 切换常见时序：网络事件触发降级/升级重载，正好同时这集播完；
  /// 旧逻辑直接 return，连播意图就永久丢了。这里按「播完那一集的下标」判断，
  /// 如果重载已经换了当前集（例如降级跳集），就不重复跳。
  static void _runPendingAdvanceIfAny() {
    if (WebDavPlayback._loading) return;
    final pending = WebDavPlayback._pendingAdvanceIndex;
    if (pending != null) {
      WebDavPlayback._pendingAdvanceIndex = null;
      final pendingBook = WebDavPlayback._pendingAdvanceBookPath;
      WebDavPlayback._pendingAdvanceBookPath = null;
      if (pendingBook != null && pendingBook.isNotEmpty && WebDavPlayback._loadedBookPath.isNotEmpty && pendingBook != WebDavPlayback._loadedBookPath) {
        return;
      }
      if (WebDavPlayback._currentQueueIndex() != pending) return;
      if (!WebDavPlayback._advancingAfterCompleted) unawaited(WebDavPlayback._advanceAfterCompleted());
      return;
    }
    final partialPending = WebDavPlayback._pendingPartialAdvanceIndex;
    if (partialPending != null) {
      WebDavPlayback._pendingPartialAdvanceIndex = null;
      final pendingBook = WebDavPlayback._pendingPartialAdvanceBookPath;
      WebDavPlayback._pendingPartialAdvanceBookPath = null;
      if (pendingBook != null && pendingBook.isNotEmpty && WebDavPlayback._loadedBookPath.isNotEmpty && pendingBook != WebDavPlayback._loadedBookPath) {
        return;
      }
      if (WebDavPlayback._currentQueueIndex() != partialPending) return;
      if (!WebDavPlayback._partial) {
        // 重载已经把 partial 升级成完整清单：按普通 completed 继续。
        if (!WebDavPlayback._advancingAfterCompleted) unawaited(WebDavPlayback._advanceAfterCompleted());
        return;
      }
      unawaited(WebDavPlayback._extendPartialFromCache(advanceAfterCompleted: true).then((extended) {
        if (!extended && !WebDavPlayback._extendingPartial && WebDavPlayback._partial && !WebDavPlayback._loading && !WebDavNetwork.isOffline) {
          unawaited(WebDavPlayback._upgradePartial(advanceAfterCompleted: true));
        }
      }));
    }
  }

  /// 播完（completed）后从头重播。
  ///
  /// completed 时 playing 是残留的 true：seek 只会切换条目不出声，直接 play()
  /// 又会被 just_audio 的 `if (playing) return` 本地短路（见
  /// [PlayerUtils.ensureAudibleAfterSkip]）。pause+play 才是完整的「重播」。
  static Future<void> replayFromStart() async {
    // completed 瞬间自动连播可能正在推进（_advanceAfterCompleted）：别跟它抢
    // seek——谁后写谁赢会让终态取决于毫秒级时序。连播本身就会出声，直接让位。
    if (WebDavPlayback._advancingAfterCompleted) return;
    WebDavPlayback.noteUserPlay();
    // 明确回卷重播：清掉暂停时刻/暂停条目，避免恢复播放时又触发暂停回退。
    ResumeRewindTracker.shared.reset();
    // 重播全程（pause → seek → 出声验收）有多个 await：期间用户按了暂停 /
    // 睡眠定时到点 / 来电中断，必须让位，不能把刚停下的播放又拉起来。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    bool aborted() =>
        AudioRouteGuard.isInterrupted ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    try {
      // completed 时 playing 仍为 true，直接 seek 不保证原生端重新出声；
      // 先 pause 清播放态，seek 回起点后再显式 play。
      if (player.processingState == ProcessingState.completed) {
        await WebDavPlayback._pauseWithDeadline();
      }
      if (aborted()) return;
      await PlayerUtils.seek(Duration.zero, index: 0);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'replay seek failed: $e');
    }
    if (aborted()) return;
    await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: aborted);
  }

  /// 手动切上一集/下一集（播放页按钮、队列面板、书签跳转共用）。
  ///
  /// 关键在收尾的 [PlayerUtils.ensureAudibleAfterSkip]：completed 后 playing 是
  /// 残留的 true，直接 play() 会被 just_audio 本地短路（「有缓存的下一集点了
  /// 没声」的根因）；pause+play 才真正发到平台。
  static Future<bool> skipEpisode(int delta, {bool userInitiated = true}) async {
    // 手动切集 = 用户明确的「要出声」意图：重置恢复预算并记录用户播放时刻；
    // 自动动作传 userInitiated: false 时不刷新用户播放意图。
    if (userInitiated) WebDavPlayback.noteUserPlay();
    // 守卫基线必须在第一个 await 之前取：seek/重载期间用户按了暂停或睡眠定时
    // 到点，验收阶段必须能识别出来并让位，不能验收时重新取基线把用户暂停漏掉。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final token = ++WebDavPlayback._manualSwitchSeq;
    final now = WebDavPlayback.nowPlaying();
    if (now == null) {
      // 非 WebDAV 队列（如百度网盘）：用序列下标直接 seek，不依赖
      // hasNext——completed 态它经常是 false，next() 会变空操作。
      final sequence = player.sequenceState.sequence;
      final index = player.sequenceState.currentIndex ?? player.currentIndex;
      int? target;
      int? seekIndex;
      if (index != null && sequence.isNotEmpty) {
        target = (index + delta).clamp(0, sequence.length - 1);
        // 听书惯例：上一集在本集已听 >5s → 回本集开头；≤5s 才真切上一集。
        // 首集按上一集 = 重头播当前集（与 WebDAV 分支/player.dart 契约一致）；
        // 末集按下一集保持无动作（与 WebDAV 的 next() 越界语义一致）。
        final replayCurrent = delta < 0 &&
            (target == index || player.position > const Duration(seconds: 5));
        // ❗重听本集必须 seek 当前集 index，不能 seek 已经 -1 的 target，
        // 否则「上一集」在已听 >5s 时会跳到上一集的 0 秒。
        seekIndex = replayCurrent ? index : target;
        if (replayCurrent ||
            target != index ||
            player.processingState == ProcessingState.completed) {
          final ok = await PlayerUtils.seekWithResult(Duration.zero, index: seekIndex);
          if (token != WebDavPlayback._manualSwitchSeq) return false;
          if (!ok) return false;
        }
      } else if (delta < 0) {
        await PlayerUtils.previous();
      } else {
        await PlayerUtils.next();
      }
      if (token != WebDavPlayback._manualSwitchSeq) return false;
      final audible = await PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: seekIndex ?? target,
        verify: true,
        shouldAbort: () => _manualSwitchAborted(token, firesAtStart, pauseAtStart),
      );
      // 切集动作已完成，只是用户/系统主动停下：不是切集失败，别弹错或重启播放。
      return audible || _manualSwitchAborted(token, firesAtStart, pauseAtStart);
    }
    final identity = now.identity;
    if (delta > 0) {
      // WebDAV 下一集：缓存后本地源 / partial 补缓存都由 next() 收口。
      WebDavPlayback._wantPlaying = true;
      return next(userInitiated: userInitiated);
    }
    // 手动切集即表达「要出声」的意图；避免验收窗口里被内部 pause 的
    // 延迟状态事件误判成用户暂停。
    WebDavPlayback._wantPlaying = true;
    // 听书惯例：上一集在本集已听 >5s → 先回本集开头，≤5s 才真切
    // 上一集——回听语境的高频意图是「重听这段」，不是换集。
    if (PlaybackPolicy.prevAction(delta: delta, index: now.fileIndex, position: player.position) ==
        PrevAction.replay) {
      final prevGood = WebDavPlayback._lastGood;
      final ok = await seekTo(now.fileIndex, position: 0);
      LogUtils.log('WEBDAV', 'prev: >5s into episode, replay from 0 (seekOk=$ok)');
      if (token != WebDavPlayback._manualSwitchSeq) return false;
      if (!ok) {
        WebDavPlayback._lastGood = prevGood;
        _onManualSwitchFailed(token);
        return false;
      }
      // 验收失败走恢复链时必须回到「用户要重听的本集 0 秒」，不能拿旧位置/旧集。
      WebDavPlayback._lastGood = (index: now.fileIndex, position: 0.0);
      return _verifyManualSwitch(
        now.fileIndex,
        token,
        firesAtStart: firesAtStart,
        pauseAtStart: pauseAtStart,
        identity: identity,
      );
    }
    // fileCount 异常（旧队列/损坏 tag）时不能拿 -1 当 clamp 上界：直接退回
    // 平台的上一个，避免 ArgumentError 把切集按钮变成崩溃。
    if (now.fileCount <= 0) {
      await PlayerUtils.previous();
      if (token != WebDavPlayback._manualSwitchSeq) return false;
      return _verifyManualSwitch(
        player.currentIndex,
        token,
        firesAtStart: firesAtStart,
        pauseAtStart: pauseAtStart,
        identity: identity,
      );
    }
    final target = (now.fileIndex + delta).clamp(0, now.fileCount - 1);
    final prevGood = WebDavPlayback._lastGood;
    final ok = await seekTo(target);
    LogUtils.log('WEBDAV', 'skip: business=$target player=${player.currentIndex} seekOk=$ok completed=${player.processingState.name}');
    if (token != WebDavPlayback._manualSwitchSeq) return false;
    if (!ok) {
      // seek/重载都没能落到目标集：不能就地 play 旧集后说切集成功。
      WebDavPlayback._lastGood = prevGood;
      _onManualSwitchFailed(token);
      return false;
    }
    // 目标集已切过去：先对齐恢复基准，验收失败时恢复链才会重载目标集而不是旧集。
    WebDavPlayback._lastGood = (index: target, position: 0.0);
    return _verifyManualSwitch(
      target,
      token,
      firesAtStart: firesAtStart,
      pauseAtStart: pauseAtStart,
      identity: identity,
    );
  }

  /// 跳到某一集并按统一验收流程确认真的出声（队列面板、详情页、目录页、
  /// 书签跳转共用）。返回是否真的切过去并开始播放。
  static Future<bool> switchToIndex(int index, {double position = 0, bool userInitiated = true}) async {
    if (userInitiated) WebDavPlayback.noteUserPlay();
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final token = ++WebDavPlayback._manualSwitchSeq;
    WebDavPlayback._wantPlaying = true;
    final identity = WebDavPlayback.nowPlaying()?.identity;
    final prevGood = WebDavPlayback._lastGood;
    final ok = await seekTo(index, position: position);
    if (token != WebDavPlayback._manualSwitchSeq) return false;
    if (!ok) {
      WebDavPlayback._lastGood = prevGood;
      WebDavPlayback._clearSwitchTarget();
      _onManualSwitchFailed(token);
      return false;
    }
    // 目标集已跳过去：恢复基准先对齐到目标（验收失败时恢复链才回目标集）。
    WebDavPlayback._lastGood = (index: index, position: position < 0 ? 0.0 : position);
    // 验收窗口里的旧集残余 tick 不得把基准拉回旧集。
    WebDavPlayback._armSwitchTarget(index);
    // 用户刚把位置跳到某一集/某一秒：不能再拿暂停前的时刻做「暂停超过阈值回退」
    // （同一集重听/书签跳转时暂停条目 id 相同，会被当成普通暂停恢复）。
    ResumeRewindTracker.shared.reset();
    return _verifyManualSwitch(
      index,
      token,
      firesAtStart: firesAtStart,
      pauseAtStart: pauseAtStart,
      identity: identity,
    );
  }

  /// 手动切集期间是否已被更新的切集、用户暂停、睡眠定时、系统中断或换书接管。
  static bool _manualSwitchAborted(
    int token,
    int firesAtStart,
    DateTime? pauseAtStart, {
    BookIdentity? identity,
  }) =>
      token != WebDavPlayback._manualSwitchSeq ||
      AudioRouteGuard.isInterrupted ||
      WebDavSleepTimer.fires != firesAtStart ||
      AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
      (identity != null && !WebDavPlayback.isPlaying(identity));

  /// 手动切集的统一出声验收：目标集 + 进度推进才算真正切成功。
  /// 未通过时走错误恢复，绝不把「界面已切、实际无声」当成功返回。
  static Future<bool> _verifyManualSwitch(
    int? expectedIndex,
    int token, {
    required int firesAtStart,
    required DateTime? pauseAtStart,
    BookIdentity? identity,
  }) async {
    // 验收自身的 pause+play 是内部动作：给 trackState 的「暂停」分支留豁免，
    // 否则那一次 pause 的 ready 事件会把 _wantPlaying 抹成 false（并记 _pausedAt），
    // 后续验收失败走 _recoverNow 时 wasPlaying=false → 重载出来停在暂停态，
    // 就是「切了集却不出声」。用户主动暂停走 noteUserPause() 会清掉 _wantPlaying，
    // 并在这里被 shouldAbort 中止，不冲突。
    // _advancePauseAt 再兜一层：验收结束后迟到的 ready 事件也不该被当成用户暂停。
    WebDavPlayback._advancePauseAt = DateTime.now();
    WebDavPlayback._verifyingManualSwitch++;
    final bool audible;
    try {
      audible = await PlayerUtils.ensureAudibleAfterSkip(
        expectedIndex: expectedIndex,
        verify: true,
        // 手动切集不按 _wantPlaying 中止：内部 pause 的延迟状态事件可能在
        // 验收窗口里短暂把它抹成 false；用户主动暂停/定时/中断仍由下面守卫让位。
        shouldAbort: () => _manualSwitchAborted(
          token,
          firesAtStart,
          pauseAtStart,
          identity: identity,
        ),
      );
    } finally {
      // 计数收尾：每个进入的验收各自减一；被顶掉的旧验收或提前失败的新切集
      // 都不会把豁免永久留下，也不会把并发新验收的豁免提前清掉。
      if (WebDavPlayback._verifyingManualSwitch > 0) WebDavPlayback._verifyingManualSwitch--;
    }
    if (token != WebDavPlayback._manualSwitchSeq) return false;
    // 用户/系统让位（中断、睡眠定时收尾、用户自己按了暂停、换了书）不是切集失败：
    // 目标集已经切过去，只是播放被主动停下，不能弹错、拉起恢复或重新起播。
    if (_manualSwitchAborted(token, firesAtStart, pauseAtStart, identity: identity)) return true;
    if (!audible) _onManualSwitchFailed(token);
    return audible;
  }

  /// 手动切集明确失败：给出可感知错误并交给既有错误恢复链，不静默假装成功。
  static void _onManualSwitchFailed(int token) {
    if (token != WebDavPlayback._manualSwitchSeq) return;
    if (!WebDavPlayback.isCurrentSource || AudioRouteGuard.isInterrupted) return;
    WebDavPlayback._clearSwitchTarget();
    eventBus.fire(PlayErrorEvent('webdav.err_playback_source'.tr()));
    // 上一轮网络错误恢复可能已把重试预算用光（_recoveries >= 长度 → 一进来
    // 就 _giveUp：暂停 + 提示，不再试）。手动切集是用户刚发的新意图，不该被
    // 旧预算判死刑：重置后让恢复链真正重载目标集。
    WebDavPlayback._recoveries = 0;
    WebDavPlayback._lastErrorIndex = null;
    if (!WebDavPlayback._loading && !WebDavPlayback._advancingAfterCompleted) unawaited(WebDavPlayback._recoverNow());
  }

  /// 手动「下一集」：统一处理 completed 的残留播放态、装载后才缓存好的下一集，
  /// 以及 partial 队列末尾还能从磁盘补进来的集。返回是否真的切过去了。
  static Future<bool> next({bool userInitiated = true}) async {
    // 自动跳片尾等非用户动作不记作用户播放意图。
    if (userInitiated) WebDavPlayback.noteUserPlay();
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final token = ++WebDavPlayback._manualSwitchSeq;
    final now = WebDavPlayback.nowPlaying();
    if (now == null) {
      if (!player.hasNext) return false;
      if (player.processingState == ProcessingState.completed) {
        await WebDavPlayback._pauseWithDeadline();
        if (token != WebDavPlayback._manualSwitchSeq) return false;
        if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
      }
      await PlayerUtils.next();
      if (token != WebDavPlayback._manualSwitchSeq) return false;
      if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
      // playing 可能是残留 true：pause+play 才发得到平台，并统一验收出声。
      return _verifyManualSwitch(
        player.currentIndex,
        token,
        firesAtStart: firesAtStart,
        pauseAtStart: pauseAtStart,
      );
    }
    final identity = now.identity;
    final target = now.fileIndex + 1;
    if (target < WebDavPlayback._files.length) {
      final prevGood = WebDavPlayback._lastGood;
      final prevWant = WebDavPlayback._wantPlaying;
      // 锁屏/后台下目标集已在当前队列里就不要重建队列（同自动连播口径）：
      // stop()+setAudioSources() 在 iOS 后台容易被系统挂起；离线时队列里的
      // 远端流源不可用，仍需从缓存重建。
      final canDirectInQueue = player.sequence.length > target;
      final allowReloadLocal =
          !AppLifecycle.backgrounded || !canDirectInQueue || WebDavNetwork.isOffline;
      if (allowReloadLocal && await WebDavPlayback._shouldReloadForLocal(target)) {
        if (token != WebDavPlayback._manualSwitchSeq) return false;
        // 等本地缓存判断期间用户按了暂停/定时收尾：不能再按 autoPlay=true 重载起播。
        if (_manualSwitchAborted(token, firesAtStart, pauseAtStart, identity: identity)) return true;
        WebDavPlayback._wantPlaying = true;
        WebDavPlayback._lastGood = (index: target, position: 0.0);
        WebDavPlayback._armSwitchTarget(target);
        final reloaded = await _reload(autoPlay: true, startIndex: target);
        if (token != WebDavPlayback._manualSwitchSeq) return false;
        if (_manualSwitchAborted(token, firesAtStart, pauseAtStart, identity: identity)) return true;
        if (reloaded) {
          return _verifyManualSwitch(
            target,
            token,
            firesAtStart: firesAtStart,
            pauseAtStart: pauseAtStart,
            identity: identity,
          );
        }
        // 重载失败期间用户可能已经换了书：不能拿旧书的下标继续动新队列。
        if (!WebDavPlayback.isPlaying(identity)) return false;
        if (player.sequence.isEmpty) {
          WebDavPlayback._lastGood = prevGood;
          WebDavPlayback._wantPlaying = prevWant;
          WebDavPlayback._clearSwitchTarget();
          _onManualSwitchFailed(token);
          return false;
        }
        WebDavPlayback._lastGood = prevGood;
        WebDavPlayback._clearSwitchTarget();
      }
      // completed 时 just_audio 的 playing 仍是 true：只 pause 一次清播放态。
      if (player.processingState == ProcessingState.completed && player.playing) {
        await WebDavPlayback._pauseWithDeadline();
        if (token != WebDavPlayback._manualSwitchSeq) return false;
        if (!WebDavPlayback.isPlaying(identity)) return false;
        if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
      }
      final ok = await PlayerUtils.seekWithResult(Duration.zero, index: target);
      if (token != WebDavPlayback._manualSwitchSeq) return false;
      if (!WebDavPlayback.isPlaying(identity)) return false;
      if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
      if (!ok) {
        // ❗seek 失败（实际队列没有目标下标 / 原生层拒绝）时绝不能就地
        // play 旧集再 return true：那正是「标题已切到下一集、却没声/仍播
        // 上一集」的假成功。用目标集重建完整队列，优先本地缓存、否则
        // WebDAV 流；重建也失败就明确报错并交回恢复链。
        LogUtils.logw('WEBDAV', 'manual next seek failed at $target, rebuild full queue');
        WebDavPlayback._lastGood = prevGood;
        WebDavPlayback._clearSwitchTarget();
        final reloaded = await _reload(autoPlay: true, startIndex: target);
        if (token != WebDavPlayback._manualSwitchSeq) return false;
        if (!WebDavPlayback.isPlaying(identity)) return false;
        if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
        if (reloaded) {
          WebDavPlayback._wantPlaying = true;
          WebDavPlayback._lastGood = (index: target, position: 0.0);
          WebDavPlayback._armSwitchTarget(target);
          return _verifyManualSwitch(
            target,
            token,
            firesAtStart: firesAtStart,
            pauseAtStart: pauseAtStart,
            identity: identity,
          );
        }
        WebDavPlayback._lastGood = prevGood;
        WebDavPlayback._wantPlaying = prevWant;
        WebDavPlayback._clearSwitchTarget();
        _onManualSwitchFailed(token);
        return false;
      }
      WebDavPlayback._wantPlaying = true;
      WebDavPlayback._lastGood = (index: target, position: 0.0);
      // 验收失败时 _onManualSwitchFailed 已把恢复基准指向目标集：这里不能再
      // 把 _lastGood 回滚成上一集，否则异步恢复链会重载回旧集。
      // 验收窗口里的旧集残余 tick 也不得把基准拉回旧集。
      WebDavPlayback._armSwitchTarget(target);
      return _verifyManualSwitch(
        target,
        token,
        firesAtStart: firesAtStart,
        pauseAtStart: pauseAtStart,
        identity: identity,
      );
    }
    // 部分队列播到末尾：磁盘上还有后续缓存就补进队列继续。
    if (_manualSwitchAborted(token, firesAtStart, pauseAtStart)) return true;
    return WebDavPlayback._extendPartialFromCache(advanceAfterCompleted: true);
  }

  /// 跳到某一集的某个位置。出错后的队列 seek 不起作用，这种情况改成重新载入。
  /// 返回是否真的跳成功：睡眠恢复等调用方只有在 seek 成功后才能认为恢复成功。
  static Future<bool> seekTo(int index, {double position = 0}) async {
    WebDavSleepTimer.noteInteraction();
    final target = Duration(milliseconds: (position * 1000).round());
    final directSeek = WebDavPlayback.isCurrentSource && !WebDavPlayback._loading && player.processingState != ProcessingState.idle;
    if (directSeek) {
      // 目标是装载后才缓存好的集：先按最新缓存快照重载成文件源，
      // 免得用户点了「有缓存」的一集却去请求必然失败的网络流。
      // 但锁屏/后台且目标已在当前队列里时不要 stop()+setAudioSources() 重建
      // （iOS 后台停播等重载容易被系统挂起，表现为锁屏切集没反应/没声）；
      // 离线时必须重建，否则队列里的远端流源必然失败。
      final canDirectInQueue = index >= 0 && index < player.sequence.length;
      final allowReload = !AppLifecycle.backgrounded || !canDirectInQueue || WebDavNetwork.isOffline;
      if (allowReload && await WebDavPlayback._shouldReloadForLocal(index)) {
        ResumeRewindTracker.shared.reset();
        return _reload(autoPlay: WebDavPlayback._wantPlaying || player.playing, startIndex: index, seekSeconds: position);
      }
      return PlayerUtils.seekWithResult(target, index: index);
    }
    ResumeRewindTracker.shared.reset();
    final result = await _reload(autoPlay: WebDavPlayback._wantPlaying || player.playing, startIndex: index, seekSeconds: position);
    return result;
  }

  /// 上一次睡眠定时停在了哪儿；不是这本书、或者用户已经手动接着听过，返回 null。
  ///
  /// 必须同时比较书库与书路径：两台服务器同路径的书不能共用一条睡眠记录。
  static WebDavSleepStop? sleepStopOf(BookIdentity identity) {
    final stop = WebDavStore.loadSleepStop();
    return stop != null && stop.identity.matches(identity, currentScopeKey: WebDavStore.currentScopeKey) ? stop : null;
  }

  /// 回到睡眠定时开始的地方重听。
  ///
  /// 身份、失败语义（D13）：只恢复当前配置这本书自己的记录；网络清单/载入
  /// 期间用户切了书（generation 变化）就作废；任何一步失败都返回 false 并
  /// **保留停止记录**，成功真正起播后才清除。
  static Future<bool> restartFromSleepStop() async {
    // 用户明确点「回到定时开始的地方」：记录播放意图，解除睡眠定时的停下标记。
    WebDavPlayback.noteUserPlay();
    final stop = WebDavStore.loadSleepStop();
    final config = WebDavStore.loadConfig();
    if (stop == null || config == null) return false;
    final scopeKey = WebDavApi(config).scopeKey;
    final target = BookIdentity(scopeKey: scopeKey, bookPath: stop.bookPath);
    // 睡眠记录属于别的书库（或旧数据无法兼容当前书库）：不能拿当前配置的队列恢复。
    if (!stop.identity.matches(target, currentScopeKey: scopeKey)) return false;
    final position = stop.startPosition < 0 ? 0.0 : stop.startPosition;
    ResumeRewindTracker.shared.reset(); // 明确要求回到那一处，不要再自动回退几秒
    final generation = WebDavPlayback._generation;
    final now = WebDavPlayback.nowPlaying();
    if (now != null && now.identity.matches(target, currentScopeKey: scopeKey) && WebDavPlayback._files.isNotEmpty) {
      final index = WebDavPlayback._files.indexWhere((file) => file.relPathUnder(stop.bookPath) == stop.startFilePath);
      if (index >= 0) {
        final seeked = await seekTo(index, position: position);
        if (!seeked) return false;
        // seekTo 在队列失效（idle）时会内部重载并递增 generation——那是恢复
        // 自己做的，不是用户切书；真正要防的是「等它的时候已经换了别的书」，
        // 用身份判断，不能把内部重载误判成失败。
        if (!WebDavPlayback.isPlaying(target)) return false;
        // 收尾走 pause+play: completed(睡停在整本末尾)时 startPlayback 被短路。
        await PlayerUtils.ensureAudibleAfterSkip();
        if (!WebDavPlayback.isPlaying(target)) return false;
        WebDavStore.clearSleepStop();
        return true;
      }
    }
    var files = <WebDavEntry>[];
    var partial = true;
    try {
      final playlist = await WebDavPlayback.listBookPlaylist(config, stop.bookPath).timeout(WebDavPlayback._listTimeout);
      files = WebDavPlayback.applyEpisodeSort(stop.bookPath, playlist.files, scopeKey: scopeKey, groups: playlist.groups);
      // 章节太多/目录太深时服务器清单不完整：不能当成整本书续播。
      partial = !playlist.complete;
    } catch (e) {
      files = await WebDavCacheManager.loadCachedEntries(stop.bookPath, scopeKey: scopeKey);
      partial = true;
    }
    // 请求期间用户已经选了别的书：旧恢复作废，停止记录保留。
    if (generation != WebDavPlayback._generation) return false;
    final index = files.indexWhere((file) => file.relPathUnder(stop.bookPath) == stop.startFilePath);
    if (index < 0) return false;
    final result = await play(
      config: config,
      bookPath: stop.bookPath,
      bookName: stop.bookName,
      audioFiles: files,
      startIndex: index,
      seekSeconds: position,
      partialList: partial,
    );
    if (result != WebDavPlayResult.ok) return false;
    // play 期间又被别的书顶掉：不把新书的起播当成恢复成功，也不清旧记录。
    if (!WebDavPlayback.isPlaying(target)) return false;
    WebDavStore.clearSleepStop();
    return true;
  }

  /// 把这本书的收听进度清零（详情页「重置进度」入口）。
  ///
  /// 正在播这本书时不能只删存储：播放器仍停在原位置，进度流几秒内就会把
  /// 刚删掉的进度写回来。所以先把播放器拉回第 1 集 0 秒、复位节流/回退/
  /// 跳片头片尾状态，再排队清除并立刻落一份零进度，后续进度流从零接着记。
  /// 书没在播时仅清存储。
  ///
  /// 身份用 [BookIdentity]：两台服务器同路径的书，重置 B 不能影响正在播的 A。
  static Future<void> resetProgress(String bookPath, {String? scopeKey}) async {
    final currentScope = WebDavStore.currentScopeKey;
    final targetScope = scopeKey ?? currentScope;
    final target = BookIdentity(scopeKey: targetScope, bookPath: bookPath);
    final now = WebDavPlayback.nowPlaying();
    if (now != null && now.identity.matches(target, currentScopeKey: currentScope)) {
      ResumeRewindTracker.shared.reset();
      WebDavPlayback._lastSavedAt = null;
      WebDavPlayback._lastSavedKey = null;
      WebDavPlayback._dirty = false;
      // 复位后不再压制落盘：下一个进度节拍（第 1 集 0 秒）可以立刻写盘。
      WebDavPlayback._holdPersistUntil = null;
      WebDavPlayback._skipIntroDone = null;
      WebDavPlayback._skipOutroDone = null;
      WebDavPlayback._outroSkipGate.reset();
      WebDavPlayback._outroArmKey = null;
      WebDavPlayback._outroArmMinPos = Duration.zero;
      // 出错恢复的快照同步归零，免得重置后一两秒内出错又跳回原位置。
      WebDavPlayback._lastGood = (index: 0, position: 0);
      final stop = WebDavStore.loadSleepStop();
      if (stop != null && stop.identity.matches(target, currentScopeKey: currentScope)) {
        WebDavStore.clearSleepStop();
      }
      try {
        // 听完整本后停在 completed：playing 是残留的 true，只 seek 会出现
        // 「显示在播其实无声」。先 pause 把播放态清零（重置后不自动开播）。
        if (player.processingState == ProcessingState.completed) {
          await PlayerUtils.pause();
        }
        await PlayerUtils.seek(Duration.zero, index: 0);
      } catch (e) {
        LogUtils.loge('WEBDAV', 'reset progress seek failed: $e');
      }
      // 先排队清除（等链上既有写盘完成后删除），紧接着落零进度：
      // 界面马上显示「第 1 集 0 秒」，而不是等下一个进度节拍。
      WebDavStore.clearProgress(bookPath, scopeKey: targetScope);
      final first = WebDavPlayback._files.isNotEmpty ? WebDavPlayback._files[0] : null;
      WebDavStore.saveProgress(WebDavProgress(
        bookPath: bookPath,
        fileIndex: 0,
        fileName: first?.name ?? '',
        filePath: first?.relPathUnder(bookPath) ?? '',
        positionInFile: 0,
        fileDuration: 0,
        fileCount: WebDavPlayback._files.length,
        partialList: WebDavPlayback._partial,
        updatedAt: DateTime.now().toIso8601String(),
      ), scopeKey: targetScope);
      return;
    }
    WebDavStore.clearProgress(bookPath, scopeKey: targetScope);
  }

  /// 载入请求排队执行：并发加载会互相覆盖队列，之后的 seek / play 就错位了。
  ///
  /// 走 [PlayerQueueCoordinator.runWrite]（全局写锁，**与百度网盘共用**）：
  /// 两个源改的是同一个全局 AudioPlayer，各锁各的挡不住跨源顶队列。
  static Future<T> _exclusive<T>(Future<T> Function() task) =>
      PlayerQueueCoordinator.runWrite('webdav', task);
}
