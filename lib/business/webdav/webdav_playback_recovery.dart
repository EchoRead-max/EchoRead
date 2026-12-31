part of 'webdav_playback.dart';

/// 由 webdav_playback.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavPlaybackRecovery {
  _WebDavPlaybackRecovery._();


  // ------------------------------------------------------------ 出错恢复

  /// 播放器报错了。处理得了的返回 true，界面不用再提示。
  ///
  /// * 断网：等网络回来自动从上次位置续播，这期间不反复报错。
  /// * 偶发出错：隔几秒重新载入，从上次位置接着播。
  /// * 试了几次都不行：停下并提示一次。
  static bool handleError(PlayerException error) {
    if (!WebDavPlayback.isCurrentSource) return false;
    // 正在载入新队列：这时报的错由载入流程自己收尾。
    if (WebDavPlayback._loading) return true;
    LogUtils.loge('WEBDAV', 'playback error code=${error.code} index=${error.index}: ${error.message}');
    WebDavPlayback._pendingErrorIndex = error.index;
    unawaited(_recoverNow());
    return true;
  }

  static Future<void> _recoverNow() async {
    if (WebDavPlayback._recovering) return;
    // 睡眠定时已经把播放停下：错误恢复不能借机把播放重新拉起来。
    if (WebDavSleepTimer.stoppedByTimer) return;
    // 播放器已被别的源占据：WebDAV 的错误/恢复链不得重建队列顶掉它。
    if (WebDavPlayback._playerTakenByOtherSource) return;
    final config = WebDavPlayback._config;
    if (WebDavPlayback._loading || config == null || WebDavPlayback._files.isEmpty) return;
    WebDavPlayback._recovering = true;
    try {
      var generation = WebDavPlayback._generation;
      final wasPlaying = WebDavPlayback._wantPlaying || player.playing;
      // 任何播放错误都先试缓存：NAS 关机 / 路由没外网时系统仍显示有网，
      // WebDavNetwork 不会报 offline；有缓存就切本地，别等三轮退避后直接停。
      if (!WebDavPlayback._partial && WebDavPlayback._queueHasRemote) {
        final preDowngradeError = WebDavStreamAudioSource.lastErrorType;
        final switched = await _downgradeToCache(autoPlay: wasPlaying);
        // 先看 switched：降级成功时它内部走 play() 自己会把代际 +1，
        // 先比代际会把成功分支当「用户换了书」直接 return，后面的收尾全是死代码。
        if (switched) {
          WebDavPlayback._recoveredAt = DateTime.now();
          WebDavPlayback._resumeWhenOnline = false;
          WebDavPlayback._resumeDeadline = null;
          WebDavPlayback._resumeAfterNetworkGiveUp = false;
          WebDavPlayback._resumeAfterNetworkDeadline = null;
          WebDavPlayback._resumeRetryTimer?.cancel();
          WebDavPlayback._resumeRetryTimer = null;
          WebDavPlayback._resumeRetryTries = 0;
          // 在线时缓存只是临时兜底：尽快换回完整播放列表，不能停在
          // 旧的部分缓存上（会出现「只剩 6 集、下一集播不了」）。
          WebDavPlayback._holdPartialUpgrade = preDowngradeError == WebDavSourceExceptionType.authFailed ||
              preDowngradeError == WebDavSourceExceptionType.notFound;
          if (!WebDavNetwork.isOffline && !WebDavPlayback._holdPartialUpgrade) {
            WebDavPlayback._partialUpgradeTries = 0;
            _schedulePartialUpgrade();
          }
          return;
        }
        if (generation != WebDavPlayback._generation) return;
      }
      // 源错误先分类再决定等不等网络：只有网络类错误值得退避重试。
      // 认证失败/文件不存在重试同一份流不会变好，直接给出具体原因。
      final sourceError = WebDavStreamAudioSource.lastErrorType;
      final sourceErrorKey = WebDavStreamAudioSource.lastErrorKey;
      WebDavStreamAudioSource.lastErrorType = null;
      WebDavStreamAudioSource.lastErrorKey = null;
      if (sourceError != null) {
        // 错误归属校验：静态错误可能来自另一集（预加载/连播窗口），不是当前
        // 出错集的就不采信，避免把别集的错误错安到这集头上。
        final errIdx = WebDavPlayback._pendingErrorIndex;
        final errHref = (errIdx != null && errIdx >= 0 && errIdx < WebDavPlayback._files.length)
            ? WebDavPlayback._files[errIdx].hrefPath
            : null;
        final attributed = sourceErrorKey == null || errHref == null || sourceErrorKey == errHref;
        if (attributed) {
          if (sourceError == WebDavSourceExceptionType.seekUnsupported) {
            WebDavPlayback._pendingErrorIndex = null;
            _clearResumeIntent();
            await _giveUp('webdav.err_seek_unsupported');
            return;
          }
          if (sourceError == WebDavSourceExceptionType.authFailed) {
            // 账号/权限问题：再等网络也不会恢复，停下并提示去设置里改账号。
            WebDavPlayback._pendingErrorIndex = null;
            _clearResumeIntent();
            await _giveUp('webdav.err_source_auth');
            return;
          }
          if (sourceError == WebDavSourceExceptionType.notFound) {
            // 这一集在服务器上没了：直接跳过去，别让整本书卡在缺失的一集上。
            WebDavPlayback._pendingErrorIndex = null;
            final from = errIdx ?? WebDavPlayback._lastGood?.index ?? WebDavPlayback._currentQueueIndex();
            final next = from >= 0 ? from + 1 : -1;
            if (next >= 0 && next < WebDavPlayback._files.length) {
              eventBus.fire(PlayErrorEvent('webdav.err_source_missing'.tr()));
              final generationBeforeReload = WebDavPlayback._generation;
              final ok = await WebDavPlayback._reload(
                autoPlay: WebDavPlayback._wantPlaying || player.playing,
                startIndex: next,
                seekSeconds: 0,
              );
              if (ok) {
                WebDavPlayback._recoveredAt = DateTime.now();
                _clearResumeIntent();
                return;
              }
              if (WebDavPlayback._generation != generationBeforeReload + 1) return;
            }
            _clearResumeIntent();
            await _giveUp('webdav.err_source_missing');
            return;
          }
        }
      }
      while (true) {
        if (WebDavNetwork.isOffline) {
          // 缓存已经在上面试过了：没网时只暂停等网络，不跳到别的集。
          final firstTime = !WebDavPlayback._resumeWhenOnline;
          WebDavPlayback._resumeWhenOnline = true;
          if (firstTime || WebDavPlayback._resumeWaitStartedAt == null) {
            WebDavPlayback._resumeWaitStartedAt = DateTime.now();
          }
          WebDavPlayback._resumeDeadline = DateTime.now().add(WebDavPlayback._resumeWaitLimit);
          WebDavPlayback._resumeAfterNetworkGiveUp = false;
          WebDavPlayback._resumeAfterNetworkDeadline = null;
          WebDavPlayback._resumeRetryTimer?.cancel();
          WebDavPlayback._resumeRetryTimer = null;
          await _pauseQuietly();
          if (firstTime && WebDavPlayback._wantPlaying) eventBus.fire(PlayErrorEvent('webdav.msg_wait_network'.tr()));
          return;
        }
        if (WebDavPlayback._recoveries >= WebDavPlayback._recoverDelays.length) {
          // 系统一直显示有网、服务器却连不上：先停下来，但记住续播意图。
          // 电梯里下一集开头报错、出电梯后网络恢复但 connectivity 没变化时，
          // 靠定时探测把播放接回来。
          WebDavPlayback._resumeAfterNetworkGiveUp = true;
          WebDavPlayback._resumeAfterNetworkDeadline ??= DateTime.now().add(WebDavPlayback._resumeWaitLimit);
          await _giveUp();
          _scheduleResumeRetry();
          return;
        }
        await Future<void>.delayed(WebDavPlayback._recoverDelays[WebDavPlayback._recoveries]);
        WebDavPlayback._recoveries++;
        // 等的这会儿用户已经选了别的书：不打扰。
        if (generation != WebDavPlayback._generation || WebDavPlayback._loading) return;
        if (WebDavNetwork.isOffline) continue;
        var good = WebDavPlayback._lastGood;
        final errorIndex = WebDavPlayback._pendingErrorIndex;
        WebDavPlayback._pendingErrorIndex = null;
        // 同一集连续第二次出错 → 跳过它，别整本书卡死在这一集上。
        // 只统计「当前恢复目标」的错误：预加载/其它集报的错不能把播放跳走。
        if (errorIndex != null && (good == null ? errorIndex == 0 : errorIndex == good.index)) {
          if (WebDavPlayback._lastErrorIndex == errorIndex) {
            if (errorIndex + 1 < WebDavPlayback._files.length) {
              good = (index: errorIndex + 1, position: 0);
            }
            // 新目标重新给两次机会；没有下一集时保持原位，交给后续恢复/提示。
            WebDavPlayback._lastErrorIndex = null;
          } else {
            WebDavPlayback._lastErrorIndex = errorIndex;
          }
        } else if (errorIndex != null) {
          // 报错的不是当前恢复目标（例如平台预加载的另一集）：不因它跳集。
          WebDavPlayback._lastErrorIndex = null;
        }
        final generationBeforeReload = WebDavPlayback._generation;
        final ok = await WebDavPlayback._reload(
          autoPlay: WebDavPlayback._wantPlaying,
          startIndex: good?.index ?? 0,
          seekSeconds: good?.position ?? 0,
        );
        if (ok) {
          WebDavPlayback._recoveredAt = DateTime.now();
          WebDavPlayback._resumeAfterNetworkGiveUp = false;
          WebDavPlayback._resumeAfterNetworkDeadline = null;
          WebDavPlayback._resumeRetryTimer?.cancel();
          WebDavPlayback._resumeRetryTimer = null;
          WebDavPlayback._resumeRetryTries = 0;
          return;
        }
        // _reload 自己会 ++_generation。若还拿旧的 generation 做守卫，下一次
        // 循环开头必然 generation != _generation 直接 return——退避重试和
        // 「同一集第二次出错跳集」都会变成死代码。只有这次重载是我们发起的
        //（generation 只 +1）才继续重试；用户中途换书/换集（+2 以上）则放弃。
        if (WebDavPlayback._generation != generationBeforeReload + 1) return;
        generation = WebDavPlayback._generation;
        // 重新载入本身就失败了：隔一会儿接着试。
      }
    } catch (e) {
      // 恢复链路自己也会失败（磁盘/播放器异常）：记日志并吞掉，不能变成未捕获
      // 异步错误——否则调用方的 .then（补升级/重试）会整段跳过。
      LogUtils.loge('WEBDAV', 'recover failed: ${e.runtimeType}: $e');
    } finally {
      WebDavPlayback._recovering = false;
    }
  }

  static Future<void> _giveUp([String messageKey = 'webdav.msg_play_failed']) async {
    WebDavPlayback._lastGiveUpAt = DateTime.now();
    WebDavPlayback._wantPlaying = false;
    WebDavPlayback._resumeWhenOnline = false;
    await _pauseQuietly();
    eventBus.fire(PlayErrorEvent(messageKey.tr()));
  }

  /// 放弃「等网络恢复再续播」的意图和定时探测。
  ///
  /// 只给「重试也不会好」的终态用（定位不支持、账号失效、文件缺失）；
  /// 网络类失败要保留这个意图，靠 [_scheduleResumeRetry] 把播放接回来。
  static void _clearResumeIntent() {
    WebDavPlayback._resumeWhenOnline = false;
    WebDavPlayback._resumeDeadline = null;
    WebDavPlayback._resumeAfterNetworkGiveUp = false;
    WebDavPlayback._resumeAfterNetworkDeadline = null;
    WebDavPlayback._resumeRetryTimer?.cancel();
    WebDavPlayback._resumeRetryTimer = null;
    WebDavPlayback._resumeRetryTries = 0;
  }

  /// 退避用完但网络可能只是暂时不可达：每分钟探一次，恢复就接着播。
  /// 不依赖 connectivity 变化（Wi-Fi 一直连着、只是没外网时它不会报事件）。
  static void _scheduleResumeRetry() {
    if (WebDavPlayback._resumeRetryTimer != null) return;
    if (WebDavPlayback._resumeRetryTries >= 30) return;
    WebDavPlayback._resumeRetryTries++;
    WebDavPlayback._resumeRetryTimer = Timer(const Duration(seconds: 60), () {
      WebDavPlayback._resumeRetryTimer = null;
      if (!WebDavPlayback._resumeAfterNetworkGiveUp) return;
      final deadline = WebDavPlayback._resumeAfterNetworkDeadline;
      if (deadline == null || DateTime.now().isAfter(deadline)) {
        WebDavPlayback._resumeAfterNetworkGiveUp = false;
        return;
      }
      if (!WebDavPlayback.isCurrentSource) {
        WebDavPlayback._resumeAfterNetworkGiveUp = false;
        return;
      }
      if (WebDavPlayback._loading || WebDavPlayback._recovering || WebDavPlayback._files.isEmpty) {
        _scheduleResumeRetry();
        return;
      }
      // f986995 只给百度补了「放弃后用户暂停不让位」——WebDAV 侧同场景
      // （退避期暂停→重载失败→放弃）此前会强设 _wantPlaying=true 自动开播。
      if (_userPausedAfterGiveUp() || WebDavSleepTimer.stoppedByTimer) {
        WebDavPlayback._resumeAfterNetworkGiveUp = false;
        return;
      }
      WebDavPlayback._wantPlaying = true;
      unawaited(_recoverNow());
    });
  }

  /// 放弃等网之后用户主动按过暂停（且没再按播放）：探测/回网不得自动响。
  /// 基准用放弃时刻（_giveUp 里记录），与百度侧 _stoppedAt 同构。
  static bool _userPausedAfterGiveUp() => PlaybackPolicy.userPausedSince(
        pauseAt: AudioRouteGuard.lastUserPauseAt,
        playAt: AudioRouteGuard.lastUserPlayAt,
        eventAt: WebDavPlayback._lastGiveUpAt,
      );

  /// 带超时的 pause：completed 连播路径用。原生层卡住时 pause 可能永不
  /// 返回，_advancingAfterCompleted 会永远 true——整个会话的自动连播失效。
  static Future<void> _pauseWithDeadline() async {
    // 记录内部 pause 的时刻：它的 playing=false/ready 事件可能晚于
    // _advancingAfterCompleted 的生命周期，trackState 要能认出这不是用户暂停。
    WebDavPlayback._advancePauseAt = DateTime.now();
    try {
      await PlayerUtils.pause().timeout(const Duration(seconds: 5));
    } catch (e) {
      LogUtils.logw('WEBDAV', 'advance pause timeout/failure: $e');
    }
  }

  static Future<void> _pauseQuietly() async {
    try {
      await PlayerUtils.pause();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'pause failed: $e');
    }
  }

  static void _ensureWatchingNetwork() {
    if (WebDavPlayback._watchingNetwork) return;
    WebDavPlayback._watchingNetwork = true;
    WebDavNetwork.status.addListener(_onNetworkChanged);
  }

  static void _onNetworkChanged() {
    // 播放器已被别的源占据：断网/回网都不再自动换 WebDAV 队列。
    if (WebDavPlayback._playerTakenByOtherSource) return;
    if (WebDavNetwork.isOffline) {
      // 有缓存就切到本地缓存继续播；当前集没缓存则保持原状，交给错误恢复暂停/等网络。
      if (!WebDavPlayback._partial && WebDavPlayback._queueHasRemote) unawaited(_downgradeToCache());
      return;
    }
    // 电梯里断网正好赶上本集播完：自动连播那次切集会失败并停在 completed。
    // 网络一恢复就先补一次切集，别等用户手动点下一集。
    // 睡眠定时已收尾（倒计时/章末）时不补：用户/定时已经明确要停。
    if (player.processingState == ProcessingState.completed &&
        !WebDavPlayback._advancingAfterCompleted &&
        WebDavPlayback._files.isNotEmpty &&
        !WebDavSleepTimer.stoppedByTimer &&
        !WebDavSleepTimer.chapterEndArmed.value &&
        !WebDavPlayback._pausedAtCompleted) {
      unawaited(_advanceAfterCompleted());
    }
    if (WebDavPlayback._resumeAfterNetworkGiveUp) {
      final deadline = WebDavPlayback._resumeAfterNetworkDeadline;
      WebDavPlayback._resumeAfterNetworkGiveUp = false;
      WebDavPlayback._resumeAfterNetworkDeadline = null;
      WebDavPlayback._resumeRetryTimer?.cancel();
      WebDavPlayback._resumeRetryTimer = null;
      WebDavPlayback._resumeRetryTries = 0;
      if (deadline == null || DateTime.now().isAfter(deadline)) return;
      if (WebDavSleepTimer.stoppedByTimer) return;
      if (_userPausedAfterGiveUp()) {
        WebDavPlayback._resumeAfterNetworkGiveUp = false;
        return;
      }
      WebDavPlayback._wantPlaying = true;
      unawaited(_recoverNow().then((_) {
        final upgrade = _startPartialUpgrade();
        if (upgrade != null) unawaited(upgrade);
      }));
      return;
    }
    if (WebDavPlayback._resumeWhenOnline) {
      final deadline = WebDavPlayback._resumeDeadline;
      final waitStartedAt = WebDavPlayback._resumeWaitStartedAt;
      WebDavPlayback._resumeWhenOnline = false;
      WebDavPlayback._resumeWaitStartedAt = null;
      if (deadline == null || DateTime.now().isAfter(deadline)) return;
      // 睡眠定时已把播放停下：回网不能自动响。
      if (WebDavSleepTimer.stoppedByTimer) return;
      // 等网期间用户在锁屏/蓝牙上明确按过暂停（且之后没再按播放）：不回网自动响。
      if (PlaybackPolicy.userPausedSince(
        pauseAt: AudioRouteGuard.lastUserPauseAt,
        playAt: AudioRouteGuard.lastUserPlayAt,
        eventAt: waitStartedAt,
      )) {
        LogUtils.log('WEBDAV', 'network back but user paused during offline wait, skip auto resume');
        return;
      }
      // 先恢复播放；恢复完如果队列还是离线子集，再换成完整队列。
      // 只做前者会一直停在「已缓存的那几集」，联网后拿不回完整播放列表。
      unawaited(_recoverNow().then((_) {
        final upgrade = _startPartialUpgrade();
        if (upgrade != null) unawaited(upgrade);
      }));
      return;
    }
    // 离线时只装进了已缓存的那几集：联网了换成完整队列，位置不变。
    final upgrade = _startPartialUpgrade();
    if (upgrade != null) unawaited(upgrade);
  }

  /// 网络断开但本地有缓存：把队列换成「已缓存的那几集」，从上次位置继续。
  ///
  /// 只有当前这一集确实在缓存里才切；当前集没缓存就保持原状，交给正常的
  /// 离线暂停/等网络逻辑。切换后标记 partial，联网时再由 [_upgradePartial] 换回完整队列。
  /// 网络断开/服务器连不上但本地有缓存：把队列换成「当前清单里实际缓存的
  /// 那几集」，从上次位置继续。返回是否真的切换成功。
  ///
  /// 用「播放清单 + 磁盘实际文件」而不是 manifest expected：旧清单/部分清单
  /// 可能漏登记已经缓存好的这一集，不能因此把有缓存的播放误判成没缓存。
  static Future<bool> _downgradeToCache({bool? autoPlay}) async {
    final config = WebDavPlayback._config;
    // 播放器已被别的源占据：不能把旧 WebDAV 书的缓存子集装上去顶掉它。
    if (config == null || WebDavPlayback._playerTakenByOtherSource || WebDavPlayback._files.isEmpty || WebDavPlayback._loading) return false;
    // 降级过程有多个 await：期间用户暂停 / 睡眠定时收尾时，装完队列不能再起播。
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final firesAtStart = WebDavSleepTimer.fires;
    final extras = WebDavPlayback._currentExtras();
    // 队列被平台清空后 currentItem 可能拿不到 extras（iOS 出错即 removeAll）：
    // 和 _reload 一样退回载入时登记的书身份，不能因为拿不到就放弃降级。
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : WebDavPlayback._loadedBookPath;
    if (bookPath.isEmpty) return false;
    final generation = WebDavPlayback._generation;
    final good = WebDavPlayback._lastGood;
    var relPath = extras['webdavFilePath'] as String? ?? '';
    var position = player.position.inMilliseconds / 1000.0;
    if (good != null && good.index >= 0 && good.index < WebDavPlayback._files.length) {
      relPath = WebDavPlayback._files[good.index].relPathUnder(bookPath);
      position = good.position;
    }
    if (relPath.isEmpty) return false;
    final rel = relPath;
    final scopeKey = WebDavApi(config).scopeKey;
    final List<WebDavEntry> cachedList;
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return false;
      var onDisk = await WebDavCacheManager.cachedFilesIn(dir);
      final stale = await WebDavCacheManager.stalePathsFor(bookPath, WebDavPlayback._files, scopeKey: scopeKey);
      if (stale.isNotEmpty) {
        await WebDavCacheManager.discardCachedFiles(bookPath, stale, scopeKey: scopeKey);
        onDisk = {
          for (final item in onDisk.entries)
            if (!stale.contains(item.key)) item.key: item.value,
        };
      }
      cachedList = [
        for (final entry in WebDavPlayback._files)
          if (onDisk.containsKey(entry.relPathUnder(bookPath))) entry,
      ];
    } catch (e) {
      LogUtils.loge('WEBDAV', 'downgrade to cache failed: $e');
      return false;
    }
    if (generation != WebDavPlayback._generation || WebDavPlayback._loading || cachedList.isEmpty) return false;
    var index = cachedList.indexWhere((entry) => entry.relPathUnder(bookPath) == rel);
    var skippedUncached = false;
    if (index < 0) {
      // 当前集没有缓存：断网/服务器挂了它本来就播不下去，与其干等网络，
      // 不如从业务顺序里「当前集之后第一个有缓存的集」继续（cachedList 保持
      // _files 顺序，indexOf 就是业务下标）。跳集必须让用户知道，不能无声。
      final currentIdx = WebDavPlayback._currentQueueIndex();
      if (currentIdx < 0) return false;
      for (var i = 0; i < cachedList.length; i++) {
        if (WebDavPlayback._files.indexOf(cachedList[i]) >= currentIdx) {
          index = i;
          skippedUncached = true;
          break;
        }
      }
      if (index < 0) return false; // 当前集之后没有任何缓存：维持原状等网络
      position = 0;
      LogUtils.log('WEBDAV', 'offline skip uncached episode, resume at ${cachedList[index].name}');
      eventBus.fire(PlayErrorEvent('webdav.offline_skip_cached'.tr()));
    }
    if (WebDavPlayback._partial && WebDavPlayback._files.length == cachedList.length) return true;
    LogUtils.log('WEBDAV', 'switch to ${cachedList.length} cached files at ${cachedList[index].name}');
    await WebDavPlayback.flush();
    if (generation != WebDavPlayback._generation) return false;
    final stopped = AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
        WebDavSleepTimer.fires != firesAtStart ||
        WebDavSleepTimer.stoppedByTimer;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: bookPath,
      bookName: extraPath.isNotEmpty ? (extras['webdavBookName'] as String? ?? '') : WebDavPlayback._loadedBookName,
      audioFiles: cachedList,
      startIndex: index,
      seekSeconds: skippedUncached ? 0 : position,
      autoPlay: (autoPlay ?? WebDavPlayback._wantPlaying) && !stopped,
      partialList: true,
      // 这是错误/断网降级路径：缓存文件就是用户此刻唯一能听的内容，
      // 不能因为 connectivity 还显示在线就重新回到必然失败的网络流。
      preferLocalCache: true,
    );
    return result == WebDavPlayResult.ok;
  }

  /// 降级到部分缓存后，隔一会儿把完整播放列表换回来；只重试有限次数，
  /// 避免服务器长期不可达时一直探测。
  /// 凭据/服务器配置更新后调用：解除 401/403 降级时的升级挂起，
  /// 让用户不必重新选书也能把缓存子集换回完整队列。
  static void releasePartialUpgradeHold() {
    if (!WebDavPlayback._holdPartialUpgrade) return;
    WebDavPlayback._holdPartialUpgrade = false;
    WebDavPlayback._partialUpgradeTries = 0;
    if (WebDavPlayback._partial && !WebDavNetwork.isOffline) _schedulePartialUpgrade(delay: Duration.zero);
  }

  static void _schedulePartialUpgrade({Duration delay = const Duration(seconds: 3)}) {
    if (WebDavPlayback._partialUpgradeTries >= 3) return;
    WebDavPlayback._partialUpgradeTimer?.cancel();
    WebDavPlayback._partialUpgradeTimer = Timer(delay, () {
      WebDavPlayback._partialUpgradeTimer = null;
      final upgrade = _startPartialUpgrade();
      if (upgrade == null) return;
      WebDavPlayback._partialUpgradeTries++;
      unawaited(upgrade.catchError((Object _) {}).whenComplete(() {
        if (WebDavPlayback._partial && !WebDavPlayback._loading && !WebDavNetwork.isOffline) {
          _schedulePartialUpgrade(delay: const Duration(seconds: 60));
        }
      }));
    });
  }

  /// 网络恢复时把部分队列换成完整队列，但要避开两个会毁掉连播的时机：
  ///
  /// * 本集已经播完：用 [advanceAfterCompleted]，从完整清单的下一集起播；
  /// * 本集只剩最后十几秒：不能重载当前集，否则正好打断结尾、也不会进
  ///   completed 自动连播。等下一集起播后再由定时器升级。
  ///
  /// 返回 null 表示这次不升级（条件不满足或时机不佳）。
  static Future<void>? _startPartialUpgrade() {
    // 播放器已被别的源占据：不能拿旧 WebDAV 书的完整清单重建队列顶掉它。
    // （升级定时器、回网、凭据钩子都会走到这里，门加在这一处全覆盖。）
    if (WebDavPlayback._playerTakenByOtherSource) return null;
    if (WebDavPlayback._holdPartialUpgrade || !WebDavPlayback._partial || WebDavPlayback._loading || WebDavPlayback._files.isEmpty || WebDavNetwork.isOffline) {
      return null;
    }
    // completed 瞬间自动连播正在推进时不得并发升级：advance 先把队列切到
    // N+1，upgrade 随后按「当前集=N+1 播完」从 N+2 重载 → N+1 只响两三秒
    // 就被顶掉（跳一集）。与 completed→advance 的入口检查对称。
    if (WebDavPlayback._advancingAfterCompleted) {
      return null;
    }
    if (player.processingState == ProcessingState.completed) {
      return _upgradePartial(advanceAfterCompleted: true);
    }
    // 锁屏/后台正在播时不要主动 stop()+setAudioSources() 重建队列，
    // 避免 iOS 后台挂起或打断音频输出；等播完或回到前台再升级。
    if (AppLifecycle.backgrounded && player.playing) {
      return null;
    }
    final duration = player.duration;
    if (duration != null && duration > Duration.zero) {
      final remaining = duration - player.position;
      if (remaining <= const Duration(seconds: 15)) return null;
    }
    return _upgradePartial();
  }

  /// 队列里这一集的音源是不是本地文件（装载时写进 tag 的标记）。
  static bool _queueSourceIsLocal(int index) {
    final sequence = player.sequence;
    if (index < 0 || index >= sequence.length) return false;
    final tag = sequence[index].tag;
    return tag is MediaItem && tag.extras?['webdavIsLocal'] == true;
  }

  /// 这一集现在能不能用磁盘缓存播。
  ///
  /// 队列音源是装载时决定的：装载后才缓存好的下一集仍挂着网络流。切集/跳集
  /// 前用它判断要不要按当前缓存快照重新装载，别让「明明有缓存」的下一集
  /// 继续去撞已经不可用的网络。
  static Future<bool> _shouldReloadForLocal(int index) async {
    if (WebDavPlayback._loading) return false;
    final config = WebDavPlayback._config;
    if (config == null || index < 0 || index >= WebDavPlayback._files.length) return false;
    final extras = WebDavPlayback._currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : WebDavPlayback._loadedBookPath;
    if (bookPath.isEmpty) return false;
    // 队列已经换书但 extras 还是旧书：不要把旧书的下标套到新队列上。
    if (WebDavPlayback._loadedBookPath.isNotEmpty && bookPath != WebDavPlayback._loadedBookPath) return false;
    if (_queueSourceIsLocal(index)) return false;
    try {
      final local = await WebDavCacheManager.localCacheSnapshot(
        bookPath,
        WebDavPlayback._files,
        scopeKey: WebDavApi(config).scopeKey,
      );
      final state = local.states[WebDavPlayback._files[index].relPathUnder(bookPath)];
      if (state == CacheFileVersionState.valid) return true;
      // 离线时 unknown/invalid 也能播（_load 的 same 规则）。
      return WebDavNetwork.isOffline &&
          (state == CacheFileVersionState.unknown || state == CacheFileVersionState.invalid);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'check local source for $index failed: $e');
      return false;
    }
  }

  /// 部分队列播到末尾：把后来才缓存好的集从磁盘补进队列，不依赖服务器。
  ///
  /// 错误降级后 [_files] 只是一份冻结的缓存子集；预取/手动缓存之后继续落盘的
  /// 新集不在里面，播到子集末尾就会「明明有缓存却停住」。这里用磁盘实际文件
  /// 重组一份 partial 队列，从当前集的下一集起播。返回是否真的补进并起播。
  static Future<bool> _extendPartialFromCache({required bool advanceAfterCompleted}) async {
    // completed 可能连续发多个事件：补队列本身会重载播放器，不能重入。
    if (WebDavPlayback._extendingPartial) return false;
    WebDavPlayback._extendingPartial = true;
    try {
      return await _extendPartialFromCacheImpl(advanceAfterCompleted: advanceAfterCompleted);
    } finally {
      WebDavPlayback._extendingPartial = false;
    }
  }

  static Future<bool> _extendPartialFromCacheImpl({required bool advanceAfterCompleted}) async {
    if (!WebDavPlayback._partial || WebDavPlayback._loading) return false;
    final config = WebDavPlayback._config;
    if (config == null || WebDavPlayback._files.isEmpty) return false;
    // 补集过程有多个 await：期间用户暂停 / 睡眠定时收尾时，装完不能再起播。
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final firesAtStart = WebDavSleepTimer.fires;
    final extras = WebDavPlayback._currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : WebDavPlayback._loadedBookPath;
    if (bookPath.isEmpty || (WebDavPlayback._loadedBookPath.isNotEmpty && bookPath != WebDavPlayback._loadedBookPath)) return false;
    final generation = WebDavPlayback._generation;
    final scopeKey = WebDavApi(config).scopeKey;
    final Map<String, int> onDisk;
    final List<WebDavEntry> merged;
    try {
      final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scopeKey);
      if (dir == null) return false;
      onDisk = await WebDavCacheManager.cachedFilesIn(dir);
      if (onDisk.isEmpty) return false;
      // 已知集会查清单，服务器已原地换过的文件不能补进来；后来才缓存的新集
      // 没有当前服务器清单可比，按磁盘实际文件使用（离线队列同一规则）。
      final stale = await WebDavCacheManager.stalePathsFor(bookPath, WebDavPlayback._files, scopeKey: scopeKey);
      // 磁盘清单按名称自然序，套用全书统一排序口径（集号排序开关生效时
      // 与直连/在线完整队列保持一致），否则补集后下标会跳变。
      merged = WebDavPlayback.applyEpisodeSort(
        bookPath,
        [
          for (final relPath in book_files.orderRelPaths(onDisk.keys))
            if (!stale.contains(relPath)) WebDavEntry.under(bookPath, relPath, size: onDisk[relPath]),
        ],
        scopeKey: scopeKey,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'extend partial queue from cache failed: $e');
      return false;
    }
    if (generation != WebDavPlayback._generation || !WebDavPlayback._partial || WebDavPlayback._loading) return false;
    final known = {for (final entry in WebDavPlayback._files) entry.relPathUnder(bookPath)};
    var added = false;
    for (final entry in merged) {
      if (!known.contains(entry.relPathUnder(bookPath))) {
        added = true;
        break;
      }
    }
    if (!added) return false;
    final currentPath = _currentRelPath(bookPath, extras);
    if (currentPath.isEmpty) return false;
    final currentIndex = merged.indexWhere((entry) => entry.relPathUnder(bookPath) == currentPath);
    if (currentIndex < 0) return false;
    final target = advanceAfterCompleted ? currentIndex + 1 : currentIndex;
    if (target < 0 || target >= merged.length) return false;
    await WebDavPlayback.flush();
    if (generation != WebDavPlayback._generation || !WebDavPlayback._partial || WebDavPlayback._loading) return false;
    LogUtils.log('WEBDAV', 'extend partial queue: ${WebDavPlayback._files.length} -> ${merged.length} files');
    final stopped = AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
        WebDavSleepTimer.fires != firesAtStart ||
        WebDavSleepTimer.stoppedByTimer ||
        WebDavPlayback._pausedAtCompleted;
    final result = await WebDavPlayback.play(
      config: config,
      bookPath: bookPath,
      bookName: extras['webdavBookName'] as String? ?? WebDavPlayback._loadedBookName,
      audioFiles: merged,
      startIndex: target,
      seekSeconds: 0,
      autoPlay: !stopped,
      partialList: true,
      preferLocalCache: true,
    );
    if (result == WebDavPlayResult.ok) {
      // 能补进新集说明缓存最近还在增长（服务器可能已经恢复）：给完整清单
      // 升级一次机会，别让此前失败的 3 次上限把 partial 永久钉死。
      WebDavPlayback._partialUpgradeTries = 0;
      return true;
    }
    return false;
  }

  /// completed 时把这一集末尾位置落盘（含队列 extras 被平台清空的回退）。
  static void _persistOnCompleted() {
    final duration = player.duration;
    if (duration == null) return;
    final extras = WebDavPlayback._currentExtras();
    if (extras['sourceType'] == WebDavPlayback.sourceType) {
      WebDavPlayback._persist(extras, duration.inMilliseconds / 1000.0, DateTime.now());
    } else {
      WebDavPlayback._persistCompletedFallback(duration.inMilliseconds / 1000.0, DateTime.now());
    }
  }

  /// completed 后主动切下一集：不依赖平台在 initialIndex>0 时的自动连播。
  ///
  /// 不能只看 [player.hasNext]：真机上没有缓存、随机起播时，平台偶尔不把
  /// 完整队列的“下一个”算出来（completed 时 hasNext=false），但 WebDAV
  /// 自己的 [_files] + 当前集下标仍然知道下一集是谁。优先按队列下标直接
  /// seek；队列本身只剩一集（平台没接全）时用 [_files] 重新载入完整队列。
  ///
  /// [wrapToFirst] 用于列表循环播到末集、平台停在 completed 没自己回绕时回到第 1 集。
  ///
  /// completed 后 playing 是残留的 true，而 just_audio 的 play() 会在
  /// `if (playing) return` 本地短路、发不到平台——所以不能只调 play()，必须走
  /// [PlayerUtils.ensureAudibleAfterSkip]（先 pause 翻标志再 play）才能出声。
  static Future<void> _advanceAfterCompleted({bool wrapToFirst = false}) async {
    if (WebDavPlayback._advancingAfterCompleted || WebDavPlayback._loading) return;
    // 睡眠定时已把播放停下（倒计时/无操作/章末），或用户在末尾明确按过暂停：
    // 不能再自动连播下一集。
    if (WebDavSleepTimer.stoppedByTimer || WebDavPlayback._pausedAtCompleted) return;
    WebDavPlayback._advancingAfterCompleted = true;
    WebDavPlayback._pendingAdvanceIndex = null;
    WebDavPlayback._pendingAdvanceBookPath = null;
    final generation = WebDavPlayback._generation;
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    // 推进期间用户按了暂停 / 睡眠定时到点 / 换了书：这次推进必须让位，
    // 不能把刚停下的播放又拉起来。
    bool aborted() =>
        generation != WebDavPlayback._generation ||
        WebDavSleepTimer.fires != firesAtStart ||
        AudioRouteGuard.lastUserPauseAt != pauseAtStart;
    var advanced = false;
    try {
      final current = WebDavPlayback._currentQueueIndex();
      final next = wrapToFirst ? 0 : current + 1;
      if (current >= 0 && next < WebDavPlayback._files.length && next != current) {
        // 先把恢复基准对齐到下一集：seek/重载期间网络流失败时，错误恢复
        // 也必须从下一集接着来，不能回退到上一集末尾重放。
        WebDavPlayback._wantPlaying = true;
        WebDavPlayback._advanceFromIndex = current;
        WebDavPlayback._lastGood = (index: next, position: 0.0);
        // 推进窗口里的旧集残余 tick 不得把基准拉回上一集。
        WebDavPlayback._armSwitchTarget(next);
        // 下一集在装载后才缓存好：前台优先按最新缓存快照重载；
        // 锁屏/后台下若下一集已在现有队列里，不主动 stop()+setAudioSources()
        // 重建队列（iOS 锁屏下停播等重载容易被挂起），直接切过去，真失败再降级缓存。
        final canDirectAdvanceInQueue = player.sequence.length > next;
        final shouldReloadLocal =
            (!AppLifecycle.backgrounded || !canDirectAdvanceInQueue || WebDavNetwork.isOffline) &&
                await _shouldReloadForLocal(next);
        if (aborted()) return;
        if (shouldReloadLocal) {
          final reloaded = await WebDavPlayback._reload(autoPlay: true, startIndex: next);
          if (aborted()) return;
          if (reloaded) {
            advanced = true;
            // 重载起播也是 fire-and-forget：前台/后台都可能撞上 setActive
            // 返回 false 的静默失败，必须同样挂出声校验。
            _scheduleAdvanceAudibleCheck(next, WebDavPlayback._loadedBookPath);
          } else {
            LogUtils.loge('WEBDAV', 'reload next episode from cache failed: $next');
            // 本地缓存装不上（文件被锁/损坏/刚好被清理）：别无声停住，
            // 交给既有恢复链重新选源/提示；稍后再补一次切集。
            if (!WebDavPlayback._loading) unawaited(_recoverNow());
            _scheduleAdvanceRetry();
          }
          return;
        }
        if (canDirectAdvanceInQueue) {
          // completed 时 playing 常为 true：只 pause 一次把播放态清零，避免双重 pause。
          if (player.processingState == ProcessingState.completed && player.playing) {
            await _pauseWithDeadline();
            if (aborted()) return;
          }
          final ok = await PlayerUtils.seekWithResult(Duration.zero, index: next);
          if (aborted()) return;
          if (!ok) {
            // 队列下标不可用时退回平台的下一个；completed 态 hasNext 常为 false，
            // 这时绝不能带着旧下标直接 startPlayback()（会把刚播完的这一集重播
            // 一遍）：交给错误恢复 + 定时重试切到下一集。
            if (player.hasNext) {
              await PlayerUtils.next();
              if (aborted()) return;
              if (WebDavPlayback._currentQueueIndex() == current) {
                // seekToNext 同样没离开旧集：不标成功、不就地重播旧集，交恢复链。
                if (!WebDavPlayback._loading) unawaited(_recoverNow());
                _scheduleAdvanceRetry();
                return;
              }
            } else {
              if (!WebDavPlayback._loading) unawaited(_recoverNow());
              _scheduleAdvanceRetry();
              return;
            }
          }
        } else {
          // 平台只接了部分/一集：用 WebDAV 的完整清单重载，从下一集起播。
          final reloaded = await WebDavPlayback._reload(autoPlay: true, startIndex: next);
          if (aborted()) return;
          if (reloaded) {
            advanced = true;
            _scheduleAdvanceAudibleCheck(next, WebDavPlayback._loadedBookPath);
          } else {
            _scheduleAdvanceRetry();
          }
          return;
        }
      } else if (player.hasNext) {
        if (player.processingState == ProcessingState.completed && player.playing) {
          await _pauseWithDeadline();
          if (aborted()) return;
        }
        await PlayerUtils.next();
        if (aborted()) return;
        if (WebDavPlayback._currentQueueIndex() == current) {
          // seekToNext 没有真正离开上一集：不能继续下面的 startPlayback
          // 并标 advanced=true（会取消重试定时器、把本集重播或永久停住）。
          if (!WebDavPlayback._loading) unawaited(_recoverNow());
          _scheduleAdvanceRetry();
          return;
        }
      } else {
        return;
      }
      if (aborted()) return;
      // 避免双重 pause：前面已清零 playing=false 时直接发起播放，
      // 否则（残留 true）仍走 pause+play 破除 just_audio 本地短路。
      if (player.playing) {
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: aborted);
        if (aborted()) return;
      } else {
        // 意图序号在**调用时**绑定（默认）：推进途中的内部 pause（pauseWithResult）
        // 自己会 beginIntent，在函数开头取的 token 到这里已经过期，起播会被当成
        // 「意图已变」直接跳过（completed 后就不出声）。用户暂停仍由 aborted() /
        // 执行时的意图校验拦住。
        PlayerUtils.startPlayback();
      }
      advanced = true;
      // 锁屏/后台下 startPlayback 是 fire-and-forget：若 just_audio 的
      // audioSession.setActive(true) 返回 false，它会把 playing 翻回 false 且
      // 根本不发平台 play，表现为「已切到下一集却不出声」。挂一次性校验兜底。
      _scheduleAdvanceAudibleCheck(next, WebDavPlayback._loadedBookPath);
      LogUtils.log('WEBDAV', 'completed -> auto play next episode');
    } catch (e) {
      advanced = false;
      LogUtils.loge('WEBDAV', 'auto advance after completed failed: $e');
      _scheduleAdvanceRetry();
    } finally {
      WebDavPlayback._advancingAfterCompleted = false;
      // 推进被用户暂停/睡眠定时收尾中止：撤销本函数置上的播放意图（此时
      // trackState 的暂停分支因 _advancingAfterCompleted 还没清而跳过了），
      // 避免后续恢复路径把它当成「还想播」。用户已重新播起来则不动。
      if (generation == WebDavPlayback._generation &&
          !player.playing &&
          (WebDavSleepTimer.stoppedByTimer ||
              WebDavSleepTimer.fires != firesAtStart ||
              AudioRouteGuard.lastUserPauseAt != pauseAtStart)) {
        WebDavPlayback._wantPlaying = false;
      }
      if (advanced) {
        WebDavPlayback._advanceRetryTimer?.cancel();
        WebDavPlayback._advanceRetryTimer = null;
        WebDavPlayback._advanceRetryTries = 0;
        WebDavPlayback._advanceFromIndex = null;
      }
    }
  }

  /// 切到下一集后确认真的出声，兜住锁屏/后台下 just_audio 的静默 play 失败。
  ///
  /// 用户主动暂停（[noteUserPause]）或睡眠定时收尾（[WebDavSleepTimer.fires]
  /// 增加）会撤销/中止校验，不会把用户刚按停的播放错误拉起来。
  ///
  /// 不再绑定 generation：连播后的缓存升级/网络重载也会递增 generation，
  /// 旧版校验会在这种时序下直接取消，表现为「偶发」不补播。这里改用书路径 +
  /// 集下标确认仍是同一集；加载/连播正在推进时只顺延，不丢校验。
  static void _scheduleAdvanceAudibleCheck(int expectedIndex, String expectedBookPath) {
    WebDavPlayback._advanceAudibleCheckTimer?.cancel();
    WebDavPlayback._advanceAudibleCheckTries = 0;
    // 进度探针：要求本集位置连续推进才算真的出声（残留的非零位置不算）。
    final probe = PlaybackProgressProbe();
    final firesAtStart = WebDavSleepTimer.fires;
    var transientWaits = 0;
    void check() {
      WebDavPlayback._advanceAudibleCheckTimer = null;
      if (!WebDavPlayback.isCurrentSource) return;
      final currentBook = WebDavPlayback._currentExtras()['webdavBookPath'];
      if (expectedBookPath.isNotEmpty &&
          currentBook is String &&
          currentBook.isNotEmpty &&
          currentBook != expectedBookPath) {
        return;
      }
      if (WebDavPlayback._currentQueueIndex() != expectedIndex) return;
      // 用户主动暂停、睡眠定时收尾、系统中断（来电/别的 App 抢占）：
      // 不要擅自把播放拉起来。
      if (!WebDavPlayback._wantPlaying ||
          WebDavSleepTimer.fires != firesAtStart ||
          WebDavSleepTimer.stoppedByTimer ||
          AudioRouteGuard.isInterrupted) {
        return;
      }
      // 载入/连播还在推进，或 playing=true 但首帧还没到（loading/buffering）：
      // 等它收尾，别把正常起播当成静默失败。
      final stillStarting = player.playing &&
          player.position == Duration.zero &&
          (player.processingState == ProcessingState.loading ||
              player.processingState == ProcessingState.buffering);
      if (WebDavPlayback._loading || WebDavPlayback._advancingAfterCompleted || stillStarting) {
        if (transientWaits < 5) {
          transientWaits++;
          WebDavPlayback._advanceAudibleCheckTimer = Timer(const Duration(seconds: 1), check);
        }
        return;
      }
      // 只有本集进度「连续推进」才算已出声：锁屏/后台下系统挂起底层
      // AVPlayer/ExoPlayer 时 Dart 侧 playing 可能残留 true、进度停在 0；
      // playing=true 配上上一集残留的非零位置也同样是假成功（旧版只看
      // `position > 0`，两种情况都拦不住）。这里采样同一集的位置，要求
      // 推进 ≥ 阈值（位置回跳会重置基线）。
      if (player.playing) {
        if (probe.sample(player.position)) return;
        if (probe.samples < 3) {
          // 刚起播/首帧还没到：再采两拍，别急着判失败去 pause+play。
          WebDavPlayback._advanceAudibleCheckTimer = Timer(const Duration(seconds: 1), check);
          return;
        }
      } else {
        probe.reset();
      }
      if (player.processingState == ProcessingState.completed) {
        _scheduleAdvanceRetry();
        return;
      }
      if (WebDavPlayback._advanceAudibleCheckTries >= 2) {
        // 连播验收连续失败但播放器停在 ready/paused（并非 completed）时，
        // _scheduleAdvanceRetry 只在 completed 生效，会留下「切了集却没声」的
        // 静默终态：交给恢复链按当前意图选本地缓存或流重建队列。
        if (!WebDavPlayback._loading) unawaited(_recoverNow());
        _scheduleAdvanceRetry();
        return;
      }
      WebDavPlayback._advanceAudibleCheckTries++;
      LogUtils.log('WEBDAV', 'advance play not audible, retry pause+play at $expectedIndex');
      probe.reset();
      bool abortedRetry() =>
          !WebDavPlayback._wantPlaying ||
          WebDavSleepTimer.fires != firesAtStart ||
          WebDavSleepTimer.stoppedByTimer ||
          AudioRouteGuard.isInterrupted ||
          WebDavPlayback._currentQueueIndex() != expectedIndex;
      unawaited(() async {
        // 会话激活失败时 just_audio 的 play 会静默翻回 false：重试前先重新激活。
        await PlaybackController.reactivateAudioSession();
        if (abortedRetry()) return;
        await PlayerUtils.ensureAudibleAfterSkip(shouldAbort: abortedRetry);
      }());
      WebDavPlayback._advanceAudibleCheckTimer = Timer(const Duration(seconds: 2), check);
    }
    WebDavPlayback._advanceAudibleCheckTimer = Timer(const Duration(seconds: 1), check);
  }

  /// 自动连播失败（断网切集/缓存装不上/平台 seek 失败）时，等几秒再试。
  ///
  /// 电梯里断网 → 出电梯网络恢复的场景：completed 时那一次切集可能正好撞上
  /// 网络不可用，失败后只能停在末尾；不补重试就永远不会再连播。
  static void _scheduleAdvanceRetry() {
    if (WebDavPlayback._advanceRetryTries >= 12) return;
    if (WebDavPlayback._advanceRetryTimer != null) return;
    WebDavPlayback._advanceRetryTries++;
    // 退避基准：等待期间用户暂停或睡眠定时收尾了，这次重试必须作废。
    final firesAtStart = WebDavSleepTimer.fires;
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    WebDavPlayback._advanceRetryTimer = Timer(const Duration(seconds: 5), () {
      WebDavPlayback._advanceRetryTimer = null;
      if (!WebDavPlayback.isCurrentSource || WebDavPlayback._loading || WebDavPlayback._advancingAfterCompleted) return;
      if (!WebDavPlayback._wantPlaying ||
          WebDavSleepTimer.stoppedByTimer ||
          WebDavSleepTimer.fires != firesAtStart ||
          WebDavPlayback._pausedAtCompleted ||
          AudioRouteGuard.lastUserPauseAt != pauseAtStart) {
        return;
      }
      if (player.processingState != ProcessingState.completed) return;
      final current = WebDavPlayback._currentQueueIndex();
      final queueHasNext = current >= 0 && current + 1 < WebDavPlayback._files.length;
      if (!queueHasNext && !player.hasNext) return;
      unawaited(_advanceAfterCompleted());
    });
  }

  static Future<void> _upgradePartial({bool advanceAfterCompleted = false}) async {
    final config = WebDavPlayback._config;
    final extras = WebDavPlayback._currentExtras();
    final extraPath = extras['webdavBookPath'] as String? ?? '';
    final bookPath = extraPath.isNotEmpty ? extraPath : WebDavPlayback._loadedBookPath;
    if (config == null || bookPath.isEmpty) return;
    final generation = WebDavPlayback._generation;
    // 列目录/flush 期间用户可能暂停或睡眠定时到点：升级装完队列后不能自动起播。
    final pauseAtStart = AudioRouteGuard.lastUserPauseAt;
    final firesAtStart = WebDavSleepTimer.fires;
    final book_files.WebDavBookPlaylist playlist;
    try {
      playlist = await WebDavPlayback.listBookPlaylist(config, bookPath).timeout(WebDavPlayback._listTimeout);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'upgrade partial queue failed: $e');
      // 服务器暂时连不上：过一会儿再试，别让部分缓存成为永久队列。
      if (WebDavPlayback._partial && !WebDavPlayback._loading && !WebDavNetwork.isOffline) {
        _schedulePartialUpgrade(delay: const Duration(seconds: 60));
      }
      return;
    }
    if (generation != WebDavPlayback._generation || !WebDavPlayback._partial || WebDavPlayback._loading) return;
    // 服务器清单本身不完整（截断/失败/重复）：不能拿来升级。
    if (!playlist.complete) return;
    final files = WebDavPlayback.applyEpisodeSort(bookPath, playlist.files, scopeKey: WebDavApi(config).scopeKey, groups: playlist.groups);
    final decision = book_files.decidePartialUpgrade(
      current: WebDavPlayback._files,
      next: files,
      bookPath: bookPath,
      playingPath: _currentRelPath(bookPath, extras),
    );
    if (decision == book_files.PartialUpgrade.none) return;
    // 等进度落盘。这里会 await：flush 期间用户可能切书、暂停、切集，所以
    // flush 之后必须重新检查 generation/partial/loading，并重新读取当前
    // 文件和位置——不能沿用 flush 前的 extras / playlist 决策。
    final capturedGeneration = generation;
    await WebDavPlayback.flush();
    if (capturedGeneration != WebDavPlayback._generation || !WebDavPlayback._partial || WebDavPlayback._loading) return;
    final nowExtras = WebDavPlayback._currentExtras();
    final nowExtraPath = nowExtras['webdavBookPath'] as String? ?? '';
    // 队列被平台清空后 extras 是空的：不能因此放弃升级，也不能把空路径
    // 当成「换书」；有值且不是本书才作废。
    if (nowExtraPath.isNotEmpty && nowExtraPath != bookPath) return;
    final extrasMissing = nowExtraPath.isEmpty;
    // markComplete 与完整升级都使用最新统一排序后的清单（含最新 ETag/大小），
    // 不再用可能过期的 _files。
    final currentPath = _currentRelPath(bookPath, nowExtras);
    var nextIndex = _indexOfRelPath(files, bookPath, currentPath);
    if (nextIndex < 0 && currentPath.isEmpty) {
      final currentIndex = WebDavPlayback._currentQueueIndex();
      if (currentIndex >= 0 && currentIndex < files.length) nextIndex = currentIndex;
    }
    if (nextIndex < 0) {
      // 正在播的集在新清单里不存在了（服务器删集/改名）：升级会跳到别的集，
      // 不能覆盖用户正在听的内容。
      return;
    }
    var position = player.position.inMilliseconds / 1000.0;
    if (extrasMissing && position <= 0) {
      position = WebDavPlayback._lastGood?.position ?? position;
    }
    var autoPlay = WebDavPlayback._wantPlaying || player.playing;
    // 升级过程里用户按了暂停 / 睡眠定时已经收尾：这次只换队列，不自动开播。
    final stopped = AudioRouteGuard.lastUserPauseAt != pauseAtStart ||
        WebDavSleepTimer.fires != firesAtStart ||
        WebDavSleepTimer.stoppedByTimer ||
        WebDavPlayback._pausedAtCompleted;
    // 网络恢复触发的升级可能正好赶在这集播完的瞬间：completed 时不能把
    // 同一集按“当前集”重载到末尾，必须从完整清单的下一集起播。
    final shouldAdvance = advanceAfterCompleted || player.processingState == ProcessingState.completed;
    if (shouldAdvance) {
      // 定时/用户已经把播放停在末尾：不能再借升级把下一集拉起来。
      if (stopped) return;
      // 当前集已经播完：从完整清单里取它的下一集，0 秒起播。
      // 完整清单也没有下一集（真到全书末尾）就保持停止。
      final following = nextIndex + 1;
      if (following >= files.length) return;
      nextIndex = following;
      position = 0;
      autoPlay = true;
    }
    await WebDavPlayback.play(
      config: config,
      bookPath: bookPath,
      bookName: nowExtras['webdavBookName'] as String? ?? WebDavPlayback._loadedBookName,
      audioFiles: files,
      startIndex: nextIndex,
      seekSeconds: position,
      autoPlay: autoPlay && !stopped,
      // 完整升级后队列就是完整书：路径集合来自权威清单。
      partialList: false,
    );
  }

  /// 当前集相对书目录的路径：优先用队列 tag 的 extras；平台清空队列时
  /// （iOS 出错 removeAll）退回最近一次确认过的播放位置。
  static String _currentRelPath(String bookPath, Map<String, dynamic> extras) {
    final path = extras['webdavFilePath'] as String? ?? '';
    if (path.isNotEmpty) return path;
    // completed 时平台可能已清空 currentSource tag；先认「正在推进的那一集」，
    // 不能直接用 _lastGood：_advanceAfterCompleted 会提前把它对齐到「下一集」，
    // 拿它当 current 再 +1 会跳过一集。
    final from = WebDavPlayback._advanceFromIndex;
    if (player.processingState == ProcessingState.completed &&
        from != null &&
        from >= 0 &&
        from < WebDavPlayback._files.length) {
      return WebDavPlayback._files[from].relPathUnder(bookPath);
    }
    final index = WebDavPlayback.currentItem != null ? WebDavPlayback._currentQueueIndex() : -1;
    if (index >= 0 && index < WebDavPlayback._files.length) {
      return WebDavPlayback._files[index].relPathUnder(bookPath);
    }
    final good = WebDavPlayback._lastGood;
    if (good != null && good.index >= 0 && good.index < WebDavPlayback._files.length) {
      return WebDavPlayback._files[good.index].relPathUnder(bookPath);
    }
    return '';
  }

  static int _indexOfRelPath(List<WebDavEntry> files, String bookPath, String relPath) {
    if (relPath.isEmpty) return -1;
    for (var i = 0; i < files.length; i++) {
      if (files[i].relPathUnder(bookPath) == relPath) return i;
    }
    return -1;
  }
}
