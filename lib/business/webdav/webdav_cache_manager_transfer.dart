part of 'webdav_cache_manager.dart';

/// 由 webdav_cache_manager.dart 拆出的实现分组（同一 library 的 part，仅供门面类调用）。
class _WebDavCacheTransfer {
  _WebDavCacheTransfer._();


  static Future<_RunOutcome> _run(_DownloadJob job) async {
    // 补跑/重试的每一轮都重新开始：上一轮留下的「循环已走完」不能带进来。
    job.urgentLoopDone = false;
    // 重跑就不再是「等空间」：网络回来叫醒它也是合理的。
    job.storageDeferred = false;
    final bookPath = job.bookPath;
    final files = job.files;
    // 这一份清单就是「这本书应该有哪些文件」的身份集合：完整性按路径集合判断，
    // 不能只看文件数量（数量相同但换了集数的缓存不是完整书）。
    // 非权威列表（离线子集/截断）不写 expected：写成完整集合会把缺角冒充成整本。
    final expectedPaths = job.authoritative
        ? <String>[for (final entry in files) entry.relPathUnder(bookPath)]
        : null;
    void watchNetwork() {
      if (!WebDavCacheManager._isRunnable(job)) job.abort(_AbortReason.interrupted);
    }

    WebDavNetwork.status.addListener(watchNetwork);
    try {
      final root = await WebDavCacheManager.cacheRoot();
      if (!await root.exists()) await root.create(recursive: true);
      final dir = await WebDavCacheManager._bookDir(bookPath, scopeKey: job.scopeKey);
      if (!await dir.exists()) await dir.create(recursive: true);

      final reconciled = await WebDavCacheManager._reconcile(dir, bookPath);
      final recorded = reconciled.files;

      // 先算实际下载范围：空间预检只能按这一轮真正要下的文件算，不能按整本
      // （自动预取几集、手动「接下来 50 集」都不该被整本书的大小挡住）。
      final start = _clampIndex(job.priorityStartIndex, files.length);
      final ahead = job.manual ? null : job.autoAhead;
      final List<int> order;
      if (job.manual && job.manualSelection != null) {
        // 手动逐集选择：只下勾选的集，保持清单原顺序。
        final selection = job.manualSelection!;
        order = <int>[
          for (var i = 0; i < files.length; i++)
            if (selection.contains(files[i].relPathUnder(bookPath))) i,
        ];
      } else if (ahead != null) {
        // 自动缓存只预取当前集之后的几集：当前集正在流式播放，不重复下载；
        // 已经听过的集也不再回补。唯一例外：当前集在 refreshPaths 里（服务器
        // 原地换了内容），这一集必须重下，否则会一直缓存旧的。
        final currentRel = files[start].relPathUnder(bookPath);
        final first = job.refreshPaths.contains(currentRel) ? start : start + 1;
        final end = math.min(start + 1 + ahead, files.length);
        order = <int>[for (var i = first; i < end; i++) i];
      } else {
        // 手动缓存：从当前/上次听到的集往后，最多 limit 集；不再回头补前面的。
        final limit = job.manualLimit;
        final end = limit == null || limit <= 0 ? files.length : math.min(start + limit, files.length);
        order = <int>[for (var i = start; i < end; i++) i];
      }

      // 空间不够就别开传：写到一半 ENOSPC 会留下残片、还可能拖垮系统。
      // 只算 order 里真正要写的字节：已缓存且版本没变的跳过，有可续传残片的
      // 只算剩余部分。
      final free = await StorageSpace.freeBytes();
      if (free != null) {
        var need = 0;
        for (final index in order) {
          final entry = files[index];
          final relPath = entry.relPathUnder(bookPath);
          final target = File(WebDavCacheManager.localFilePath(dir, relPath));
          final meta = recorded[relPath];
          if (meta != null &&
              WebDavCacheManager._canSkipExisting(WebDavCacheManager._sameAsListed(meta, entry), meta, entry) &&
              await target.exists()) {
            continue;
          }
          final expectedBytes = entry.contentLength ?? 0;
          final part = File('${target.path}${WebDavCacheManager._partSuffix}');
          if (expectedBytes > 0 &&
              await part.exists() &&
              _partVersionMatches(await _readPartMeta(part), entry, expectedBytes) == PartVersionState.match) {
            final length = await part.length();
            need += expectedBytes > length ? expectedBytes - length : 0;
          } else {
            need += expectedBytes;
          }
        }
        if (free < need + WebDavCacheManager.minFreeReserveBytes) {
          LogUtils.logw('WEBDAV', 'low storage: free=$free need=$need, defer $bookPath');
          // 手动缓存是用户明确点的：提示一次，别让它无声无息地停住。
          if (job.manual && !job.storageWarned) {
            job.storageWarned = true;
            try {
              WebDavCacheManager.onStorageLow?.call();
            } catch (e) {
              LogUtils.loge('WEBDAV', 'storage low callback failed: $e');
            }
          }
          job.storageDeferred = true;
          job.abort(_AbortReason.interrupted);
          return _RunOutcome.interrupted;
        }
      }
      // 权威清单就是「这本书现在应该有哪些文件」：总数以它为准。旧清单更大的
      // total（服务器删集/换集之前的）必须收小，否则 expected.length != total
      // 会永远判不完整，整本缓存永远显示没下完。非权威任务不写 total/expected，
      // 这里的值只用于本地清单重写判断，沿用「只多不少」避免把已知总数改小。
      var total = files.length;
      if (!job.authoritative && (reconciled.total ?? 0) > total) total = reconciled.total!;
      // 清单需要重写（丢了、旧版的、对不上）而这一轮一个文件都没下：结束时补写一次。
      var manifestStale = !(reconciled.upToDate && total == reconciled.total);
      var filesSinceManifest = 0;
      var lastManifestWrite = DateTime.now();
      final api = WebDavApi(job.config);
      var done = 0;
      for (final entry in files) {
        final relPath = entry.relPathUnder(bookPath);
        final meta = recorded[relPath];
        // 初始进度只算 valid（能证明同版本且文件存在）；stale/unknown 重下后由成功分支 +1。
        if (meta != null && WebDavCacheManager._sameAsListed(meta, entry) == CacheFileVersionState.valid) done++;
      }
      WebDavCacheManager._progress[job.key] = [done, files.length];
      if (!job.playbackRecovery) {
        WebDavCacheManager._fire(WebDavCacheEvent(
          bookPath: bookPath,
          done: done,
          total: files.length,
          finished: false,
          scopeKey: job.scopeKey,
        ));
      }

      var consecutiveFailures = 0;
      // 播放恢复请求可能在开跑前就并进来了（比如当前集是最后一集，自动窗口
      // 的 order 为空）：先把它补进本轮，否则循环一次都不会跑，兜底永远下不到。
      final pendingUrgent = job.urgentRelPath;
      if (pendingUrgent != null) {
        final urgentIndex = files.indexWhere((entry) => entry.relPathUnder(bookPath) == pendingUrgent);
        if (urgentIndex >= 0 && !order.contains(urgentIndex)) order.insert(0, urgentIndex);
      }
      for (var cursor = 0; cursor < order.length; cursor++) {
        if (job.abortReason != null) break;
        // 播放恢复插队：用户正在等这一集出声，先把它挪到当前进度前面，
        // 但不改动任务的起点/手动范围（否则范围前面还没下的集会永远轮不到）。
        final urgent = job.urgentRelPath;
        if (urgent != null) {
          job.urgentRelPath = null;
          final urgentIndex = files.indexWhere((entry) => entry.relPathUnder(bookPath) == urgent);
          if (urgentIndex >= 0 && urgentIndex != order[cursor]) order.insert(cursor, urgentIndex);
        }
        final index = order[cursor];
        // 关掉自动缓存、或者在蜂窝下打开「仅 Wi-Fi」：每个文件前再确认一次，
        // 不能等整本书传完才生效。播放兜底任务也受这些策略约束。
        if (WebDavCacheManager._policyBound(job) && !WebDavCacheManager._isRunnable(job)) {
          // 电量/热状态是 60 秒轮询出来的，没有推送：在这里补记一次「节能让路」。
          if (WebDavEnergySaver.blocking) WebDavEnergySaver.noteAutoPaused();
          job.abort(_AbortReason.interrupted);
          break;
        }
        if (!await dir.exists()) break; // 缓存被清掉了
        final entry = files[index];
        final relPath = entry.relPathUnder(bookPath);
        final target = File(WebDavCacheManager.localFilePath(dir, relPath));
        // 已经登记过的文件重下（服务器内容变了）时，done 里已经算过它一次了，
        // 成功后不能再加，否则进度会出现 2/1。
        final wasRecorded = recorded.containsKey(relPath);
        final wasCounted = wasRecorded &&
            WebDavCacheManager._sameAsListed(recorded[relPath], entry) == CacheFileVersionState.valid;
        if (wasRecorded &&
            WebDavCacheManager._canSkipExisting(WebDavCacheManager._sameAsListed(recorded[relPath], entry), recorded[relPath], entry) &&
            await target.exists()) {
          continue;
        }
        // 播放优先：播放器正在载入/缓冲时，后台缓存先让路，别抢同一条链路。
        // 等待有上限（见 PlaybackIoGate），等待期间任务被取消或策略关闭就收尾。
        await PlaybackIoGate.waitUntilIdle(
          shouldAbort: () => job.abortReason != null || (WebDavCacheManager._policyBound(job) && !WebDavCacheManager._isRunnable(job)),
        );
        if (job.abortReason != null) break;
        if (WebDavCacheManager._policyBound(job) && !WebDavCacheManager._isRunnable(job)) {
          if (WebDavEnergySaver.blocking) WebDavEnergySaver.noteAutoPaused();
          job.abort(_AbortReason.interrupted);
          break;
        }
        final result = await _downloadFile(api, job, entry, target);
        // 中断、取消都要把结果带回去：任务层据此决定是排队等网络、隔一会儿重试，还是就此结束。
        if (result == _FileResult.cancelled) return _RunOutcome.cancelled;
        if (result == _FileResult.interrupted) return _RunOutcome.interrupted;
        if (result == _FileResult.failed) {
          job.failedFiles++;
          consecutiveFailures++;
          // 连着两个都下不下来，多半是服务器或登录状态出了问题，剩下的先不试了。
          if (consecutiveFailures >= 2) break;
        } else if (result == _FileResult.failedMissing) {
          // 单文件 404/403：记一笔跳过，继续下后面的集；服务器级的连续失败
          // 计数不动（一个文件缺失不该把整本轮次作废）。
          job.failedFiles++;
        } else {
          consecutiveFailures = 0;
          // 这一轮有实际进展：清零「连续中断」计数。否则长书在弱网下累计断几次
          // 就再也不自动重试了。
          job.interruptions = 0;
          recorded[relPath] = {
            'size': await target.length(),
            'at': DateTime.now().toIso8601String(),
            'listed': entry.contentLength,
            'etag': entry.etag,
            'lm': entry.lastModified,
            'session': WebDavCacheManager._sessionId,
            'edge_fp': await WebDavCacheManager.edgeFingerprint(target),
          };
          if (!wasCounted) done++;
          manifestStale = true;
          filesSinceManifest++;
          final now = DateTime.now();
          // 每下完一个文件就重写整份清单，大书是 O(n²) 的写盘；攒一批再写。
          if (filesSinceManifest >= 10 ||
              now.difference(lastManifestWrite) >= const Duration(seconds: 5)) {
            if (await dir.exists()) {
              final wrote = await WebDavCacheManager._mergeWriteManifest(
                dir,
                bookPath,
                job.bookName,
                recorded,
                job.authoritative ? total : null,
                expected: expectedPaths ?? reconciled.expected,
              );
              // 清单真正写成功才清脏标记；失败保留旧文件，下次继续重试。
              if (wrote) {
                filesSinceManifest = 0;
                lastManifestWrite = now;
                manifestStale = false;
              }
            }
          }
        }
        WebDavCacheManager._progress[job.key] = [done, files.length];
        if (!job.playbackRecovery) {
          WebDavCacheManager._fire(WebDavCacheEvent(
            bookPath: bookPath,
            done: done,
            total: files.length,
            finished: false,
            failed: job.failedFiles,
            scopeKey: job.scopeKey,
          ));
        }
      }
      // 循环已结束：此刻还没被消费的插队请求（最后一个文件下载期间并进来的）
      // 没人再管，只能靠补一轮来下。
      job.urgentLoopDone = true;
      if (job.urgentRelPath != null) job.needsAnotherPass = true;
      // 中断/取消时也尽量落一次清单（目录已经没了就跳过）：保住已下文件的 ETag，
      // 下次续传不用退回只比长度。
      if (manifestStale && recorded.isNotEmpty && await dir.exists()) {
        await WebDavCacheManager._mergeWriteManifest(
          dir,
          bookPath,
          job.bookName,
          recorded,
          job.authoritative ? total : null,
          expected: expectedPaths ?? reconciled.expected,
        );
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'download failed for $bookPath: $e');
      // 目录建不出来、清单损坏这类异常不能当成「完整下完，0 失败」报给界面。
      job.failedFiles++;
    } finally {
      WebDavNetwork.status.removeListener(watchNetwork);
    }
    final reason = job.abortReason;
    if (reason == null) return _RunOutcome.done;
    return reason == _AbortReason.cancelled ? _RunOutcome.cancelled : _RunOutcome.interrupted;
  }

  /// `Content-Range: bytes 100-999/1234` → (100, 999, 1234)；解析不了的返回 null。
  static (int, int, int?)? _parseContentRange(String value) {
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    if (start == null || end == null || (totalText != '*' && total == null)) return null;
    return (start, end, total);
  }

  static int _clampIndex(int index, int length) {
    return index < 0 || index >= length ? 0 : index;
  }

  static _FileResult _resultOf(_AbortReason? reason, _FileResult orElse) {
    if (reason == _AbortReason.cancelled) return _FileResult.cancelled;
    if (reason == _AbortReason.interrupted) return _FileResult.interrupted;
    return orElse;
  }

  static bool _isNetworkError(Object error) {
    if (error is SocketException || error is TimeoutException || error is HandshakeException) {
      return true;
    }
    if (error is http.ClientException) return true;
    return error is IOException && error is! FileSystemException;
  }

  static Future<void> _truncate(File part, int length) async {
    // 必须用 append 打开：writeOnly 一打开就把已有内容清空，再 truncate 到更长的
    // 位置就成了一段全零（续传出来的音频前面全是静音）。
    final handle = await part.open(mode: FileMode.append);
    try {
      await handle.truncate(length);
    } finally {
      await handle.close();
    }
  }

  static File _partMeta(File part) => File('${part.path}${WebDavCacheManager._partMetaSuffix}');

  static Future<void> _writePartMeta(File part, WebDavEntry entry, int? expected, {String? session}) async {
    try {
      final strongEtag = WebDavCacheManager._strongEtag(entry.etag);
      final validatorType = strongEtag.isNotEmpty
          ? 'etag'
          : (entry.lastModified.trim().isNotEmpty
              ? 'lm'
              : (entry.etag.trim().isNotEmpty ? 'weak' : 'none'));
      await _partMeta(part).writeAsString(
        jsonEncode({
          'v': 2,
          'session': session ?? WebDavCacheManager._sessionId,
          'validatorType': validatorType,
          'etag': entry.etag,
          'lm': entry.lastModified,
          'size': expected ?? 0,
        }),
        flush: true,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'write part meta failed: $e');
    }
  }

  static Future<Map<String, dynamic>?> _readPartMeta(File part) async {
    try {
      final file = _partMeta(part);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'read part meta failed: $e');
      return null;
    }
  }

  /// 残片是不是当前服务器版本的。
  ///
  /// 状态机（D9）：双方 ETag 相同=match；不同=restart；当前有而残片无=restart；
  /// 当前无而残片有=restart；双方都无验证器时只有同进程（session 相同）才 match，
  /// 跨进程 unknown（不可续传）。弱 ETag 不参与强匹配。
  static PartVersionState _partVersionMatches(Map<String, dynamic>? meta, WebDavEntry entry, int? expected) {
    if (meta == null) return PartVersionState.restart;
    final metaSize = meta['size'] is num ? (meta['size'] as num).toInt() : 0;
    if (expected != null && expected > 0 && metaSize != expected) return PartVersionState.restart;
    final metaEtag = WebDavCacheManager._strongEtag(meta['etag']);
    final currentEtag = WebDavCacheManager._strongEtag(entry.etag);
    if (currentEtag.isNotEmpty && metaEtag.isNotEmpty) {
      return currentEtag == metaEtag ? PartVersionState.match : PartVersionState.restart;
    }
    if (currentEtag.isNotEmpty || metaEtag.isNotEmpty) {
      // 一侧有强 ETag、另一侧没有：无法证明是同一版本，不能拼残片。
      return PartVersionState.restart;
    }
    final metaLm = meta['lm'] is String ? (meta['lm'] as String).trim() : '';
    final currentLm = entry.lastModified.trim();
    if (currentLm.isNotEmpty && metaLm.isNotEmpty) {
      return currentLm == metaLm ? PartVersionState.match : PartVersionState.restart;
    }
    if (currentLm.isNotEmpty || metaLm.isNotEmpty) return PartVersionState.restart;
    final session = meta['session'] is String ? meta['session'] as String : '';
    if (session.isNotEmpty && session == WebDavCacheManager._sessionId) return PartVersionState.match;
    return PartVersionState.unknown;
  }

  static Future<void> _deletePart(File part) async {
    try {
      if (await part.exists()) await part.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part failed: $e');
    }
    try {
      final meta = _partMeta(part);
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part meta failed: $e');
    }
  }

  /// 测试用：写一份残片版本信息；[session] 可模拟上一次启动。
  @visibleForTesting
  static Future<void> seedPartMetaForTesting(File part, WebDavEntry entry, {String? session}) =>
      _writePartMeta(part, entry, entry.contentLength, session: session);

  static Future<void> _promote(File part, File target) async {
    try {
      // iOS/Android：rename 对已存在的目标是原子替换，中途崩溃不会丢旧缓存。
      await part.rename(target.path);
    } on FileSystemException {
      // Windows 等平台目标存在时 rename 会失败：退化为先删后改名。
      // 残片已经不在了（被清缓存/清扫删掉）就直接返回：否则会先删掉完好的目标
      // 文件、再在第二次 rename 上抛错，这一集的缓存从「有」变「无」。
      if (!await part.exists()) return;
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
    }
    try {
      final meta = _partMeta(part);
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'delete part meta after promote failed: $e');
    }
  }

  /// 下载单个文件到 `target.part`，完成后改名为 `target`。
  ///
  /// 取消、断网、超时都保留残片，下次从这里接着传。4xx 是这个文件真拿不到，
  /// 跳过它接着传下一个。
  static Future<_FileResult> _downloadFile(
    WebDavApi api,
    _DownloadJob job,
    WebDavEntry entry,
    File target, {
    bool retriedAfterReset = false,
  }) async {
    final part = File('${target.path}${WebDavCacheManager._partSuffix}');
    final expected = entry.contentLength;
    StreamSubscription<List<int>>? subscription;
    final streamEnded = Completer<void>();
    // 本次下载是否已经收尾：途中异步发起的空间复查可能晚到，不能在文件已经
    // 下完、任务已经在下一集时再对 job.abort()，那会把正常任务打成「中断」。
    var finished = false;
    void onAbort() {
      // 取消订阅：这一路连接到此为止。
      unawaited(subscription?.cancel());
      if (!streamEnded.isCompleted) streamEnded.complete();
    }

    job._abortListeners.add(onAbort);
    try {
      await target.parent.create(recursive: true);
      var offset = 0;
      final expectedSize = (expected != null && expected > 0) ? expected : null;
      if (await part.exists()) {
        final length = await part.length();
        final meta = await _readPartMeta(part);
        if (expectedSize != null && length > expectedSize) {
          // 残片比目标大：旧文件 / 写坏了，不能截断后硬拼。
          LogUtils.logw('WEBDAV', 'part oversized for ${entry.name}: $length > $expectedSize, restart');
          await _deletePart(part);
        } else if (expectedSize != null && length == expectedSize) {
          if (_partVersionMatches(meta, entry, expectedSize) == PartVersionState.match) {
            // 上次其实已经下完、只是没来得及改名：版本校验通过后直接转正。
            await _promote(part, target);
            return _FileResult.ok;
          }
          LogUtils.logw('WEBDAV', 'part size matches but version unknown for ${entry.name}, restart');
          await _deletePart(part);
        } else {
          if (_partVersionMatches(meta, entry, expectedSize) != PartVersionState.match) {
            LogUtils.logw('WEBDAV', 'part version unknown/changed for ${entry.name}, restart');
            await _deletePart(part);
          } else {
            final aligned = length - length % WebDavCacheManager._resumeBlock;
            if (aligned != length) await _truncate(part, aligned);
            offset = aligned;
          }
        }
      }
      if (offset == 0) {
        // 新下载 / 重下：先写残片版本信息，后面中断时下次才能确认版本。
        await _writePartMeta(part, entry, expectedSize);
      }
      // 查残片、建目录都是异步的，这期间任务可能已经被取消：没必要再发请求。
      if (streamEnded.isCompleted) return _resultOf(job.abortReason, _FileResult.interrupted);

      // 弱 ETag（W/"..."）不能当强 If-Range：合规服务器会忽略它回 200 重下，
      // 不合规服务器会拿它匹配到旧内容 → 前半旧后半新的损坏音频。
      final strongEtag = WebDavCacheManager._strongEtag(entry.etag);
      final validator = strongEtag.isNotEmpty ? strongEtag : entry.lastModified.trim();
      final http.StreamedResponse response;
      try {
        response = await api.getWithRedirects(
          entry.hrefPath,
          range: offset > 0 ? 'bytes=$offset-' : null,
          // ETag 优先，其次 Last-Modified：文件换过了就让服务器回整份（200），
          // 而不是把新文件的后半段拼到旧残片上。
          ifRange: offset > 0 && validator.isNotEmpty ? validator : null,
        );
      } catch (e) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} failed: $e');
        return _resultOf(job.abortReason, _FileResult.interrupted);
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} status=${response.statusCode}');
        WebDavApi.closeBody(response);
        // 416 = 残片和服务器文件对不上（收完了没转正、或服务器上文件变短了）：
        // 扔掉残片从头再来一次，不是这个文件真拿不到。
        if (response.statusCode == 416 && !retriedAfterReset) {
          await _deletePart(part);
          LogUtils.log('WEBDAV', 'range 416, restart ${entry.name} from scratch');
          return await _downloadFile(api, job, entry, target, retriedAfterReset: true);
        }
        // 5xx / 429 限流 / 408 超时是服务器暂时不行，等一会儿再试；其余 4xx 是这个文件真拿不到。
        final transient = response.statusCode >= 500 ||
            response.statusCode == 429 ||
            response.statusCode == 408;
        if (!transient) {
          // 文件真没了/没权限：残片再留着也拼不完整，清掉，别占空间。
          // 标记为「单文件缺失」：这是这一个文件的问题，不是服务器故障，
          // 不该触发「连两个失败就收工」的保护把剩下的集全部搁置。
          await _deletePart(part);
          return _FileResult.failedMissing;
        }
        return _FileResult.interrupted;
      }
      // 公共 Wi-Fi 认证页/代理拦截页：200 但 Content-Type 是 HTML，绝不能
      // 当成音频转正缓存（否则会污染缓存完整性与后续离线播放）。
      final respContentType = (response.headers['content-type'] ?? '').toLowerCase();
      if (respContentType.contains('text/html') || respContentType.contains('application/xhtml')) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} reject Content-Type $respContentType');
        WebDavApi.closeBody(response);
        await _deletePart(part);
        return _FileResult.failed;
      }
      // 服务器不理 Range、回了整文件：从头写。
      if (response.statusCode == 200) offset = 0;
      // 206 声明的文件总长：转正前用它核对「确实下到了文件末尾」。
      int? rangeTotal;
      if (response.statusCode == 206) {
        // 206 必须核对 Content-Range：Range 处理坏了的服务器会回对不上的数据，
        // 盲拼到残片上就是一个长度正确、内容损坏的文件。
        final rangeHeader = response.headers['content-range'];
        final range = rangeHeader == null ? null : _parseContentRange(rangeHeader);
        final total = range?.$3;
        // 起点必须对上；总长已知时必须和目录一致。`*` 总长不能作为完整证据，
        // 但允许继续收——最终是否转正由 expected / 正文长度再判一次。
        final trusted = range != null &&
            range.$1 == offset &&
            (total == null || expected == null || expected <= 0 || total == expected);
        if (!trusted) {
          LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} bad content-range "$rangeHeader", restart from scratch');
          WebDavApi.closeBody(response);
          if (!retriedAfterReset) {
            await _deletePart(part);
            return await _downloadFile(api, job, entry, target, retriedAfterReset: true);
          }
          return _FileResult.failed;
        }
        rangeTotal = total;
      }
      // 等响应头的这段时间里任务被取消了：此刻「流已结束」的标记早已置位，而订阅还没
      // 建起来（取消时没东西可停）。再往下监听的话，收尾会立刻关掉句柄，数据却还在
      // 倾泻，往已关闭的句柄里写就抛 StreamSink is closed。直接关掉响应，按取消处理。
      if (streamEnded.isCompleted) {
        WebDavApi.closeBody(response);
        return _resultOf(job.abortReason, _FileResult.interrupted);
      }

      final declared = response.contentLength;
      var received = offset;
      var streamFailed = false;
      final sink = part.openWrite(mode: offset > 0 ? FileMode.writeOnlyAppend : FileMode.writeOnly);
      try {
        subscription = response.stream.timeout(WebDavCacheManager._stallTimeout).listen(
          (chunk) {
            // 别在这里调 sink.flush()：它会把 sink 绑住直到前面的数据写完，
            // 这期间再 add 会抛异常，整个下载就废了。数据来一块写一块，不用额外落盘。
            try {
              sink.add(chunk);
            } catch (_) {
              // 兜底：句柄已经关了就停掉这一路，按中断处理，不让异常漏到外面。
              streamFailed = true;
              unawaited(subscription?.cancel());
              if (!streamEnded.isCompleted) streamEnded.complete();
              return;
            }
            received += chunk.length;
            // 服务器没给大小（预检按 0 算）或另有大文件在写时，20 秒前算出来的
            // 剩余空间可能已经不对：下载途中每 spaceCheckEvery 字节复查一次，
            // 不够就把任务停下（残片保留，下次续传），而不是写到磁盘满才报错。
            job.sinceSpaceCheck += chunk.length;
            if (job.sinceSpaceCheck >= WebDavCacheManager.spaceCheckEvery && job.abortReason == null) {
              job.sinceSpaceCheck = 0;
              final sub = subscription;
              StorageSpace.freeBytes().then((free) {
                // 复查晚到（这一集已经下完/转正）：不归这次下载管了，别再动 job。
                if (finished) return;
                if (free == null || free >= WebDavCacheManager.minFreeReserveBytes) return;
                if (job.abortReason != null) return;
                LogUtils.logw('WEBDAV', 'low storage during download: free=$free, pause ${entry.name}');
                if (job.manual && !job.storageWarned) {
                  job.storageWarned = true;
                  try {
                    WebDavCacheManager.onStorageLow?.call();
                  } catch (e) {
                    LogUtils.loge('WEBDAV', 'storage low callback failed: $e');
                  }
                }
                job.abort(_AbortReason.interrupted);
                unawaited(sub?.cancel());
                if (!streamEnded.isCompleted) streamEnded.complete();
              }, onError: (Object e) {
                // 磁盘空间查询失败不能变成未捕获异步异常；跳过本次复查即可，
                // 下载主流程另有长度/截断校验兜底。
                LogUtils.logw('WEBDAV', 'freeBytes recheck failed: $e');
              });
            }
          },
          onError: (Object e) {
            streamFailed = true;
            if (!streamEnded.isCompleted) streamEnded.complete();
          },
          onDone: () {
            if (!streamEnded.isCompleted) streamEnded.complete();
          },
          cancelOnError: true,
        );
        await streamEnded.future;
      } finally {
        // 先停订阅、再关句柄。顺序反过来的话，关句柄期间还会有一两块数据到达。
        await subscription?.cancel();
        try {
          await sink.close();
        } catch (e) {
          LogUtils.loge('WEBDAV', 'close ${entry.name} failed: $e');
        }
      }

      final reason = job.abortReason;
      if (reason != null) {
        // 取消/中断前其实已经收完整（CI 慢机器上取消和转正的竞态）：转正它，
        // 下次直接算已缓存，不用重传。
        if (expected != null && expected > 0 && received == expected) {
          // 清缓存/删书已经把目录或残片删掉时绝不能转正：那会把刚删掉的文件
          // 写回来（目录没了 rename 也只会抛错）。
          if (await target.parent.exists() && await part.exists()) {
            await _promote(part, target);
          }
        }
        return _resultOf(reason, _FileResult.interrupted);
      }
      if (streamFailed) return _FileResult.interrupted;
      // 正文比声明的短：连接中途断了，留着残片下次续传。
      final truncated = declared != null && declared >= 0 && received != offset + declared;
      if (truncated) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} truncated: got $received, expected ${offset + declared}');
        return _FileResult.interrupted;
      }

      final size = await part.length();
      if (size == 0) {
        await _deletePart(part);
        return _FileResult.failed;
      }
      // 206 允许服务器只回请求范围的子集：没下到 Content-Range 声明的文件末尾
      // 就不算传完，绝不能转正，留着残片下次从断点接着续传。
      if (rangeTotal != null && rangeTotal > 0 && size != rangeTotal) {
        LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} incomplete: got $size, range total $rangeTotal');
        return _FileResult.interrupted;
      }
      // `Content-Range: .../*` 没有总长，又没有目录大小：无法证明文件完整。
      if (response.statusCode == 206 && rangeTotal == null && expectedSize == null) {
        LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} 206 without total; cannot verify completeness');
        return _FileResult.interrupted;
      }
      if (expectedSize != null && size != expectedSize) {
        if (response.statusCode == 206) {
          // 断点拼出来的长度和目录/服务器文件对不上：不能转正。
          LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} 206 size $size != expected $expectedSize, keep part');
          if (size > expectedSize) await _deletePart(part);
          return _FileResult.interrupted;
        }
        if (declared == null) {
          // 正文没报长度、又和列目录时登记的大小对不上：没法确认传完没有。
          LogUtils.loge('WEBDAV', 'GET ${entry.hrefPath} size mismatch: got $size, expected $expectedSize');
          if (size > expectedSize) await _deletePart(part);
          return _FileResult.failed;
        }
        // 200 整份：正文按它自己声明的长度收全了，只是和列目录时登记的不一样：以正文为准。
        LogUtils.logw('WEBDAV', 'GET ${entry.hrefPath} size $size differs from listed $expectedSize');
      }
      await _promote(part, target);
      return _FileResult.ok;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'download ${entry.name} failed: $e');
      return _resultOf(job.abortReason, _isNetworkError(e) ? _FileResult.interrupted : _FileResult.failed);
    } finally {
      finished = true;
      job._abortListeners.remove(onAbort);
    }
  }
}
