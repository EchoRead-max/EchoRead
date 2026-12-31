part of 'baidu_cache_manager.dart';

enum _SegStatus { ok, abort, unsupportedRange, failed }

class _SegmentedDownloadState {
  _SegmentedDownloadState({required this.dlink, required this.entry});

  String? dlink;
  final BaiduEntry entry;

  /// 重新解析 dlink 的次数。**按实际发生的重新解析次数计**，不是按 403
  /// 响应数计：三个分段可能同时拿到同一个过期 dlink 的 403，按响应数计会把
  /// 预算一次打满（一次过期就当成三次），整集直接失败。
  int reResolves = 0;

  /// 已经解析过一次 dlink：首次解析不占「重新解析」预算。
  bool resolvedOnce = false;

  /// 并发分段共享同一次解析：一次 dlink 过期只打一次 API、只计一次预算。
  Future<String?>? resolving;
}

/// 大文件多连接分块下载分组（同一 library 的 extension）。
extension _BaiduCacheChunked on BaiduCacheManager {
  /// 多连接分块下载：把大文件拆成 [chunkedDownloadParts] 个闭区间并发写入 `.part.segN`。
  /// 每个段独立支持断点续传（按段文件当前长度算 `Range` 起点）与 429/5xx/断流退避；
  /// 全部段凑齐后按顺序拼接进 `.part`，后续 md5 / 代数 / rename / manifest 完全复用主流程。
  ///
  /// 返回：
  /// - `true`：`.part` 已拼好且大小等于 `entry.size`；
  /// - `false`：失败/取消/限流（`lastFailure` 已设置），调用方直接返回 false；
  /// - `null`：服务器不支持 Range（返回 200），已清理段文件，调用方回退单流。
  Future<bool?> _downloadChunkedToPart(
    BaiduEntry entry, {
    required File part,
    required File partMeta,
    required String dlinkKey,
    String? initialDlink,
    required _ManualTask? task,
  }) async {
    final ranges = BaiduCacheManager.chunkRangesFor(entry.size);
    if (ranges.length < 2) return null;
    final segFiles = <File>[
      for (var i = 0; i < ranges.length; i++) File('${part.path}.seg$i'),
    ];
    final clients = List<http.Client>.generate(
      ranges.length,
      (_) => BaiduCacheManager.clientFactory(),
    );
    if (task != null) {
      task.extraActiveClients
        ..clear()
        ..addAll(clients);
    }
    final state = _SegmentedDownloadState(dlink: initialDlink, entry: entry);
    // 外面已经给了可用 dlink：说明这一轮不需要再解析一次，也不占重新解析预算。
    state.resolvedOnce = initialDlink != null && initialDlink.isNotEmpty;
    bool abortCheck() {
      if (task != null) {
        if (_manualAlive(task)) return false;
        lastFailure = BaiduCacheFailure.cancelled;
        return true;
      }
      if (!WebDavNetwork.allowsAutoDownload()) {
        lastFailure = BaiduCacheFailure.network;
        return true;
      }
      return false;
    }

    try {
      final results = await Future.wait(<Future<_SegStatus>>[
        for (var i = 0; i < ranges.length; i++)
          _downloadOneSegment(
            entry: entry,
            range: ranges[i],
            segFile: segFiles[i],
            client: clients[i],
            state: state,
            dlinkKey: dlinkKey,
            abortCheck: abortCheck,
          ),
      ]);

      if (results.contains(_SegStatus.unsupportedRange)) {
        for (final f in segFiles) {
          try {
            if (await f.exists()) await f.delete();
          } catch (_) {}
        }
        return null;
      }
      if (results.any((r) => r != _SegStatus.ok)) {
        // 段残片保留在 .part.segN，下次重试按段内偏移续传（与 .part 保留残片同口径）。
        if (lastFailure == BaiduCacheFailure.none) {
          lastFailure = BaiduCacheFailure.network;
        }
        return false;
      }

      // 拼接进 .part（FileMode.write 截断旧残片，防混字节）；meta 先落盘以便崩溃续传识别。
      await partMeta.writeAsString(
        BaiduCacheManager._partIdentity(entry),
        flush: true,
      );
      final sink = part.openWrite(mode: FileMode.write);
      try {
        for (final seg in segFiles) {
          await sink.addStream(seg.openRead());
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (await part.length() != entry.size) {
        lastFailure = BaiduCacheFailure.unknown;
        LogUtils.loge('BAIDU', 'cache ${entry.name} 分段合并后大小不符');
        // 合并出来的大小就不对：这份 part 与各段都是坏字节的来源，全部作废，
        // 否则下次重试会复用满长度的段文件，拼出同样大小的坏文件，永远失败。
        try {
          if (await part.exists()) await part.delete();
          if (await partMeta.exists()) await partMeta.delete();
        } catch (_) {}
        await BaiduCacheManager._deleteChunkSegments(part);
        return false;
      }
      for (final seg in segFiles) {
        try {
          if (await seg.exists()) await seg.delete();
        } catch (_) {}
      }
      return true;
    } finally {
      for (final c in clients) {
        try {
          c.close();
        } catch (_) {}
      }
      if (task != null) task.extraActiveClients.clear();
    }
  }

  /// 解析（或重新解析）dlink：三个分段共享同一次解析。
  ///
  /// 共享的意义有两点：① 一次 dlink 过期只打一次 API；② 「重新解析」预算按
  /// **实际发生的重新解析次数**计——若按 403 响应数计，三个分段同时收到同一个
  /// 过期 dlink 的 403 就会把预算一次打满，整集直接失败。
  ///
  /// 返回 null 表示解析失败或预算耗尽（[lastFailure] 已设置）。
  Future<String?> _resolveSegmentDlink(
    _SegmentedDownloadState state,
    BaiduEntry entry,
    String dlinkKey,
  ) {
    final pending = state.resolving;
    if (pending != null) return pending;
    final future = _resolveDlinkOnce(entry, dlinkKey, state);
    state.resolving = future;
    return future.whenComplete(() {
      if (identical(state.resolving, future)) state.resolving = null;
    });
  }

  /// 真正发起一次 dlink 解析，并维护「重新解析」预算。
  Future<String?> _resolveDlinkOnce(
    BaiduEntry entry,
    String dlinkKey,
    _SegmentedDownloadState state,
  ) async {
    try {
      final dlink = await _resolveDlink(entry.fsId);
      state.dlink = dlink;
      _activeDlinks[dlinkKey] = dlink;
      if (state.resolvedOnce) {
        state.reResolves++;
        if (state.reResolves > 2) {
          lastFailure = BaiduCacheFailure.network;
          LogUtils.loge('BAIDU', 'cache ${entry.name} dlink 反复失效');
          return null;
        }
      } else {
        state.resolvedOnce = true;
      }
      return dlink;
    } on BaiduAuthRequired {
      rethrow;
    } catch (e) {
      lastFailure = BaiduCacheFailure.network;
      LogUtils.logw(
        'BAIDU',
        'cache ${entry.name} dlink 解析失败: ${e.runtimeType}',
      );
      return null;
    }
  }

  /// 单个字节闭区间 [start, end] 的下载（含重定向 dlink 失效重解析、退避与段内断点续传）。
  /// 永不向外抛异常，保证 [Future.wait] 等全部段收尾后才清理客户端，不会留孤儿写流。
  Future<_SegStatus> _downloadOneSegment({
    required BaiduEntry entry,
    required ({int start, int end}) range,
    required File segFile,
    required http.Client client,
    required _SegmentedDownloadState state,
    required String dlinkKey,
    required bool Function() abortCheck,
  }) async {
    final segStart = range.start;
    final segEnd = range.end;
    final segLength = segEnd - segStart + 1;
    var failures = 0;
    var stalls = 0;
    try {
      while (true) {
        if (abortCheck()) return _SegStatus.abort;
        var existing = 0;
        if (await segFile.exists()) {
          existing = await segFile.length();
        }
        if (existing > segLength) {
          try {
            await segFile.delete();
          } catch (_) {}
          existing = 0;
        }
        if (existing == segLength) return _SegStatus.ok;

        final from = segStart + existing;
        final cached = state.dlink;
        final String dlink;
        if (cached == null || cached.isEmpty) {
          final fresh = await _resolveSegmentDlink(state, entry, dlinkKey);
          if (fresh == null || fresh.isEmpty) return _SegStatus.failed;
          dlink = fresh;
        } else {
          dlink = cached;
        }

        http.StreamedResponse response;
        try {
          response = await BaiduHttp.sendWithRedirects(
            client,
            Uri.parse(dlink),
            range: 'bytes=$from-$segEnd',
          );
        } on BaiduAuthRequired {
          lastFailure = BaiduCacheFailure.authExpired;
          return _SegStatus.failed;
        } catch (e) {
          if (abortCheck()) return _SegStatus.abort;
          if (!BaiduCacheManager._isTransientDownloadError(e)) {
            lastFailure = BaiduCacheFailure.unknown;
            return _SegStatus.failed;
          }
          failures++;
          if (failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(failures);
          continue;
        }

        if (response.statusCode == 429 || response.statusCode >= 500) {
          await response.stream.drain<void>().catchError((_) {});
          if (abortCheck()) return _SegStatus.abort;
          failures++;
          if (failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(failures);
          continue;
        }
        if (response.statusCode == 403 || response.statusCode == 410) {
          await response.stream.drain<void>().catchError((_) {});
          if (abortCheck()) return _SegStatus.abort;
          // 只作废这份失效的 dlink，不在这里计数：三个分段可能同时收到同一个
          // 过期 dlink 的 403，按响应数计会把「重新解析」预算一次打满。
          // 真正的计数放在 [_resolveDlinkOnce]：按实际发生的重新解析次数算。
          if (state.dlink == dlink) {
            state.dlink = null;
            _activeDlinks.remove(dlinkKey);
          }
          continue;
        }
        if (response.statusCode == 416) {
          await response.stream.drain<void>().catchError((_) {});
          try {
            if (await segFile.exists()) await segFile.delete();
          } catch (_) {}
          failures++;
          if (failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(failures);
          continue;
        }
        if (response.statusCode == 200) {
          // 节点忽略 Range：不支持分段，通知主流程回退单流。
          await response.stream.drain<void>().catchError((_) {});
          return _SegStatus.unsupportedRange;
        }
        if (response.statusCode != 206) {
          await response.stream.drain<void>().catchError((_) {});
          lastFailure = BaiduCacheFailure.network;
          return _SegStatus.failed;
        }
        final contentRange = response.headers['content-range'];
        final match = contentRange == null
            ? null
            : RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$')
                  .firstMatch(contentRange.trim());
        final respStart = match == null
            ? -1
            : (int.tryParse(match.group(1)!) ?? -1);
        final respEnd = match == null
            ? -1
            : (int.tryParse(match.group(2)!) ?? -1);
        final totalText = match?.group(3);
        final total = totalText == null || totalText == '*'
            ? null
            : int.tryParse(totalText);
        final ct = (response.headers['content-type'] ?? '').toLowerCase();
        if (ct.contains('text/html') || ct.contains('application/xhtml')) {
          await response.stream.drain<void>().catchError((_) {});
          lastFailure = BaiduCacheFailure.network;
          return _SegStatus.failed;
        }
        if (respStart != from ||
            respEnd != segEnd ||
            (total != null && total != entry.size)) {
          await response.stream.drain<void>().catchError((_) {});
          try {
            if (await segFile.exists()) await segFile.delete();
          } catch (_) {}
          failures++;
          if (failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(failures);
          continue;
        }

        final sink = segFile.openWrite(
          mode: existing > 0 ? FileMode.append : FileMode.write,
        );
        var written = existing;
        var fatalError = false;
        var cancelled = false;
        try {
          final guarded = response.stream.timeout(
            const Duration(seconds: 60),
            onTimeout: (s) {
              s.addError(TimeoutException('分段下载停滞'));
              s.close();
            },
          );
          await for (final chunk in guarded) {
            if (abortCheck()) {
              cancelled = true;
              break;
            }
            // 服务器偶发多发尾部字节时只取本段需要的部分，防污染相邻段区间。
            final remaining = segLength - written;
            if (remaining <= 0) break;
            if (chunk.length <= remaining) {
              sink.add(chunk);
              written += chunk.length;
            } else {
              sink.add(chunk.sublist(0, remaining));
              written += remaining;
            }
          }
          await sink.flush();
        } catch (e) {
          if (abortCheck()) {
            cancelled = true;
          } else if (!BaiduCacheManager._isTransientDownloadError(e)) {
            fatalError = true;
            lastFailure = BaiduCacheFailure.network;
          }
        } finally {
          try {
            await sink.close();
          } catch (_) {}
        }
        if (fatalError) return _SegStatus.failed;
        if (cancelled || abortCheck()) return _SegStatus.abort;

        final afterLen = await segFile.length();
        if (afterLen > segLength) {
          try {
            await segFile.delete();
          } catch (_) {}
          failures++;
          if (failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(failures);
          continue;
        }
        if (afterLen == segLength) return _SegStatus.ok;
        if (afterLen == existing) {
          stalls++;
          failures++;
          if (stalls >= BaiduCacheManager._maxNoProgressRequests ||
              failures > BaiduCacheManager.downloadRetryDelays.length) {
            lastFailure = BaiduCacheFailure.network;
            return _SegStatus.failed;
          }
          await BaiduCacheManager._downloadBackoff(stalls);
        } else {
          failures = 0;
          stalls = 0;
        }
      }
    } on BaiduAuthRequired {
      lastFailure = BaiduCacheFailure.authExpired;
      return _SegStatus.failed;
    } catch (e) {
      if (abortCheck()) return _SegStatus.abort;
      LogUtils.loge('BAIDU', 'segment download failed: ${e.runtimeType}');
      lastFailure =
          e is SocketException ||
              e is TimeoutException ||
              e is http.ClientException
          ? BaiduCacheFailure.network
          : BaiduCacheFailure.unknown;
      return _SegStatus.failed;
    }
  }
}
