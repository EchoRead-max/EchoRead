import 'dart:async';

/// 一条百度 dlink 的内存缓存记录。
class BaiduDlinkEntry {
  const BaiduDlinkEntry({
    required this.url,
    required this.fetchedAtMs,
    required this.expiresAtMs,
  });

  final String url;
  final int fetchedAtMs;
  final int expiresAtMs;
}

/// 百度下载直链（dlink）共享缓存：过期预判 + 单飞合并 + 支持下一集预解析。
///
/// 参考聆云（nxdwjsj/audiobook-app）的思路：切集前预解析 URL 并缓存，播放前
/// 若剩余有效期不足安全余量（默认 2 分钟）就提前刷新，避免 ExoPlayer/AVPlayer
/// 在切集首帧时同步等 `filemetas` 网络往返，也避免拿过期直链硬等一次 403。
///
/// 有效期估算：
/// * URL query 显式带 `expires` / `expire` 时间戳（秒或毫秒）时以它为准；
/// * 否则用保守默认 TTL（30 分钟）——百度 dlink 实际时效远长于此，留足余量；
/// * 真正的 403/410 仍由调用方触发 [invalidate] 后重解析，双保险。
///
/// 纯 Dart 实现，不依赖插件；URL 含 `access_token` 与签名，只在内存保存，不落盘、不整串打日志。
class BaiduDlinkCache {
  BaiduDlinkCache({
    this.defaultTtl = const Duration(minutes: 30),
    this.safetyMargin = const Duration(minutes: 2),
    this.revalidateCooldown = const Duration(seconds: 60),
    this.maxEntries = 32,
    int Function()? clockMs,
    int Function()? wallClockMs,
  })  : _clockMs = clockMs ?? _defaultClockMs,
        _wallClockMs = wallClockMs ?? _defaultWallClockMs;

  static final Stopwatch _monotonic = Stopwatch()..start();

  /// 单调毫秒时钟：TTL/安全余量都用相对时长计算，不受用户改系统时间影响。
  static int _defaultClockMs() => _monotonic.elapsedMilliseconds;

  /// 墙钟毫秒时钟（与 URL 里的 Unix `expires` 参数同尺度），仅用于解析时换算剩余寿命。
  static int _defaultWallClockMs() => DateTime.now().millisecondsSinceEpoch;

  final Duration defaultTtl;
  final Duration safetyMargin;
  final int Function() _wallClockMs;

  /// 刚刷新过的直链在冷却窗内不做临期重解析：若 CDN 给的原过期时刻就近
  /// （如只剩 90s < 2 分钟安全余量），立刻重打 filemetas 只会拿到同一条
  /// 固定 expires 的直链，造成每次请求都重解析的热循环。
  final Duration revalidateCooldown;
  final int maxEntries;
  final int Function() _clockMs;

  final Map<int, BaiduDlinkEntry> _entries = <int, BaiduDlinkEntry>{};
  final Map<int, ({int epoch, Future<String> future})> _inflight =
      <int, ({int epoch, Future<String> future})>{};

  /// 合理墙钟 epoch 下限（1e12 ms ≈ 2001-09）：用于区分 Unix 时间戳与测试/相对小数值。
  static const int _wallEpochMinMs = 1000000000000;

  /// URL 里的墙钟 `expires` 距本地墙钟的合理窗口（±7 天），超出视为异常值走默认 TTL。
  static const int _wallEpochWindowMs = 7 * 24 * 3600 * 1000;

  /// 缓存代次：clear() 后旧代次里才完成的在途请求不回填缓存，
  /// 防退出登录/切号时旧账号的 dlink 晚到一步重新污染空缓存。
  int _epoch = 0;

  /// 当前缓存条目数（测试/诊断用）。
  int get length => _entries.length;

  /// 读取仍在安全有效期内的缓存 URL（不触发网络）；没有或临期返回 null。
  /// 刚刷新（[revalidateCooldown] 内）且尚未真正过期的条目直接视为新鲜。
  String? peekFresh(int fsId) {
    final entry = _entries[fsId];
    if (entry == null) return null;
    final now = _clockMs();
    if (entry.expiresAtMs <= now) return null;
    if (now - entry.fetchedAtMs < revalidateCooldown.inMilliseconds) return entry.url;
    if (entry.expiresAtMs - safetyMargin.inMilliseconds <= now) return null;
    return entry.url;
  }

  /// 解析某文件的 dlink：命中新鲜缓存直接返回，否则合并并发请求（单飞）。
  /// [forceRefresh] 为 true 时跳过缓存但仍合并正在进行的同 fsId 网络请求。
  Future<String> resolve(
    int fsId,
    Future<String> Function(int fsId) loader, {
    bool forceRefresh = false,
  }) {
    if (!forceRefresh) {
      final cached = peekFresh(fsId);
      if (cached != null) return Future<String>.value(cached);
    }
    final epochAtStart = _epoch;
    final running = _inflight[fsId];
    // 只合并同代次的在途请求：clear()（退出登录/切号）后旧账号的在途请求即使还没返回，
    // 也绝不能直接返回给新代次调用方（否则新账号拿到嵌着旧 token 的直链）。
    if (running != null && running.epoch == epochAtStart) return running.future;

    late final Future<String> flight;
    flight = _fetchAndStore(fsId, loader).whenComplete(() {
      final cur = _inflight[fsId];
      if (cur != null && identical(cur.future, flight)) _inflight.remove(fsId);
    });
    _inflight[fsId] = (epoch: epochAtStart, future: flight);
    return flight;
  }

  /// 后台预解析（供切集前调用）：失败静默吞掉，不向 zone 抛未捕获异常。
  Future<void> prefetch(
    int fsId,
    Future<String> Function(int fsId) loader, {
    bool forceRefresh = false,
  }) async {
    try {
      await resolve(fsId, loader, forceRefresh: forceRefresh);
    } catch (_) {
      // 预解析失败不影响播放：真正点播时会走 request() 的完整重试链。
    }
  }

  /// 失效某文件的缓存。
  /// [expectedUrl] 非空时仅当缓存里仍是这条 URL 才删除——防止并发请求拿着
  /// 旧直链晚到的 403 把别的请求刚解析好的新直链误删掉（也不动在途请求表）。
  void invalidate(int fsId, {String? expectedUrl}) {
    final entry = _entries[fsId];
    if (entry == null) return;
    if (expectedUrl == null || entry.url == expectedUrl) {
      _entries.remove(fsId);
    }
  }

  void clear() {
    _epoch++;
    _entries.clear();
    // 不清 _inflight：同代次在途请求仍复用；不同代次在 resolve 里按 epoch 区分，
    // 旧代次的在途结果也不会写回 _entries、完成后也不会误删新代次的在途名额。
  }

  Future<String> _fetchAndStore(int fsId, Future<String> Function(int fsId) loader) async {
    final epochAtStart = _epoch;
    final link = await loader(fsId);
    if (epochAtStart != _epoch) return link; // 缓存已整体清空，不回填旧代次结果
    final now = _clockMs();
    final expiryMs = _resolveExpiryMs(link, now);
    // expiresAtMs 必须存真实过期时刻：若人为抬到 safetyMargin 之后，冷却窗内
    // 「未过期」检查就会放行已经失效的直链。防临期热循环交给 peekFresh 里的
    // revalidateCooldown 分支（它只豁免安全余量，绝不豁免真过期）。
    _entries[fsId] = BaiduDlinkEntry(
      url: link,
      fetchedAtMs: now,
      expiresAtMs: expiryMs,
    );
    if (_entries.length > maxEntries && maxEntries > 0) {
      // 超容量时淘汰最早写入的条目（LRU-lite，条目很少，线性找最小值即可）。
      var oldestKey = _entries.keys.first;
      var oldestAt = _entries[oldestKey]!.fetchedAtMs;
      for (final e in _entries.entries) {
        if (e.value.fetchedAtMs < oldestAt) {
          oldestAt = e.value.fetchedAtMs;
          oldestKey = e.key;
        }
      }
      _entries.remove(oldestKey);
    }
    return link;
  }

  /// 把 URL 里的墙钟 `expires`（若确为合理 Unix 时间戳）换算成剩余寿命并叠加到
  /// 单调时钟 [nowMs] 上：避免把 ~1.8e12 的墙钟 epoch 直接存进单调时间轴的
  /// expiresAtMs，导致真过期与安全余量比较永远落在「还很新鲜」一侧。
  int _resolveExpiryMs(String url, int nowMs) {
    final uri = Uri.tryParse(url);
    final params = uri?.queryParameters ?? const <String, String>{};
    final raw = params['expires'] ?? params['expire'];
    final numValue = raw == null ? null : num.tryParse(raw.trim());
    if (numValue != null && numValue > 0) {
      final v = numValue.round();
      final epochMs = v < 100000000000 ? v * 1000 : v;
      if (epochMs >= _wallEpochMinMs) {
        final wallNow = _wallClockMs();
        if ((epochMs - wallNow).abs() <= _wallEpochWindowMs) {
          final remainingMs = epochMs - wallNow;
          if (remainingMs > 0) return nowMs + remainingMs;
          // 已过期或时钟偏差过大：与 computeExpiryMs 同口径退回保守默认 TTL。
          return nowMs + defaultTtl.inMilliseconds;
        }
      }
    }
    return computeExpiryMs(url, nowMs, defaultTtlMs: defaultTtl.inMilliseconds);
  }

  /// 纯函数：从 dlink query 的 `expires`/`expire`（秒或毫秒）推导过期时刻，
  /// 缺失或非法时退回 `nowMs + defaultTtlMs`。
  static int computeExpiryMs(String url, int nowMs, {required int defaultTtlMs}) {
    final uri = Uri.tryParse(url);
    final params = uri?.queryParameters ?? const <String, String>{};
    final raw = params['expires'] ?? params['expire'];
    final numValue = raw == null ? null : num.tryParse(raw.trim());
    if (numValue != null && numValue > 0) {
      final v = numValue.round();
      final epochMs = v < 100000000000 ? v * 1000 : v; // 小于 1e11 视为秒级时间戳
      if (epochMs > nowMs) return epochMs;
    }
    return nowMs + defaultTtlMs;
  }
}
