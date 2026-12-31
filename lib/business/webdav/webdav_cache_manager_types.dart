part of 'webdav_cache_manager.dart';

/// 缓存进度事件：每缓存完一个文件发一次，整个任务结束时 [finished] 为 true。
class WebDavCacheEvent {
  final String bookPath;
  final int done;
  final int total;
  final bool finished;

  /// 这个任务里下不下来、被跳过的文件个数（服务器上没了、没权限）。
  final int failed;

  /// 任务所属书库（服务器/根路径/账号）。两台服务器同路径的书不能互相
  /// 点亮缓存进度；旧调用方不传时为空。
  final String scopeKey;

  const WebDavCacheEvent({
    required this.bookPath,
    required this.done,
    required this.total,
    required this.finished,
    this.failed = 0,
    this.scopeKey = '',
  });
}

/// 缓存完整性判定结果的原因。
enum CacheCompletenessReason {
  complete,

  /// 期望路径集合为空：无法证明整本缓存。
  emptyExpected,

  /// 旧版清单没有总数，或总数未知。
  missingTotal,

  /// 期望数量与总数不一致（如 expected=10/total=100）。
  countMismatch,

  /// 期望集合里有重复路径。
  duplicatePaths,

  /// 有期望路径在本地不存在。
  missingFiles,

  /// 有文件是 0 字节（旧 bug/磁盘异常留下的空文件）。
  emptyFiles,
}

/// 缓存完整性判定：Manifest、启动恢复、缓存列表、详情页共用同一套规则。
class CacheCompleteness {
  const CacheCompleteness({
    required this.complete,
    required this.reason,
    required this.expectedPaths,
    required this.total,
  });

  final bool complete;
  final CacheCompletenessReason reason;

  /// 去重后的期望路径。
  final List<String> expectedPaths;
  final int? total;
}

/// 纯函数：expected 非空、无重复、数量 == total、所有路径存在且非零长度才算完整。
///
/// [present] 是「实际存在的文件 → 字节数」；0 字节按不存在处理。
CacheCompleteness evaluateCacheCompleteness(
  List<String> expected,
  int? total,
  Map<String, int> present,
) {
  final paths = <String>[];
  var duplicates = false;
  final seen = <String>{};
  for (final path in expected) {
    if (path.isEmpty) continue;
    if (!seen.add(path)) duplicates = true;
    paths.add(path);
  }
  if (paths.isEmpty) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.emptyExpected,
      expectedPaths: const <String>[],
      total: total,
    );
  }
  if (duplicates) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.duplicatePaths,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  if (total == null) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.missingTotal,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  if (seen.length != total) {
    return CacheCompleteness(
      complete: false,
      reason: CacheCompletenessReason.countMismatch,
      expectedPaths: seen.toList(),
      total: total,
    );
  }
  for (final path in seen) {
    final size = present[path];
    if (size == null) {
      return CacheCompleteness(
        complete: false,
        reason: CacheCompletenessReason.missingFiles,
        expectedPaths: seen.toList(),
        total: total,
      );
    }
    if (size <= 0) {
      return CacheCompleteness(
        complete: false,
        reason: CacheCompletenessReason.emptyFiles,
        expectedPaths: seen.toList(),
        total: total,
      );
    }
  }
  return CacheCompleteness(
    complete: true,
    reason: CacheCompletenessReason.complete,
    expectedPaths: seen.toList(),
    total: total,
  );
}

/// 缓存文件版本状态：只有 [valid] 能证明还是服务器上那份；[unknown] 在线不算有效。
enum CacheFileVersionState { valid, stale, unknown, invalid }

/// 断点残片与当前服务器版本的匹配状态。
enum PartVersionState { match, restart, unknown }

/// 一本书的缓存情况。
class WebDavCacheSummary {
  const WebDavCacheSummary({
    required this.cached,
    required this.total,
    this.partialBytes = 0,
    this.complete,
  });

  /// 已经缓存完整的文件数。
  final int cached;

  /// 整本书的文件数；清单里没记过（旧版缓存）时为 null。
  final int? total;

  final int partialBytes;

  /// 清单里记了「这本书应该有哪些文件」时，按路径集合算出的完整性。
  /// null 表示旧版清单没有期望集合，只能退回按数量判断。
  final bool? complete;

  bool get isComplete => complete ?? (total != null && cached >= total!);
}

/// 下载任务为什么还没在传。
enum WebDavDownloadWait {
  /// 正在传。
  none,

  /// 排在别的任务后面。
  turn,

  /// 「仅自动在 Wi-Fi 下缓存」开着，现在是移动网络：回到 Wi-Fi 再接着传。
  wifi,

  /// 现在没有网络：联网后接着传。
  network,
}

/// 下载进度快照。
class WebDavDownloadProgress {
  final String bookPath;
  final String bookName;
  final int done;
  final int total;

  /// 没在传的原因；正在传或者马上轮到时为 [WebDavDownloadWait.none]。
  final WebDavDownloadWait waiting;

  const WebDavDownloadProgress({
    required this.bookPath,
    required this.bookName,
    required this.done,
    required this.total,
    this.waiting = WebDavDownloadWait.none,
  });

  bool get isWaiting => waiting != WebDavDownloadWait.none;
}

/// 一本已缓存的书（缓存管理页用）。
class WebDavCachedBook {
  final String bookPath;
  final String bookName;
  final String dirPath;

  /// 这份缓存属于哪个书库（scopeKey）；旧版平铺、还没迁移的为 null。
  final String? scopeKey;

  /// 已经缓存完整的文件数。
  final int fileCount;

  /// 已经缓存完整的文件一共占多少字节。
  final int totalBytes;

  /// 没传完的残片占多少字节（下载中途取消、断网留下的）。
  final int partialBytes;

  /// 整本书的文件数；清单里没记过时为 null。
  final int? total;

  /// 按清单里记录的期望文件集合算出的完整性；旧版清单为 null。
  final bool? complete;

  /// 整本都在本地了。
  bool get isComplete => complete ?? (total != null && fileCount >= total!);

  const WebDavCachedBook({
    required this.bookPath,
    required this.bookName,
    required this.dirPath,
    required this.fileCount,
    required this.totalBytes,
    this.scopeKey,
    this.partialBytes = 0,
    this.total,
    this.complete,
  });
}

enum _AbortReason { cancelled, interrupted }

enum _FileResult { ok, cancelled, interrupted, failed, failedMissing }

enum _RunOutcome { done, cancelled, interrupted }

class _DownloadJob {
  _DownloadJob({
    required this.config,
    required this.scopeKey,
    required this.bookPath,
    required this.bookName,
    required List<WebDavEntry> files,
    required this.manual,
    required this.priorityStartIndex,
    this.authoritative = true,
    this.playbackRecovery = false,
  }) : files = List<WebDavEntry>.unmodifiable(files);

  WebDavConfig config;

  /// 这份配置对应的书库隔离键（服务器/根路径/账号）：缓存目录、队列去重、
  /// 进度记录都按它区分，两台服务器同路径的书互不串扰。
  final String scopeKey;

  final String bookPath;
  String bookName;
  List<WebDavEntry> files;

  /// 队列去重、进度记录用的复合键。
  String get key => '$scopeKey|$bookPath';

  /// 用户在界面上点的（不受「自动缓存」「仅 Wi-Fi」限制）。
  bool manual;

  /// 清单是不是权威的（完整目录）。离线子集/截断列表不能写成完整 expected/total。
  bool authoritative;

  /// 这个下标之后的文件先下：听完当前这集时下一集大概率已经就绪。
  int priorityStartIndex;

  /// 这一轮运行「已经停了」的信号。每一轮开始时换新的（[beginRun]）：中断重试后
  /// 任务对象会再跑一轮，删除流程等的是当前这一轮，不是上一轮早已完成的旧信号。
  Completer<void> _settled = Completer<void>();

  Completer<void> get settled => _settled;

  /// 开始一轮新的运行：上一轮的完成信号作废。
  void beginRun() => _settled = Completer<void>();

  /// 中止请求。记在任务对象上而不是按书名记：取消后马上重新加进来的新任务
  /// 不该被旧任务的取消标记误伤。
  _AbortReason? abortReason;

  final List<void Function()> _abortListeners = [];

  /// 自动缓存只预取当前集之后的几集；null = 整本（手动缓存/文件夹视图）。
  int? autoAhead;

  /// 这一轮额外要重下的过期路径（服务器原地换了内容）：自动窗口通常从
  /// 当前集之后开始，但过期的是当前集时也必须把它包含进来。
  final Set<String> refreshPaths = <String>{};

  /// 手动缓存最多往后覆盖多少集；null = 到最后一集。
  /// 已经缓存/已经听过的集由调用方给的起点排除，这里只限制范围。
  int? manualLimit;

  /// 手动缓存逐集选择：只下这些相对路径（整本书 files 仍保留作权威清单）。
  /// null = 不按逐集筛选（整本或按起点+limit）。
  Set<String>? manualSelection;

  /// 播放恢复（直连装载失败后的兜底）：只下用户正等着出声的那一集。
  /// 受「仅 Wi-Fi / 低电量」约束，但不受「自动缓存」总开关影响。
  bool playbackRecovery;

  /// 用户正在等这一集：下一次循环先把这一集下完，再按原顺序继续。
  /// 直连兜底撞上同一个书的长任务时用它插队，而不是把整段范围挪过来。
  String? urgentRelPath;

  /// 本轮的下载循环已经走完：之后才并进来的插队请求没人消费，只能再补一轮。
  bool urgentLoopDone = false;

  /// 自动预取请求撞上本任务（手动范围/恢复任务还在跑）时先记下来：
  /// 等本任务跑完再补排一队。否则播放推进触发的预取会被整个吞掉，
  /// 手动范围之外的那一集永远等不到缓存。
  int? pendingAutoStart;
  int? pendingAutoAhead;

  /// 运行期间又并进来了新文件/新起点：这一轮结束后再补一轮。
  bool needsAnotherPass = false;

  /// 已经就「空间不足」提示过用户（手动任务只提示一次）。
  bool storageWarned = false;

  /// 上次复查剩余空间后已经写了多少字节。
  int sinceSpaceCheck = 0;

  /// 断断续续被打断了几次（连续没有进展才算）。次数太多就不再自动重试。
  int interruptions = 0;

  /// 上次挂起是因为磁盘不足（区别于断网等被动打断：不烧打断重试预算）。
  bool storageDeferred = false;

  /// 磁盘不足挂起过几次：给个宽松上限，一直没空间就按原样收场。
  int storageDeferrals = 0;

  /// 最早什么时候可以再试（重试退避）。
  DateTime? notBefore;

  /// 这次运行里下不下来的文件数。
  int failedFiles = 0;

  bool get isCancelled => abortReason == _AbortReason.cancelled;

  void abort(_AbortReason reason) {
    // cancelled（用户取消/删除）优先级最高：被动打断（断网/节能/磁盘不足）先到
    // 时，用户随后的取消仍要生效——否则任务按 interrupted 退避重排，刚删掉的书
    // 会被队列里的任务「复活」。反过来 cancelled 一经设定不被任何被动理由覆盖。
    if (abortReason == _AbortReason.cancelled) return;
    if (abortReason != null && reason != _AbortReason.cancelled) return;
    abortReason = reason;
    for (final listener in List<void Function()>.of(_abortListeners)) {
      try {
        listener();
      } catch (e) {
        LogUtils.loge('WEBDAV', 'abort listener failed: $e');
      }
    }
  }
}

/// 一次目录扫描的结果。
class _Scan {
  const _Scan(this.files, this.partialBytes);

  /// 相对路径 → 字节数，只含缓存完整的文件。
  final Map<String, int> files;

  /// 残片（`.part`）一共占多少字节。
  final int partialBytes;
}

/// 边播边缓存的旁路写盘器：把播放流里已经收到的字节按顺序写进
/// `<文件>.streampart`，收满整份后交给 [WebDavCacheManager] 转正并写清单。
///
/// 不额外发请求，所以不会重复耗流量。只拼「从 0 开始连续」的数据：用户
/// 拖动跳段、同一集已有手动任务、或本地已经有这一集时直接放弃，不留残片。
class WebDavStreamCacheWriter {
  WebDavStreamCacheWriter._(
    this._config,
    this._bookPath,
    this._bookName,
    this._entry,
    this._scopeKey,
  ) : _expected = _entry.contentLength!;

  final WebDavConfig _config;
  final String _bookPath;
  final String _bookName;
  final WebDavEntry _entry;
  final String _scopeKey;
  final int _expected;

  String get _relPath => _entry.relPathUnder(_bookPath);

  /// 已经接收（排进写队列）到文件末尾的偏移。同步维护：播放器可能连着送
  /// 几块数据，不能等上一块写完再算偏移，否则会被误判成跳段。
  int _acceptedEnd = 0;
  int _written = 0;

  /// 已接收但还没落盘的字节：写盘跟不上网络时不能无限攒在内存里。
  int _pendingBytes = 0;
  static const int _maxPendingBytes = 32 * 1024 * 1024;

  /// 大文件边播边缓存时定期复查磁盘剩余：不能只在开头看一眼。
  int _sinceSpaceCheck = 0;
  static const int _spaceCheckEvery = 64 * 1024 * 1024;

  RandomAccessFile? _file;
  File? _part;
  Future<void> _chain = Future<void>.value();
  bool _dead = false;
  bool _finished = false;

  /// 本实例是否已经开写（首窗建新文件；后续窗口 pause 后续写，不再删重建）。
  bool _partStarted = false;

  /// 播放流送来一块数据（绝对偏移 + 字节）。同步返回，写盘按顺序排队。
  void accept(int offset, List<int> bytes) {
    if (_dead || _finished || bytes.isEmpty) return;
    if (offset > _acceptedEnd) {
      // 跳段（用户拖动/播放器跳读）：拼不出完整文件，直接放弃这一集。
      _dead = true;
      unawaited(_discard());
      return;
    }
    if (offset + bytes.length <= _acceptedEnd) return;
    final chunk = offset < _acceptedEnd ? bytes.sublist(_acceptedEnd - offset) : bytes;
    _acceptedEnd += chunk.length;
    _pendingBytes += chunk.length;
    if (_pendingBytes > _maxPendingBytes) {
      // 磁盘明显跟不上：别把整集攒在内存里，放弃这一集的旁路缓存。
      _dead = true;
      unawaited(_discard());
      return;
    }
    _chain = _chain.then((_) => _write(chunk)).catchError((Object e) {
      LogUtils.loge('WEBDAV', 'stream cache write failed: $e');
      _dead = true;
      return _discard();
    });
  }

  /// 一个窗口的流结束：关掉句柄，下个窗口再以追加方式接着写。
  Future<void> pause() async {
    try {
      await _chain;
    } catch (_) {}
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
  }

  Future<void> _write(List<int> chunk) async {
    if (_dead || _finished) return;
    if (_file == null) {
      final dir = await WebDavCacheManager._bookDir(_bookPath, scopeKey: _scopeKey);
      // 首窗开文件要跨好几个 await：期间可能已被丢弃（删除缓存/跳段/超内存）。
      // 不复查的话，_write 会把刚删掉的目录重建回来，被删的书就此「复活」。
      if (_dead) return;
      if (!await dir.exists()) await dir.create(recursive: true);
      if (_dead) return;
      if (!WebDavCacheManager._streamCacheAllowed(_bookPath, _scopeKey, _relPath)) {
        _dead = true;
        return;
      }
      final target = File(WebDavCacheManager.localFilePath(dir, _relPath));
      if (await target.exists()) {
        // 0 字节是旧 bug/磁盘异常留下的空档（_scan 不算它缓存）：删掉让这份流重写。
        if (await target.length() > 0) {
          _dead = true;
          return;
        }
        try {
          await target.delete();
        } catch (_) {
          _dead = true;
          return;
        }
        if (_dead) return;
      }
      if (_dead) return;
      // 大文件边播边缓存也要先看空间：别播到一半把磁盘写满。
      final free = await StorageSpace.freeBytes();
      if (_dead) return;
      if (free != null && free < _expected + WebDavCacheManager.minFreeReserveBytes) {
        _dead = true;
        return;
      }
      final part = File('${target.path}${WebDavCacheManager._streamPartSuffix}');
      if (_partStarted) {
        // 后续窗口续写：保留已写数据，追加打开并把计数对齐到已有长度。
        // ❗旧实现这里删掉重建+计数归零——8MB 窗口一切换就把前面写的全丢了，
        // >8MB 的集永远凑不满 _expected、永不转正。
        _written = await part.exists() ? await part.length() : 0;
      } else {
        await WebDavCacheManager._cleanupStaleStreamParts(
          dir,
          keepPath: part.path,
          scopeKey: _scopeKey,
          bookPath: _bookPath,
        );
        if (_dead) return;
        if (await part.exists()) await part.delete();
        await part.create(recursive: true);
        if (_dead) return;
        _written = 0;
        _partStarted = true;
      }
      _part = part;
      _file = await part.open(mode: FileMode.append);
      if (_dead) {
        // 句柄已开才发现被丢弃：自己收掉，外部的清理可能已经跑过。
        final f = _file;
        _file = null;
        try {
          await f?.close();
        } catch (_) {}
        return;
      }
    }
    await _file!.writeFrom(chunk);
    // 写盘期间被丢弃：别再更新计数/收尾转正，句柄和残片交给清理。
    if (_dead) return;
    _written += chunk.length;
    _pendingBytes -= chunk.length;
    // 大文件写了几十 MB 后复查一次剩余空间：写满磁盘会把缓存和 App 一起卡死。
    _sinceSpaceCheck += chunk.length;
    if (_sinceSpaceCheck >= _spaceCheckEvery) {
      _sinceSpaceCheck = 0;
      final free = await StorageSpace.freeBytes();
      if (free != null && free < WebDavCacheManager.minFreeReserveBytes) {
        await _discard();
        return;
      }
    }
    if (_written < _expected) return;
    _finished = true;
    // 这里不能 await pause()：pause 等的是包含本次 _write 的 _chain，会死锁。
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
    await WebDavCacheManager._adoptStreamedFile(
      config: _config,
      bookPath: _bookPath,
      bookName: _bookName,
      entry: _entry,
      scopeKey: _scopeKey,
    );
  }

  void _unregister() {
    // 只注销自己：换队列时 streamWriter() 会先停掉旧写盘器再登记新的，
    // 旧写盘器的异步 _discard 晚到一步，不能把新写盘器从注册表里抹掉——
    // 否则删除缓存时 discardStreamWriter 找不到它，新写盘器下个窗口会把
    // 刚删掉的目录重建回来。
    final key = (scope: _scopeKey, book: _bookPath, rel: _relPath);
    if (identical(WebDavCacheManager._streamWriters[key], this)) {
      WebDavCacheManager._streamWriters.remove(key);
    }
  }

  Future<void> _cleanupForDiscard() async {
    final file = _file;
    _file = null;
    if (file != null) {
      try {
        await file.close();
      } catch (_) {}
    }
    final part = _part;
    _part = null;
    if (part != null) {
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
    }
  }

  /// 内部/同步路径的丢弃（跳段、超内存、写盘失败）：不排在写盘链上，
  /// 在途 _write 会在各 await 点看到 _dead 提前退出。
  Future<void> _discard() async {
    _dead = true;
    _unregister();
    await _cleanupForDiscard();
  }

  /// 外部停写盘器（删除缓存/清空/换代）：先把在途 _write 等到收尾再清理。
  /// 不等的话，正在首窗开文件的 _write 会在目录被删之后把目录重建回来，
  /// 刚删掉的书/缓存就此「复活」。_dead 已置位，在途与排队的 _write 都会提前退出。
  Future<void> _discardQuiesced() async {
    _dead = true;
    _unregister();
    try {
      await _chain;
    } catch (_) {}
    await _cleanupForDiscard();
  }
}
