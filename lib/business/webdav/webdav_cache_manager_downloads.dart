part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheDownloads {
  _WebDavCacheDownloads._();

  static void notePlaying(String bookPath, String? scopeKey) {
    WebDavCacheManager._playingKey = scopeKey == null || bookPath.isEmpty
        ? null
        : '$scopeKey|$bookPath';
  }

  /// 把整本书加进下载队列。
  ///
  /// [manual] 为 true 是用户在界面上点的，不受「自动缓存」和「仅 Wi-Fi」限制；
  /// [priority] 为 true 时插到队首（正在播放的书用）。
  /// [priorityStartIndex] 之后的文件先下，听完当前这集时下一集大概率已经就绪。
  ///
  /// [playbackRecovery] 是直连播放失败后的兜底：只下当前这一集（调用方传
  /// `files: [entry]` + `limit: 1` + `authoritativeList: false`），受「仅 Wi-Fi /
  /// 低电量」约束，但不受「自动缓存」总开关影响——用户正等着这一集出声。
  static void downloadBook({
    required WebDavConfig config,
    required String bookPath,
    required String bookName,
    required List<WebDavEntry> files,
    bool manual = false,
    int priorityStartIndex = 0,
    bool priority = false,
    int? autoAhead,
    int? limit,
    Set<String>? manualSelection,
    Set<String>? refreshPaths,
    Map<String, int>? knownCached,
    bool authoritativeList = true,
    bool playbackRecovery = false,
  }) {
    if (files.isEmpty) return;
    if (!manual && !WebDavPrefs.autoCache) return;
    _ensureListening();
    // 手动缓存/文件夹视图缓存要整份；自动缓存只预取当前集之后的几集。
    final ahead = manual ? null : autoAhead;
    final selection = manual && manualSelection != null
        ? Set<String>.of(manualSelection)
        : null;
    if (selection != null && selection.isEmpty) return;

    // 书库身份（服务器/根路径/账号）跟着任务走：同路径的书在两台服务器上
    // 是两个任务、两份缓存，互不合并、互不覆盖。
    final scopeKey = WebDavApi(config).scopeKey;
    final jobKey = '$scopeKey|$bookPath';
    // 合并后文件顺序可能变得以更全的清单为准：优先级起点按相对路径重新定位，
    // 不能沿用旧下标（那会把「当前集」指到另一集）。
    final requestedPriorityPath =
        priorityStartIndex >= 0 && priorityStartIndex < files.length
        ? files[priorityStartIndex].relPathUnder(bookPath)
        : null;
    int remapPriority(List<WebDavEntry> merged) {
      if (requestedPriorityPath != null) {
        final index = merged.indexWhere(
          (entry) => entry.relPathUnder(bookPath) == requestedPriorityPath,
        );
        if (index >= 0) return index;
      }
      return WebDavCacheManager._clampIndex(priorityStartIndex, merged.length);
    }

    final queuedIndex = WebDavCacheManager._queue.indexWhere(
      (job) => job.key == jobKey,
    );
    if (queuedIndex >= 0) {
      // 还在排队：合并成一份更全的清单，别再排一个重复的。
      final queued = WebDavCacheManager._queue[queuedIndex];
      final wasManual = queued.manual;
      final oldStartPath =
          (wasManual &&
              queued.priorityStartIndex >= 0 &&
              queued.priorityStartIndex < queued.files.length)
          ? queued.files[queued.priorityStartIndex].relPathUnder(bookPath)
          : null;
      _mergeInto(queued, files, incomingAuthoritative: authoritativeList);
      queued.refreshPaths.addAll(refreshPaths ?? const <String>{});
      queued.manual = wasManual || (manual && !playbackRecovery);
      queued.authoritative = queued.authoritative || authoritativeList;
      queued.config = config;
      if (bookName.isNotEmpty) queued.bookName = bookName;
      if (playbackRecovery) {
        // 直连兜底只求「尽快把这一集落到本地」：不动机手任务的起点和范围，
        // 只把这一集插到下一轮下载队首；自动窗口/手动范围都保持原样。
        queued.urgentRelPath = requestedPriorityPath;
      } else {
        // 自动预取每一集都会来合并一次：不能把用户手动选的「从当前集往后 N 集」
        // 起点一路推着走，否则最早那几集永远轮不到。只有手动任务本身收到新的
        // 手动请求、或者自动任务收到新起点时才更新。
        if (manual) {
          queued.autoAhead = null;
          // 旧范围起点按路径重映射到合并后的清单坐标：新清单插了集时，
          // 旧下标会落到别的集上。
          var oldStart = 0;
          if (wasManual) {
            final idx = oldStartPath == null
                ? -1
                : queued.files.indexWhere(
                    (e) => e.relPathUnder(bookPath) == oldStartPath,
                  );
            oldStart = idx >= 0
                ? idx
                : WebDavCacheManager._clampIndex(
                    queued.priorityStartIndex,
                    queued.files.length,
                  );
          }
          final scope = _mergeManualScope(
            wasManual: wasManual,
            oldSelection: queued.manualSelection,
            oldLimit: queued.manualLimit,
            oldStart: oldStart,
            files: queued.files,
            bookPath: bookPath,
            newSelection: selection,
            newStart: remapPriority(queued.files),
            newLimit: limit,
          );
          queued.manualSelection = scope.selection;
          queued.manualLimit = scope.limit;
          queued.priorityStartIndex = scope.start;
          queued.pendingAutoStart = null;
          queued.pendingAutoAhead = null;
        } else if (!wasManual) {
          queued.priorityStartIndex = remapPriority(queued.files);
        }
        if (manual) {
          // 手动请求已在上方处理完范围合并。
        } else if (queued.autoAhead != null && ahead != null) {
          queued.autoAhead = ahead;
        } else if (ahead != null && wasManual) {
          // 自动预取撞上手动范围：先记下最新起点，手动任务跑完再单独补排。
          queued.pendingAutoStart = remapPriority(queued.files);
          queued.pendingAutoAhead = ahead;
        }
      }
      if (priority && queuedIndex > 0) {
        WebDavCacheManager._queue.insert(
          0,
          WebDavCacheManager._queue.removeAt(queuedIndex),
        );
      }
      return;
    }
    final active = WebDavCacheManager._active;
    if (active != null && active.key == jobKey && !active.isCancelled) {
      // 正在传：把新清单并进去；当前这轮用的是启动时的快照，结束后再补一轮。
      final wasManual = active.manual;
      final oldStartPath =
          (wasManual &&
              active.priorityStartIndex >= 0 &&
              active.priorityStartIndex < active.files.length)
          ? active.files[active.priorityStartIndex].relPathUnder(bookPath)
          : null;
      final beforeFiles = active.files;
      final beforeLength = active.files.length;
      final beforeStart = active.priorityStartIndex;
      final beforeAhead = active.autoAhead;
      final beforeLimit = active.manualLimit;
      final beforeSelection = active.manualSelection == null
          ? null
          : Set<String>.of(active.manualSelection!);
      final beforeRefresh = active.refreshPaths.length;
      final beforePaths = {
        for (final entry in active.files) entry.relPathUnder(active.bookPath),
      };
      _mergeInto(active, files, incomingAuthoritative: authoritativeList);
      active.refreshPaths.addAll(refreshPaths ?? const <String>{});
      active.manual = wasManual || (manual && !playbackRecovery);
      active.authoritative = active.authoritative || authoritativeList;
      active.config = config;
      if (bookName.isNotEmpty) active.bookName = bookName;
      if (playbackRecovery) {
        // 只插队这一集：不动起点/范围，避免把用户的手动范围整体往后挪。
        active.urgentRelPath = requestedPriorityPath;
        // 本轮循环已经走完的话（当前集是最后一集时 order 为空，循环一次都不进），
        // 循环里没人再消费这个请求：不补一轮就会被 _finish 直接丢掉，
        // 播放侧干等 120 秒后放弃。循环还在跑时它自己会在下一个文件前插队。
        if (active.urgentLoopDone) active.needsAnotherPass = true;
      } else {
        if (manual) {
          active.autoAhead = null;
          var oldStart = 0;
          if (wasManual) {
            final idx = oldStartPath == null
                ? -1
                : active.files.indexWhere(
                    (e) => e.relPathUnder(bookPath) == oldStartPath,
                  );
            oldStart = idx >= 0
                ? idx
                : WebDavCacheManager._clampIndex(
                    active.priorityStartIndex,
                    active.files.length,
                  );
          }
          final scope = _mergeManualScope(
            wasManual: wasManual,
            oldSelection: active.manualSelection,
            oldLimit: active.manualLimit,
            oldStart: oldStart,
            files: active.files,
            bookPath: bookPath,
            newSelection: selection,
            newStart: remapPriority(active.files),
            newLimit: limit,
          );
          active.manualSelection = scope.selection;
          active.manualLimit = scope.limit;
          active.priorityStartIndex = scope.start;
          active.pendingAutoStart = null;
          active.pendingAutoAhead = null;
        } else if (!wasManual) {
          active.priorityStartIndex = remapPriority(active.files);
        }
        if (manual) {
          // 手动请求已在上方处理完范围合并。
        } else if (active.autoAhead != null && ahead != null) {
          active.autoAhead = ahead;
        } else if (ahead != null && wasManual) {
          active.pendingAutoStart = remapPriority(active.files);
          active.pendingAutoAhead = ahead;
        }
      }
      final afterPaths = {
        for (final entry in active.files) entry.relPathUnder(active.bookPath),
      };
      if (active.files.length != beforeLength ||
          !_samePathSet(beforePaths, afterPaths) ||
          !_sameVersions(beforeFiles, active.files, active.bookPath) ||
          active.priorityStartIndex != beforeStart ||
          active.autoAhead != beforeAhead ||
          active.manualLimit != beforeLimit ||
          !_sameSelection(beforeSelection, active.manualSelection) ||
          active.refreshPaths.length != beforeRefresh) {
        active.needsAnotherPass = true;
      }
      return;
    }

    final job =
        _DownloadJob(
            config: config,
            scopeKey: scopeKey,
            bookPath: bookPath,
            bookName: bookName,
            files: files,
            manual: manual,
            priorityStartIndex: priorityStartIndex,
            authoritative: authoritativeList,
            playbackRecovery: playbackRecovery,
          )
          ..autoAhead = ahead
          ..manualLimit = manual && selection == null ? limit : null
          ..manualSelection = selection;
    job.refreshPaths.addAll(refreshPaths ?? const <String>{});
    if (priority) {
      WebDavCacheManager._queue.insert(0, job);
    } else {
      WebDavCacheManager._queue.add(job);
    }
    WebDavCacheManager._progress[jobKey] = [
      WebDavCacheManager._progress[jobKey]?[0] ?? 0,
      files.length,
    ];
    // 自动预取只是后台补几集，没必要为进度条再扫一遍盘；手动缓存才先数一遍。
    if (ahead == null || knownCached != null) {
      unawaited(_primeProgress(job, knownCached: knownCached));
    }
    unawaited(_pump());
  }

  /// 合并两个手动缓存范围（取区间并集，而不是只取较大的 limit）：
  /// - [oldLimit] == -1 表示之前是自动任务（没有手动范围），直接用新范围；
  /// - 任一范围为 null（到最后一集）则并集也到最后一集；
  /// - 否则取 [min(旧起点, 新起点), max(旧终点, 新终点)]，避免用户再次输入
  ///   「从新位置往后 N 集」时把旧起点之前尚未下完的集漏掉，也避免按较大
  ///   limit 从新起点多下出用户没要求的尾巴。
  /// 合并两次手动缓存请求的范围，返回合并后的手动范围。
  ///
  /// 手动范围有两种表达：逐集选择（[newSelection]，任意路径集合）与连续范围
  /// （起点 + 集数）。二者必须能互相换算再取并集——否则会静默丢范围：
  /// 「旧范围 + 新逐集选择」曾把新选择丢掉、又把范围置空，任务退化成整本，
  /// 用户只想缓存勾选的几集却把整本书都下了；「旧逐集选择 + 新范围」则会
  /// 把先前勾选的集丢掉。
  ///
  /// 并集语义：后来的请求只能**增加**范围，不能悄悄缩小或放大——用户先前
  /// 明确要求的整本缓存，不能因为后来勾选了几集就被放弃。
  static ({int start, Set<String>? selection, int? limit}) _mergeManualScope({
    required bool wasManual,
    required Set<String>? oldSelection,
    required int? oldLimit,
    required int oldStart,
    required List<WebDavEntry> files,
    required String bookPath,
    required Set<String>? newSelection,
    required int newStart,
    required int? newLimit,
  }) {
    // 新请求是逐集选择。
    if (newSelection != null) {
      // 旧任务是整本：并集仍是整本。
      if (wasManual && oldSelection == null && oldLimit == null) {
        return (start: newStart, selection: null, limit: null);
      }
      final paths = <String>{...newSelection};
      if (wasManual) {
        if (oldSelection != null) {
          paths.addAll(oldSelection);
        } else if (oldLimit != null) {
          paths.addAll(_rangePaths(files, oldStart, oldLimit, bookPath));
        }
      }
      return (start: newStart, selection: paths, limit: null);
    }
    // 新请求是连续范围或整本；旧任务是逐集选择：范围与选集取并集。
    if (wasManual && oldSelection != null) {
      // 新请求是整本：并集是整本。
      if (newLimit == null) {
        return (start: newStart, selection: null, limit: null);
      }
      final paths = <String>{...oldSelection};
      paths.addAll(_rangePaths(files, newStart, newLimit, bookPath));
      return (start: newStart, selection: paths, limit: null);
    }
    // 两边都是范围（或没有旧任务）：取区间并集。
    final merged = _mergeManualRange(
      wasManual ? oldStart : 0,
      wasManual ? oldLimit : -1,
      newStart,
      newLimit,
    );
    return (start: merged.start, selection: null, limit: merged.limit);
  }

  /// 连续范围（起点 + 集数）换算成相对路径集合：范围与逐集选择互相换算用。
  /// [limit] 为 null 表示「从起点到最后一集」。
  static Set<String> _rangePaths(
    List<WebDavEntry> files,
    int start,
    int? limit,
    String bookPath,
  ) {
    final begin = WebDavCacheManager._clampIndex(start, files.length);
    final end = limit == null || limit <= 0
        ? files.length
        : math.min(begin + limit, files.length);
    return <String>{
      for (var i = begin; i < end; i++) files[i].relPathUnder(bookPath),
    };
  }

  static ({int start, int? limit}) _mergeManualRange(
    int oldStart,
    int? oldLimit,
    int newStart,
    int? newLimit,
  ) {
    if (oldLimit != null && oldLimit < 0) {
      return (start: newStart, limit: newLimit);
    }
    final start = oldStart < newStart ? oldStart : newStart;
    int? end;
    if (oldLimit == null || newLimit == null) {
      end = null;
    } else {
      final oldEnd = oldStart + oldLimit;
      final newEnd = newStart + newLimit;
      end = oldEnd > newEnd ? oldEnd : newEnd;
    }
    return (start: start, limit: end == null ? null : end - start);
  }

  static bool _samePathSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.every(b.contains);

  static bool _sameSelection(Set<String>? a, Set<String>? b) {
    if (a == null || b == null) return a == b;
    return _samePathSet(a, b);
  }

  /// 同一路径的文件版本（长度 + 强验证器）是否都没变。
  ///
  /// 合并清单时只比路径集合会漏掉「服务器原地换了内容」：路径没多没少，
  /// 但同一集的 ETag/大小已经变了，正在跑的这轮还在用旧快照。至少要让任务
  /// 结束后再补一轮，按新版本重下过期的文件。
  static bool _sameVersions(
    List<WebDavEntry> before,
    List<WebDavEntry> after,
    String bookPath,
  ) {
    final old = <String, WebDavEntry>{
      for (final entry in before) entry.relPathUnder(bookPath): entry,
    };
    for (final entry in after) {
      final prev = old[entry.relPathUnder(bookPath)];
      if (prev == null) return false;
      if (prev.contentLength != entry.contentLength) return false;
      if (WebDavCacheManager._strongEtag(prev.etag) !=
          WebDavCacheManager._strongEtag(entry.etag)) {
        return false;
      }
      if (prev.lastModified.trim() != entry.lastModified.trim()) return false;
    }
    return true;
  }

  static void _mergeInto(
    _DownloadJob job,
    List<WebDavEntry> files, {
    bool incomingAuthoritative = false,
  }) {
    // 权威清单（完整目录）比任何旧子集都可信：服务器删集/换集后不能继续
    // 把旧路径当成「这本书应该有的文件」，否则 expected 永远凑不齐、进度
    // 也永远到不了 100%。权威清单直接替换路径集合；非权威清单才按
    // 「更全的为主」做并集。
    final incomingWins =
        incomingAuthoritative || files.length >= job.files.length;
    final base = incomingWins ? files : job.files;
    final extra = incomingWins ? job.files : files;
    final keepExtra = !incomingAuthoritative;
    final known = {for (final entry in base) entry.relPathUnder(job.bookPath)};
    job.files = List<WebDavEntry>.unmodifiable([
      ...base,
      if (keepExtra)
        for (final entry in extra)
          if (!known.contains(entry.relPathUnder(job.bookPath))) entry,
    ]);
    WebDavCacheManager._progress[job.key] = [
      WebDavCacheManager._progress[job.key]?[0] ?? 0,
      job.files.length,
    ];
    // 合并时不再重扫整本书：自动预取每切一集都会合并一次，手动任务
    // （autoAhead == null）以前会因此每集递归扫一遍缓存目录。任务真正开跑时
    // _run 会用 reconcile 结果把进度校正到准确值。
  }

  /// 排队中的任务先把「已经缓存了几个」数出来，进度条一上来就是对的。
  ///
  /// [knownCached] 由播放侧刚扫过的目录结果传进来时不再重复扫盘：一次播放
  /// 里 cachedFilesIn + prime + reconcile 三次全量递归太浪费。
  static Future<void> _primeProgress(
    _DownloadJob job, {
    Map<String, int>? knownCached,
  }) async {
    try {
      var cached = knownCached;
      var recorded = <String, dynamic>{};
      final dir = await WebDavCacheManager.existingBookDir(
        job.bookPath,
        scopeKey: job.scopeKey,
      );
      if (dir != null) {
        recorded = WebDavCacheManager._filesOf(
          await WebDavCacheManager._readManifest(dir),
        );
        cached ??= (await WebDavCacheManager._scan(dir)).files;
      }
      if (cached == null) return;
      var done = 0;
      for (final entry in job.files) {
        final relPath = entry.relPathUnder(job.bookPath);
        if (!cached.containsKey(relPath)) continue;
        final meta = recorded[relPath];
        // 进度 done 只统计能证明同版本的 valid；unknown（同大小/无验证器）不算。
        if (meta is Map &&
            WebDavCacheManager._sameAsListed(
                  Map<String, dynamic>.from(meta),
                  entry,
                ) ==
                CacheFileVersionState.valid) {
          done++;
        }
      }
      final current = job.files;
      if (identical(WebDavCacheManager._active, job) ||
          WebDavCacheManager._queue.contains(job)) {
        WebDavCacheManager._progress[job.key] = [done, current.length];
        // 播放恢复是后台兜底，不该在详情页/书架上闪一条「缓存中 1/1」。
        if (!job.playbackRecovery) {
          _fire(
            WebDavCacheEvent(
              bookPath: job.bookPath,
              done: done,
              total: current.length,
              finished: false,
              scopeKey: job.scopeKey,
            ),
          );
        }
      }
    } catch (_) {}
  }

  /// 取消下载：排队中的直接移除，正在传的在下一段数据到达前停下（残片留着续传）。
  /// 给了 [scopeKey] 只取消这本书库的；没给则同路径的任务（任何书库）都取消。
  static void cancelDownload(String bookPath, {String? scopeKey}) {
    _dropQueued(bookPath, scopeKey: scopeKey);
    final active = WebDavCacheManager._active;
    final activeMatches =
        active != null &&
        active.bookPath == bookPath &&
        (scopeKey == null || active.scopeKey == scopeKey);
    if (activeMatches) {
      active.abort(_AbortReason.cancelled);
    } else if (!WebDavCacheManager._queue.any(
      (job) =>
          job.bookPath == bookPath &&
          (scopeKey == null || job.scopeKey == scopeKey),
    )) {
      _removeProgressFor(bookPath, scopeKey: scopeKey);
    }
  }

  static void cancelAllDownloads() {
    for (final job in List<_DownloadJob>.of(WebDavCacheManager._queue)) {
      _dropQueued(job.bookPath, scopeKey: job.scopeKey);
    }
    WebDavCacheManager._active?.abort(_AbortReason.cancelled);
    if (WebDavCacheManager._active == null) {
      WebDavCacheManager._progress.clear();
    }
  }

  static void _dropQueued(String bookPath, {String? scopeKey}) {
    final doomed = WebDavCacheManager._queue
        .where(
          (job) =>
              job.bookPath == bookPath &&
              (scopeKey == null || job.scopeKey == scopeKey),
        )
        .toList();
    for (final job in doomed) {
      WebDavCacheManager._queue.remove(job);
      if (!WebDavCacheManager._queue.any((other) => other.key == job.key)) {
        WebDavCacheManager._progress.remove(job.key);
      }
      _fire(
        WebDavCacheEvent(
          bookPath: bookPath,
          done: 0,
          total: job.files.length,
          finished: true,
          scopeKey: job.scopeKey,
        ),
      );
    }
  }

  /// 清掉这本书的进度记录。_progress 按 `scope|bookPath` 复合键记：给了 scope
  /// 只清那一个；没给把所有书库下同路径的都清掉。
  static void _removeProgressFor(String bookPath, {String? scopeKey}) {
    if (scopeKey != null) {
      WebDavCacheManager._progress.remove('$scopeKey|$bookPath');
      return;
    }
    WebDavCacheManager._progress.removeWhere(
      (key, _) => key.endsWith('|$bookPath'),
    );
  }

  /// 网络变了、开关改了之后叫一声，让等着的任务再看一眼能不能接着传。
  static void kick() {
    // 关掉自动缓存、打开「仅 Wi-Fi」：正在跑的自动任务也要立刻停（保留残片），
    // 不能让它把整本书传完才生效。
    final active = WebDavCacheManager._active;
    if (active != null && _policyBound(active) && !_isRunnable(active)) {
      active.abort(_AbortReason.interrupted);
    }
    unawaited(_pump());
  }

  static void _ensureListening() {
    if (WebDavCacheManager._listeningNetwork) return;
    WebDavCacheManager._listeningNetwork = true;
    // 把下载队列登记为全局后台任务：队列里有任务在跑时，其它后台任务（体检、
    // 扫描、备份）自动让路；它们结束时调度器回调 kick 重新唤醒被让路的队列。
    BackgroundTaskScheduler.instance.registerActivity(
      BackgroundTaskKind.autoCache,
      probe: () => WebDavCacheManager._active != null,
      onResume: kick,
    );
    WebDavNetwork.status.addListener(_onNetworkChanged);
    // 服务器从不可达恢复为可达：和「网络回来」同等对待，清掉退避立刻重试。
    WebDavNetwork.reachabilityRevision.addListener(_onReachabilityChanged);
    // 监听综合的「是否让路」变化（含智能节能：电量 ≤15%、过热、设置开关），
    // 不只是系统低电量开关，否则这些状态命中时正在跑的自动下载不会立即中止。
    WebDavEnergySaver.powerRevision.addListener(_onEnergyChanged);
  }

  /// 可达性恢复（服务器重新能访问，但 connectivity 没变）：唤醒等待中的任务。
  static void _onReachabilityChanged() {
    if (!WebDavNetwork.serverReachable.value) return;
    for (final job in WebDavCacheManager._queue) {
      if (job.storageDeferred) continue;
      job.notBefore = null;
    }
    unawaited(_pump());
  }

  static void _onEnergyChanged() {
    final active = WebDavCacheManager._active;
    if (active != null && _policyBound(active) && !_isRunnable(active)) {
      LogUtils.log('WEBDAV', 'low power: pause auto cache ${active.bookPath}');
      WebDavEnergySaver.noteAutoPaused();
      // 只中断自动缓存/播放兜底；.part 保留，解除低电量后按退避/续传恢复。
      active.abort(_AbortReason.interrupted);
    }
    unawaited(_pump());
  }

  static void _onNetworkChanged() {
    if (!WebDavNetwork.isOffline) {
      // 网络回来了是个明确的信号：等着的任务不用再等退避时间，马上可以试。
      for (final job in WebDavCacheManager._queue) {
        // 磁盘不足的挂起与网络无关：别把它也叫醒（白烧一次挂起额度）。
        if (job.storageDeferred) continue;
        job.notBefore = null;
      }
    }
    unawaited(_pump());
  }

  /// 这个任务是否受「自动缓存」策略约束（网络/低电量/过热）。手动缓存不受
  /// 影响；播放兜底虽然 manual=true，但它是 App 自动排的，同样受约束。
  static bool _policyBound(_DownloadJob job) =>
      job.playbackRecovery || !job.manual;

  /// 现在这个任务允许传吗。离线时一律等；自动缓存另受「仅 Wi-Fi」约束。
  static bool _isRunnable(_DownloadJob job) {
    if (WebDavNetwork.isOffline) return false;
    // 自动类任务统一走全局后台调度策略（节能让路 + 「仅 Wi-Fi」自动下载网络）。
    if (job.playbackRecovery) {
      // 播放兜底是 App 自己排的，不是用户手动缓存：受「仅 Wi-Fi / 低电量」约束。
      return BackgroundTaskScheduler.policyAllows(BackgroundTaskKind.autoCache);
    }
    // 用户手动缓存的范围（哪怕被兜底插了一集）仍按手动策略：不受网络限制。
    if (job.manual) return true;
    if (job.urgentRelPath != null) {
      // 兜底并进了自动任务：只在用户开着的网络策略下跑。
      return BackgroundTaskScheduler.policyAllows(BackgroundTaskKind.autoCache);
    }
    return WebDavPrefs.autoCache &&
        BackgroundTaskScheduler.policyAllows(BackgroundTaskKind.autoCache);
  }

  /// 把缓存总量压到「设置 → 缓存上限」以内（0 = 不限）。
  ///
  /// 淘汰顺序按最后收听时间（没有进度记录的算最旧），跳过正在播放、正在下载的
  /// 书和旧版无书库身份的目录。返回是否真的删过东西。
  ///
  /// 全量扫描缓存目录是纯 I/O：任务结束后的自动检查 5 分钟内最多一次；
  /// 用户刚改上限时传 [force] 立即执行。
  static Future<bool> enforceCacheLimit({bool force = false}) =>
      _enforceCacheLimit(force: force);

  static Future<bool> _enforceCacheLimit({
    String? keepPath,
    String? keepScope,
    bool force = false,
  }) async {
    final limitMb = WebDavPrefs.cacheLimitMb;
    if (limitMb <= 0) return false;
    // 并发调用（换书 + 启动 + 下载收尾）互斥：两个扫描同时跑会重复删同一本
    // 书、重复计费 total，甚至把对方正在删的目录当候选。
    if (WebDavCacheManager._enforcingLimit) return false;
    final now = DateTime.now();
    if (!force &&
        now.difference(WebDavCacheManager._lastLimitCheck) <
            const Duration(minutes: 5)) {
      return false;
    }
    WebDavCacheManager._enforcingLimit = true;
    final limit = limitMb * 1024 * 1024;
    var removed = false;
    var completed = false;
    try {
      // 旧版平铺目录没有 scope，不会进淘汰候选；先按当前书库迁移一次，
      // 否则升级用户可能永远压不到上限以下。
      final currentScope = WebDavStore.currentScopeKey;
      if (currentScope.isNotEmpty) {
        await WebDavCacheManager._ensureScopeMigrated(currentScope);
      }
      final books = await WebDavCacheManager.listCachedBooks();
      var total = 0;
      for (final book in books) {
        total += book.totalBytes + book.partialBytes;
      }
      if (total <= limit) {
        // 未超限的这轮扫描也是完整跑完的：同样占住 5 分钟节流窗口。不记时间的
        // 话每个任务收尾/每集转正都会全量扫一遍缓存目录（纯 I/O，UI isolate）。
        WebDavCacheManager._lastLimitCheck = DateTime.now();
        return false;
      }
      final playing = WebDavCacheManager._playingKey;
      DateTime lastUsed(WebDavCachedBook book, String scope) {
        final progress = WebDavStore.loadProgress(
          book.bookPath,
          scopeKey: scope,
        );
        return DateTime.tryParse(progress?.updatedAt ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0);
      }

      final candidates = <({WebDavCachedBook book, String scope})>[];
      for (final book in books) {
        final scope = book.scopeKey;
        if (scope == null || book.bookPath.isEmpty) continue;
        if ('$scope|${book.bookPath}' == playing) continue;
        if (keepPath != null &&
            book.bookPath == keepPath &&
            scope == keepScope) {
          continue;
        }
        if (WebDavCacheManager.isDownloading(book.bookPath, scopeKey: scope)) {
          continue;
        }
        candidates.add((book: book, scope: scope));
      }
      // 先把每本书的「最后收听时间」算好再排序：比较器里现算的话，loadProgress
      // 的偏好读取 + JSON 解码会被调用 O(n log n) 次，而且全在 UI isolate 上。
      final lastUsedAt = <({WebDavCachedBook book, String scope}), DateTime>{
        for (final c in candidates) c: lastUsed(c.book, c.scope),
      };
      candidates.sort((a, b) => lastUsedAt[a]!.compareTo(lastUsedAt[b]!));
      for (final item in candidates) {
        if (total <= limit) break;
        if (await WebDavCacheManager.deleteCachedBook(item.book)) {
          total -= item.book.totalBytes + item.book.partialBytes;
          removed = true;
        }
      }
      completed = true;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'enforce cache limit failed: $e');
    } finally {
      WebDavCacheManager._enforcingLimit = false;
      // 完整跑完才占用 5 分钟节流窗口：中途抛错不能把重试窗口一起吞掉。
      if (completed) WebDavCacheManager._lastLimitCheck = DateTime.now();
    }
    return removed;
  }

  static _DownloadJob? _takeRunnable() {
    final now = DateTime.now();
    for (var i = 0; i < WebDavCacheManager._queue.length; i++) {
      final job = WebDavCacheManager._queue[i];
      if (!job.manual && !WebDavPrefs.autoCache) {
        // 用户把自动缓存关了：排着队的自动任务不再传。
        WebDavCacheManager._queue.removeAt(i);
        _finish(job);
        i--;
        continue;
      }
      final notBefore = job.notBefore;
      if (notBefore != null && notBefore.isAfter(now)) continue;
      if (!_isRunnable(job)) continue;
      return WebDavCacheManager._queue.removeAt(i);
    }
    return null;
  }

  static Future<void> _pump() async {
    if (WebDavCacheManager._pumping) return;
    WebDavCacheManager._pumping = true;
    WebDavCacheManager._wakeTimer?.cancel();
    WebDavCacheManager._wakeTimer = null;
    try {
      while (true) {
        // 别的后台任务（体检 / 扫描 / 备份）正在跑：下载队列先让路，等调度器
        // 在对方结束后回调 kick 再接着传，避免几路批量活同时压网络和磁盘。
        if (BackgroundTaskScheduler.instance.isOtherActive(
          BackgroundTaskKind.autoCache,
        )) {
          break;
        }
        final job = _takeRunnable();
        if (job == null) break;
        WebDavCacheManager._active = job;
        // 重试的任务对象会被复用：先换一个新的「已停」信号，删除流程等的才是这一轮。
        job.beginRun();
        _RunOutcome outcome;
        try {
          try {
            outcome = await WebDavCacheManager._run(job);
          } catch (e) {
            // _run 自己的 try 没罩住的异常（挂监听/收尾）不能逃出 pump：
            // 否则任务既没 finish 也没出队，事件永远不落地。
            LogUtils.loge('WEBDAV', 'run job failed for ${job.bookPath}: $e');
            job.failedFiles++;
            outcome = _RunOutcome.done;
          }
        } finally {
          WebDavCacheManager._active = null;
          if (!job.settled.isCompleted) job.settled.complete();
        }
        if (outcome == _RunOutcome.interrupted && _scheduleRetry(job)) {
          // 放回队首：等网络回来、或者退避时间到了，从残片接着传。
          // 重试会重新读 job.files/priorityStartIndex，不需要再补一轮。
          job.needsAnotherPass = false;
          WebDavCacheManager._queue.insert(0, job);
          continue;
        }
        if (outcome == _RunOutcome.done && job.needsAnotherPass) {
          // 这一轮运行期间并进来了新文件/新起点：再补一轮。
          job.needsAnotherPass = false;
          WebDavCacheManager._queue.insert(0, job);
          continue;
        }
        _finish(job);
        if (outcome == _RunOutcome.done) {
          unawaited(
            _enforceCacheLimit(keepPath: job.bookPath, keepScope: job.scopeKey),
          );
          _queuePendingAuto(job);
        }
      }
    } finally {
      WebDavCacheManager._pumping = false;
      _scheduleWake();
      // 队列空出来了：通知调度器，被下载让路的其它后台任务可以开始。
      BackgroundTaskScheduler.instance.notifyActivityChanged();
    }
  }

  /// 手动任务跑完后，把它期间被吞掉的自动预取补排一队。
  ///
  /// 自动预取每切一集都会来请求一次；手动范围/恢复任务在跑时只能记在
  /// [pendingAutoStart] 上。不补排的话，播放越过手动范围后就再没人下
  /// 「接下来几集」了。
  static void _queuePendingAuto(_DownloadJob job) {
    final start = job.pendingAutoStart;
    final ahead = job.pendingAutoAhead;
    job.pendingAutoStart = null;
    job.pendingAutoAhead = null;
    if (start == null || ahead == null) return;
    if (!WebDavPrefs.autoCache) return;
    downloadBook(
      config: job.config,
      bookPath: job.bookPath,
      bookName: job.bookName,
      files: job.files,
      priorityStartIndex: start,
      priority: true,
      autoAhead: ahead,
    );
  }

  static bool _scheduleRetry(_DownloadJob job) {
    // 磁盘不足的挂起不走「打断」预算：空间不像网络那样几十秒就回来，烧光
    // 4 次预算后任务会以 finished(0 失败) 的假象收场，界面误以为下完了。
    // 单独记账并退避到最长的 60 秒再看一眼；一直没空间（约 20 分钟）才收场。
    if (job.storageDeferred) {
      job.storageDeferrals++;
      if (job.storageDeferrals > 20) return false;
      job.abortReason = null;
      job.notBefore = DateTime.now().add(WebDavCacheManager.retryDelays.last);
      return true;
    }
    job.interruptions++;
    if (job.interruptions > WebDavCacheManager.retryDelays.length) return false;
    job.abortReason = null;
    job.notBefore = DateTime.now().add(
      WebDavCacheManager.retryDelays[job.interruptions - 1],
    );
    return true;
  }

  /// 队伍里还有等着（等网络、等退避）的任务时，定个闹钟到时候再看一眼。
  static void _scheduleWake() {
    WebDavCacheManager._wakeTimer?.cancel();
    WebDavCacheManager._wakeTimer = null;
    if (WebDavCacheManager._queue.isEmpty) return;
    // 低电量/智能节能让路期间，队列里可能只剩「等节能结束」的自动任务。
    // 低电量有系统推送，但电量/热状态是决策点轮询的：隔一分钟自己再看一眼，
    // 不然电量回升/温度降下来以后没人叫醒队列。播放兜底任务也是受节能约束的。
    if (WebDavCacheManager._queue.any(
      (job) =>
          WebDavEnergySaver.blocking && (job.playbackRecovery || !job.manual),
    )) {
      WebDavCacheManager._wakeTimer = Timer(const Duration(seconds: 60), () {
        WebDavCacheManager._wakeTimer = null;
        unawaited(_pump());
      });
      return;
    }
    // 别的后台任务（体检 / 扫描 / 备份）正在跑：队列已让路。别用 Duration.zero
    // 空转（会每个事件循环 tick 醒一次），等对方结束时调度器回调 kick；这里只留
    // 一个低频兜底，防止回调遗漏。
    if (BackgroundTaskScheduler.instance.isOtherActive(
      BackgroundTaskKind.autoCache,
    )) {
      if (WebDavCacheManager._queue.any(_isRunnable)) {
        WebDavCacheManager._wakeTimer = Timer(const Duration(seconds: 5), () {
          WebDavCacheManager._wakeTimer = null;
          unawaited(_pump());
        });
      }
      return;
    }
    final now = DateTime.now();
    Duration? next;
    for (final job in WebDavCacheManager._queue) {
      final notBefore = job.notBefore;
      if (notBefore == null) continue;
      final remaining = notBefore.isAfter(now)
          ? notBefore.difference(now)
          : Duration.zero;
      if (next == null || remaining < next) next = remaining;
    }
    if (next == null) {
      // 没有退避计时：任务要么现在就能跑（_pump 会立刻处理），要么在等网络/
      // 低电量/用户设置变化——这些都有监听器主动 kick。不再保留 30 秒空转轮询。
      if (WebDavCacheManager._queue.any(_isRunnable)) {
        WebDavCacheManager._wakeTimer = Timer(Duration.zero, () {
          WebDavCacheManager._wakeTimer = null;
          unawaited(_pump());
        });
      }
      return;
    }
    WebDavCacheManager._wakeTimer = Timer(next, () {
      WebDavCacheManager._wakeTimer = null;
      unawaited(_pump());
    });
  }

  static void _finish(_DownloadJob job) {
    // 先读再删：进度要随结束事件一起发出去。
    final done = WebDavCacheManager._progress[job.key]?[0] ?? 0;
    // 同一本书还有别的任务在排队时，进度条留给那一个用。
    if (!WebDavCacheManager._queue.any((other) => other.key == job.key)) {
      WebDavCacheManager._progress.remove(job.key);
    }
    _fire(
      WebDavCacheEvent(
        bookPath: job.bookPath,
        done: done,
        total: job.files.length,
        finished: true,
        failed: job.failedFiles,
        scopeKey: job.scopeKey,
      ),
    );
  }

  static void _fire(WebDavCacheEvent event) {
    try {
      WebDavCacheManager._eventBus?.fire(event);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'fire cache event failed: $e');
    }
  }
}
