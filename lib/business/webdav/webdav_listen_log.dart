import 'dart:async';
import 'dart:convert';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';

/// 一次「开始播放」：哪本书的哪一集、什么时候。
class PlayHistoryEntry {
  const PlayHistoryEntry({
    required this.bookPath,
    required this.bookName,
    required this.title,
    required this.filePath,
    required this.at,
    this.positionSeconds = 0,
  });

  /// 书在服务器上的路径，也是缓存目录、进度、元数据的键。
  final String bookPath;

  /// 书目录的名字（原样，界面上显示时再套元数据）。
  final String bookName;

  /// 这一集的名字。
  final String title;

  /// 这一集相对书目录的路径，用来在播放列表里找回它。
  final String filePath;
  final DateTime at;
  final double positionSeconds;

  Map<String, dynamic> toJson() => {
    'p': bookPath,
    'n': bookName,
    't': title,
    'f': filePath,
    'at': at.millisecondsSinceEpoch,
    'pos': positionSeconds,
  };

  static PlayHistoryEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final bookPath = json['p'];
    if (bookPath is! String || bookPath.isEmpty) return null;
    final at = json['at'];
    return PlayHistoryEntry(
      bookPath: bookPath,
      bookName: (json['n'] ?? '').toString(),
      title: (json['t'] ?? '').toString(),
      filePath: (json['f'] ?? '').toString(),
      at: DateTime.fromMillisecondsSinceEpoch(at is int ? at : 0),
      positionSeconds: json['pos'] is num ? (json['pos'] as num).toDouble() : 0,
    );
  }

  /// 同一集：历史里用这个判断「接着听」还是「又听了一遍」。
  String get playKey => '$bookPath#$filePath';
}

/// 某一天的收听时长：总数和每本书各听了多久（秒）。
class ListenDay {
  const ListenDay({required this.total, required this.books});

  final int total;
  final Map<String, int> books;
}

/// 一本书累计听了多久。
class ListenBook {
  const ListenBook({required this.name, required this.seconds});

  final String name;
  final int seconds;
}

/// 播放历史 + 收听时长统计的记录与查询。数据都在本机（SharedPreferences）。
///
/// 计时口径是「实际在出声的时间」：播放暂停、缓冲以外的停顿都不算，倍速不影响
/// （2 倍速听 10 分钟还是记 10 分钟）。
class WebDavListenLog {
  WebDavListenLog._();

  /// 与 `WebDavPlayback.sourceType` 相同（不直接引用，避免两个文件互相 import）。
  static const String sourceType = 'webdav';

  static const String _keyHistory = 'webdav_history';
  static const String _keyDays = 'webdav_listen_days';
  static const String _keyBooks = 'webdav_listen_books';

  /// 历史最多留这么多条，旧的先扔。
  static const int maxHistory = 1000;

  /// 同一集在这个时间内反复暂停/继续，只算一条历史。
  static const Duration mergeWindow = Duration(minutes: 10);

  /// 播放中每隔这么久结算一次并落盘：被系统杀掉最多丢这一段时间。
  static const Duration heartbeatInterval = Duration(seconds: 30);

  /// 记录有变化（历史增删、时长更新）。界面靠它刷新。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 测试里换成可控的时钟；[useTimer] 关掉后台定时器，改成手动调 [heartbeat]。
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  @visibleForTesting
  static bool useTimer = true;

  static List<PlayHistoryEntry>? _history;
  static Map<String, ListenDay>? _days;
  static Map<String, ListenBook>? _books;

  /// 三份缓存属于哪个书库。配置一换（换服务器/账号），缓存整体作废重新读。
  static String _scope = '\u0000';

  /// 重入守卫：换书库结算旧段时 `_applyHeadPosition` 会走 `_loadHistory()` → `_syncScope()`，
  /// 此时 `_scope` 还没切到新值、`_seg` 尚未清空，不加守卫会无限递归 Stack Overflow。
  static bool _inScopeSync = false;

  static void _syncScope() {
    if (_inScopeSync) return;
    final scope = WebDavStore.currentScopeKey;
    if (scope == _scope) return;
    _inScopeSync = true;
    try {
      // 配置已经换成另一个书库，但上一段还在计时：先把它结算进**旧书库**再
      // 清空缓存。否则换服务器后的第一次心跳会把旧书库的时长记到新书库上。
      if (_seg != null || _segStart != null) _settleForScope(_scope);
      _scope = scope;
      _carry = 0;
      _history = null;
      _days = null;
      _books = null;
      // 换书库后的第一次落盘不能被上一个书库的 5 分钟节流挡住，否则新书库刚听
      // 的时长可能一直留在内存里。
      _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
    } finally {
      _inScopeSync = false;
    }
  }

  // ------------------------------------------------------------ 播放历史

  /// 最新的在最前面。
  static List<PlayHistoryEntry> history() => List.unmodifiable(_loadHistory());

  static void recordPlay({
    required String bookPath,
    required String bookName,
    required String title,
    required String filePath,
    double positionSeconds = 0,
  }) {
    final list = _loadHistory();
    final at = now();
    final key = '$bookPath#$filePath';
    // 刚听过这一集（暂停又继续、断网重连、换了个音质重载）：更新时间，不另记一条。
    if (list.isNotEmpty &&
        list.first.playKey == key &&
        at.difference(list.first.at) < mergeWindow) {
      list[0] = PlayHistoryEntry(
        bookPath: bookPath,
        bookName: bookName,
        title: title,
        filePath: filePath,
        at: at,
        positionSeconds: positionSeconds,
      );
    } else {
      list.insert(
        0,
        PlayHistoryEntry(
          bookPath: bookPath,
          bookName: bookName,
          title: title,
          filePath: filePath,
          at: at,
          positionSeconds: positionSeconds,
        ),
      );
      if (list.length > maxHistory) list.removeRange(maxHistory, list.length);
    }
    _saveHistory(list);
  }

  static void removeHistory(PlayHistoryEntry entry) {
    final list = _loadHistory();
    final before = list.length;
    // 同一集可能出现多次，按时间戳区分。
    list.removeWhere((e) => e.playKey == entry.playKey && e.at == entry.at);
    if (list.length != before) _saveHistory(list);
  }

  static void clearHistory() => _saveHistory(<PlayHistoryEntry>[]);

  // ------------------------------------------------------------ 计时

  static DateTime? _segStart;

  /// 当前收听段最近一次已知的播放位置（秒）：由播放器状态与 position 节拍喂入，
  /// 结算/心跳时刷到历史首条，避免历史记录永远是 0。
  static double _segPosition = 0;
  static ({
    String scopeKey,
    String bookPath,
    String bookName,
    String filePath,
    String title,
  })?
  _seg;
  static Timer? _timer;

  /// 不足一秒的零头攒着，下次一起算，免得每次结算都丢半秒。
  static double _carry = 0;

  /// 落盘节流：心跳 30 秒一次，但全量 JSON 写盘没必要这么频繁；
  /// 暂停、退后台、换书时强制落盘。
  static DateTime _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 播放器状态变化时调用（[item] 是当前这一集，不是 WebDAV 的书就传 null 也行）。
  /// [buffering] 为 true 表示仍在加载/缓冲（just_audio 在 buffering 时 playing 仍为 true）：
  /// 缓冲期只暂停计时、不结束当前收听段——避免弱网反复卡顿时段内时间虚增，也避免
  /// 每次恢复缓冲都往「播放历史」里重复插一条同一集的记录。
  static void onPlayerState(
    bool playing,
    MediaItem? item, {
    bool buffering = false,
    double? positionSeconds,
  }) {
    final pos =
        positionSeconds != null &&
            positionSeconds.isFinite &&
            positionSeconds >= 0
        ? positionSeconds
        : null;
    final extras = item?.extras;
    final bookPath = extras?['webdavBookPath'];
    final scopeKey = extras?['webdavScopeKey'] as String? ?? '';
    final isWebDavItem =
        extras != null &&
        extras['sourceType'] == sourceType &&
        bookPath is String &&
        bookPath.isNotEmpty;
    if (playing && isWebDavItem) {
      final filePath = (extras['webdavFilePath'] as String?)?.isNotEmpty == true
          ? extras['webdavFilePath'] as String
          : (extras['webdavFileName'] as String? ?? '');
      final seg = _seg;
      // 书库 + 书 + 集：两台服务器同路径同集数也是不同的段，不能合并/互相结算。
      if (seg == null ||
          seg.scopeKey != scopeKey ||
          seg.bookPath != bookPath ||
          seg.filePath != filePath) {
        // 上一段结算掉，再开新的一段。配置可能刚换过书库：先结算旧段，再把
        // 内存缓存切到新书库，最后才写入新段——顺序反了会把新段的 0 秒
        // 记进旧书库、并且丢掉新段。
        // 先结算上一段（用上一段自己的 _segPosition），再写入新段位置，顺序反了
        // 会把新集的进度写到旧集历史首条上。
        _settle();
        _syncScope();
        _segPosition = pos ?? 0;
        final at = now();
        _segStart = buffering ? null : at;
        _seg = (
          scopeKey: scopeKey,
          bookPath: bookPath,
          bookName: extras['webdavBookName'] as String? ?? '',
          filePath: filePath,
          title: item?.title ?? '',
        );
        final startPos = _segPosition.isFinite && _segPosition >= 0
            ? _segPosition
            : 0.0;
        recordPlay(
          bookPath: bookPath,
          bookName: _seg!.bookName,
          title: _seg!.title,
          filePath: filePath,
          positionSeconds: startPos,
        );
        _applyHeadPosition(startPos);
      } else if (buffering && _segStart != null) {
        // 从出声进入缓冲：结算出声部分并把计时指针挂起（段保留）。
        _settleClockOnly();
      } else if (!buffering && _segStart == null) {
        // 缓冲结束恢复出声：从当下重新起表。
        _segStart = now();
      }
      if (pos != null) _segPosition = pos;
      _ensureTimer();
    } else {
      // 暂停、停了、换了不是 WebDAV 的内容：这一段到此为止。
      if (pos != null) _segPosition = pos;
      _settle();
    }
  }

  /// 只结算当前计时段的时钟并暂停计时，保留 [_seg]（用于进入 buffering）。
  static void _settleClockOnly() {
    final seg = _seg;
    final start = _segStart;
    _segStart = null;
    // 缓冲挂起期间没有走动的时钟：停掉 30s 心跳定时器（恢复出声时 _ensureTimer 会重启），
    // 避免弱网长时间卡住时每 30s 空唤醒一次 CPU。
    _timer?.cancel();
    _timer = null;
    if (seg == null || start == null) return;
    final end = now();
    if (end.isAfter(start)) _addElapsed(start, end, seg.bookPath, seg.bookName);
  }

  /// 播放 position 节拍调用：刷新当前段位置并同步到内存中匹配当前集的历史首条
  /// （不额外每条写盘；落盘跟随 [_persistListen] 节流与暂停/退后台强制落盘）。
  static void notePosition(double seconds) {
    if (!seconds.isFinite || seconds < 0 || _seg == null) return;
    _segPosition = seconds;
    _applyHeadPosition(seconds);
  }

  static void _applyHeadPosition(double seconds) {
    final seg = _seg;
    if (seg == null || !seconds.isFinite || seconds < 0) return;
    final list = _loadHistory();
    if (list.isEmpty) return;
    final head = list.first;
    if (head.bookPath != seg.bookPath || head.filePath != seg.filePath) return;
    if (head.positionSeconds == seconds) return;
    list[0] = PlayHistoryEntry(
      bookPath: head.bookPath,
      bookName: head.bookName,
      title: head.title,
      filePath: head.filePath,
      at: head.at,
      positionSeconds: seconds,
    );
    _history = list;
  }

  static void _writeHistory(String scope) {
    final list = _history;
    if (list == null) return;
    final json = jsonEncode([for (final e in list) e.toJson()]);
    if (scope == _scope && scope == WebDavStore.currentScopeKey) {
      WebDavStore.writeScopedRecord(_keyHistory, json);
    } else {
      WebDavStore.writeScopedRecordAt(_keyHistory, json, scope);
    }
  }

  /// 退到后台、要被系统回收之前调用：把已经听过的时长落盘。
  /// 后台还在出声的话这段继续算，不要在这里断开。
  static void flush() {
    if (_seg != null) {
      heartbeat();
      // 心跳有 5 分钟落盘节流：退后台前强制写一次，别把刚听的时间留在内存里。
      _persistListen(force: true);
    } else {
      _settle();
    }
  }

  /// 结算当前这段已经过去的时间，但这段不算结束（后台还在播）。
  static void heartbeat() {
    final seg = _seg;
    final start = _segStart;
    if (seg == null || start == null) return;
    final end = now();
    if (end.isAfter(start)) _addElapsed(start, end, seg.bookPath, seg.bookName);
    _segStart = end;
    _applyHeadPosition(_segPosition);
  }

  /// 结算并结束当前这段。
  static void _settle() => _settleForScope(_scope);

  /// 把当前这段结算到 [scope] 对应的书库里（数据、落盘都用这个 scope）。
  ///
  /// 换服务器时 currentScopeKey 已经是新书库，不能再用默认读写；旧段必须显式
  /// 记到旧书库，否则会污染新书库的统计。
  static void _settleForScope(String scope) {
    final seg = _seg;
    final start = _segStart;
    // 先停表（清空计时起点）并持守卫：结算中更新历史位置会走 _loadHistory → _syncScope，
    // 若不隔离，外层结算还没做完就被重入结算切走缓存，同一段时间会被重复累计。
    // 注意 _applyHeadPosition 依赖 _seg 非空，须等它写完历史后再摘 _seg。
    _segStart = null;
    _timer?.cancel();
    _timer = null;
    if (seg == null) {
      _seg = null;
      return;
    }
    final prevGuard = _inScopeSync;
    _inScopeSync = true;
    try {
      _applyHeadPosition(_segPosition);
      _writeHistory(scope);
      _bump();
      _seg = null;
      final end = now();
      if (start != null && end.isAfter(start)) {
        _addElapsed(
          start,
          end,
          seg.bookPath,
          seg.bookName,
          forcePersist: true,
          scope: scope,
        );
        return;
      }
      // 缓冲挂起或本段没有新的整秒：内存里可能还压着被 5 分钟落盘节流挡住的整秒，
      // 暂停/切集/换书库必须强制落一次盘，否则进程被杀就丢了。
      _persistListen(force: true, scope: scope);
    } finally {
      _seg = null;
      _inScopeSync = prevGuard;
    }
  }

  static void _ensureTimer() {
    if (!useTimer || _segStart == null) return;
    if (_timer != null) return;
    _timer = Timer.periodic(heartbeatInterval, (_) {
      try {
        heartbeat();
      } catch (e) {
        LogUtils.loge('WEBDAV', 'listen heartbeat failed: $e');
      }
    });
  }

  /// 把 [from] 到 [to] 这段时间记到对应的日期上；跨了午夜就按午夜分开，各记各的。
  ///
  /// [scope] 不传时用当前正在统计的书库；换服务器结算旧段时显式传旧 scope。
  static void _addElapsed(
    DateTime from,
    DateTime to,
    String bookPath,
    String bookName, {
    bool forcePersist = false,
    String? scope,
  }) {
    final targetScope = scope ?? _scope;
    final totalUs = to.difference(from).inMicroseconds;
    if (totalUs <= 0) return;
    final total = totalUs / 1e6 + _carry;
    final whole = total.floor();
    if (whole <= 0) {
      _carry = total;
      return;
    }
    _carry = total - whole;
    // 按自然日切片用「累计占比」分配整秒：各天相加严格等于 whole（零舍入漂移），
    // 同时支持跨 2 个午夜以上的情况——设备休眠/事件迟到跨过 3 天以上时，不能把
    // 中间几天的时长全堆到结束日。cursor 按日历构造 DateTime，跨夏令时也安全。
    var allocated = 0;
    var cursor = DateTime(from.year, from.month, from.day);
    while (true) {
      final nextMidnight = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final sliceEnd = nextMidnight.isBefore(to) ? nextMidnight : to;
      final cumUs = sliceEnd.difference(from).inMicroseconds;
      if (cumUs > 0) {
        final cumWhole = (whole * (cumUs / totalUs)).round().clamp(
          allocated,
          whole,
        );
        final part = cumWhole - allocated;
        if (part > 0) {
          _addSeconds(
            dayKey(cursor),
            bookPath,
            bookName,
            part,
            scope: targetScope,
          );
        }
        allocated = cumWhole;
      }
      if (!sliceEnd.isBefore(to)) break;
      cursor = nextMidnight;
    }
    _persistListen(force: forcePersist, scope: targetScope);
    if (targetScope == _scope) _bump();
  }

  static void _addSeconds(
    String day,
    String bookPath,
    String bookName,
    int seconds, {
    String? scope,
  }) {
    final targetScope = scope ?? _scope;
    final days = _loadDaysFor(targetScope);
    final entry = days[day] ?? ListenDay(total: 0, books: {});
    final books = Map<String, int>.from(entry.books)
      ..[bookPath] = (entry.books[bookPath] ?? 0) + seconds;
    days[day] = ListenDay(total: entry.total + seconds, books: books);
    _cacheDaysFor(targetScope, days);
    final allBooks = _loadBooksFor(targetScope);
    final previous = allBooks[bookPath];
    allBooks[bookPath] = ListenBook(
      name: bookName.isNotEmpty ? bookName : previous?.name ?? '',
      seconds: (previous?.seconds ?? 0) + seconds,
    );
    _cacheBooksFor(targetScope, allBooks);
    // 非当前书库（换服务器时结算旧段）没有内存缓存，必须立刻写回；
    // 当前书库只更新内存，由 [_persistListen] 按节流统一落盘——否则 30 秒
    // 一次的心跳每次都要把整份 days + books JSON 写两遍盘，节流形同虚设。
    if (targetScope != _scope) {
      _writeDaysFor(targetScope, days);
      _writeBooksFor(targetScope, allBooks);
    }
  }

  // ------------------------------------------------------------ 查询

  /// 有记录的每一天：日期键（yyyy-MM-dd）→ 那天的情况。
  static Map<String, ListenDay> days() => _loadDays();

  /// 每本书累计听了多久。
  static Map<String, ListenBook> books() => _loadBooks();

  static String dayKey(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  static int secondsOf(DateTime day) => _loadDays()[dayKey(day)]?.total ?? 0;

  /// [from] 到 [to]（两头都算，按日期不含时间）一共听了多少秒。
  static int secondsBetween(DateTime from, DateTime to) {
    var sum = 0;
    final days = _loadDays();
    for (final entry in days.entries) {
      final date = DateTime.tryParse(entry.key);
      if (date == null) continue;
      if (!_dateBefore(date, from) && !_dateBefore(to, date)) {
        sum += entry.value.total;
      }
    }
    return sum;
  }

  /// 这段时间里每本书各听了多久（书路径 → 秒），没有记录的书不在里面。
  static Map<String, int> bookSecondsBetween(DateTime from, DateTime to) {
    final sums = <String, int>{};
    final days = _loadDays();
    for (final entry in days.entries) {
      final date = DateTime.tryParse(entry.key);
      if (date == null) continue;
      if (_dateBefore(date, from) || _dateBefore(to, date)) continue;
      entry.value.books.forEach((bookPath, seconds) {
        sums[bookPath] = (sums[bookPath] ?? 0) + seconds;
      });
    }
    return sums;
  }

  /// 这段时间里听过书的天数。
  static int listenedDays(DateTime from, DateTime to) {
    var count = 0;
    for (final key in _loadDays().keys) {
      final date = DateTime.tryParse(key);
      if (date == null) continue;
      if (!_dateBefore(date, from) && !_dateBefore(to, date)) count++;
    }
    return count;
  }

  /// [day] 所在那一周的周一。
  static DateTime weekStart(DateTime day) {
    // Dart 的 weekday：周一 = 1 … 周日 = 7。
    // 用日历字段回退而不是减 Duration(days)：夏令时切换日只有 23 小时，
    // 减 24 小时会落到前一天 23:00，周一/周日的判断跟着错。
    return DateTime(day.year, day.month, day.day - (day.weekday - 1));
  }

  /// 到 [day]（含）为止连续每天都听了的天数；当天没听就是 0。
  static int streakUntil(DateTime day) {
    final days = _loadDays();
    var cursor = DateTime(day.year, day.month, day.day);
    var streak = 0;
    while (days.containsKey(dayKey(cursor))) {
      if ((days[dayKey(cursor)]?.total ?? 0) <= 0) break;
      streak++;
      // 按日历日回退一天（见 weekStart 的说明：不能用 Duration(days: 1) 跨夏令时）。
      cursor = DateTime(cursor.year, cursor.month, cursor.day - 1);
    }
    return streak;
  }

  /// [from]–[to] 里最长的一次「连续每天都听」有多少天。
  static int longestStreakBetween(DateTime from, DateTime to) {
    final days = _loadDays();
    var best = 0;
    var run = 0;
    var cursor = DateTime(from.year, from.month, from.day);
    final end = DateTime(to.year, to.month, to.day);
    while (!cursor.isAfter(end)) {
      final listened = (days[dayKey(cursor)]?.total ?? 0) > 0;
      run = listened ? run + 1 : 0;
      if (run > best) best = run;
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
    return best;
  }

  /// 这段时间里的播放记录（时间早 → 晚），给「某天听了什么」用。
  /// 历史最多留 [maxHistory] 条，更早的日子可能没有记录可列（时长统计不受影响）。
  static List<PlayHistoryEntry> recordsBetween(DateTime from, DateTime to) {
    final result = [..._loadHistory()];
    result.removeWhere((entry) {
      final day = DateTime(entry.at.year, entry.at.month, entry.at.day);
      return _dateBefore(day, from) || _dateBefore(to, day);
    });
    result.sort((a, b) => a.at.compareTo(b.at));
    return result;
  }

  /// 有记录的年份，新的在前。
  static List<int> years() {
    final set = <int>{};
    for (final key in _loadDays().keys) {
      // 存储被写坏时可能混进短键，截断前先看长度，别让统计页整页崩掉。
      if (key.length < 4) continue;
      final year = int.tryParse(key.substring(0, 4));
      if (year != null) set.add(year);
    }
    final list = set.toList()..sort((a, b) => b - a);
    // 一条记录都还没有时，也给个今年，日历才有地方落。
    final thisYear = now().year;
    if (!list.contains(thisYear)) {
      list
        ..add(thisYear)
        ..sort((a, b) => b - a);
    }
    return list;
  }

  /// 日期比较：a 的日历日早于 b 的日历日。
  static bool _dateBefore(DateTime a, DateTime b) =>
      a.year < b.year ||
      (a.year == b.year &&
          (a.month < b.month || (a.month == b.month && a.day < b.day)));

  // ------------------------------------------------------------ 存取

  static List<PlayHistoryEntry> _loadHistory() {
    _syncScope();
    final cached = _history;
    if (cached != null) return cached;
    final raw = WebDavStore.readScopedRecord(_keyHistory);
    final list = <PlayHistoryEntry>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        for (final item in jsonDecode(raw) as List) {
          final entry = PlayHistoryEntry.fromJson(item);
          if (entry != null) list.add(entry);
        }
      } catch (e) {
        LogUtils.loge('WEBDAV', 'history json broken: $e');
      }
    }
    return _history = list;
  }

  static void _saveHistory(List<PlayHistoryEntry> list) {
    _syncScope();
    _history = list;
    WebDavStore.writeScopedRecord(
      _keyHistory,
      jsonEncode([for (final e in list) e.toJson()]),
    );
    _bump();
  }

  static Map<String, ListenDay> _loadDays() {
    _syncScope();
    final cached = _days;
    if (cached != null) return cached;
    return _days = _parseDays(WebDavStore.readScopedRecord(_keyDays));
  }

  static Map<String, ListenBook> _loadBooks() {
    _syncScope();
    final cached = _books;
    if (cached != null) return cached;
    return _books = _parseBooks(WebDavStore.readScopedRecord(_keyBooks));
  }

  /// 按指定书库读书时长：当前书库用内存缓存，结算旧书库时直接读旧 scope 的键。
  static Map<String, ListenDay> _loadDaysFor(String scope) {
    if (scope == _scope && _days != null) return _days!;
    // 当前书库在缓存还没建起来时（冷启动自动续播、第一次心跳先于统计页打开）也要走
    // 带旧数据迁移的读取：否则会把一份不含旧版时长统计的空表写进隔离键，
    // `_readWithLegacy` 从此只看到非空的隔离键，升级前的收听记录永远读不回来。
    if (scope == _scope && scope == WebDavStore.currentScopeKey) {
      return _days = _parseDays(WebDavStore.readScopedRecord(_keyDays));
    }
    return _parseDays(WebDavStore.readScopedRecordAt(_keyDays, scope));
  }

  static Map<String, ListenBook> _loadBooksFor(String scope) {
    if (scope == _scope && _books != null) return _books!;
    if (scope == _scope && scope == WebDavStore.currentScopeKey) {
      return _books = _parseBooks(WebDavStore.readScopedRecord(_keyBooks));
    }
    return _parseBooks(WebDavStore.readScopedRecordAt(_keyBooks, scope));
  }

  /// 只更新当前书库的内存缓存（落盘由 [_persistListen] 按节流/强制统一做）。
  static void _cacheDaysFor(String scope, Map<String, ListenDay> days) {
    if (scope == _scope) _days = days;
  }

  static void _cacheBooksFor(String scope, Map<String, ListenBook> books) {
    if (scope == _scope) _books = books;
  }

  static void _writeDaysFor(String scope, Map<String, ListenDay> days) {
    final json = jsonEncode({
      for (final e in days.entries)
        e.key: {'t': e.value.total, 'b': e.value.books},
    });
    if (scope == _scope && scope == WebDavStore.currentScopeKey) {
      WebDavStore.writeScopedRecord(_keyDays, json);
    } else {
      WebDavStore.writeScopedRecordAt(_keyDays, json, scope);
    }
  }

  static void _writeBooksFor(String scope, Map<String, ListenBook> books) {
    final json = jsonEncode({
      for (final e in books.entries)
        e.key: {'n': e.value.name, 's': e.value.seconds},
    });
    if (scope == _scope && scope == WebDavStore.currentScopeKey) {
      WebDavStore.writeScopedRecord(_keyBooks, json);
    } else {
      WebDavStore.writeScopedRecordAt(_keyBooks, json, scope);
    }
  }

  static Map<String, ListenDay> _parseDays(String? raw) {
    final map = <String, ListenDay>{};
    if (raw == null || raw.isEmpty) return map;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((key, value) {
          if (key is! String || value is! Map) return;
          // 日期键必须是规范日期：统计页会直接 DateTime.parse，坏键会让整页崩。
          // DateTime.parse 会把 2026-13-40 这种越界值规范化，所以再比一次回写结果。
          final parsed = DateTime.tryParse(key);
          if (parsed == null || dayKey(parsed) != key) return;
          final books = <String, int>{};
          final rawBooks = value['b'];
          if (rawBooks is Map) {
            rawBooks.forEach((bookPath, seconds) {
              if (bookPath is String && seconds is num) {
                books[bookPath] = seconds.toInt();
              }
            });
          }
          final total = value['t'];
          map[key] = ListenDay(
            total: total is num ? total.toInt() : 0,
            books: books,
          );
        });
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'listen days json broken: $e');
    }
    return map;
  }

  static Map<String, ListenBook> _parseBooks(String? raw) {
    final map = <String, ListenBook>{};
    if (raw == null || raw.isEmpty) return map;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((bookPath, value) {
          if (bookPath is! String || value is! Map) return;
          final seconds = value['s'];
          map[bookPath] = ListenBook(
            name: (value['n'] ?? '').toString(),
            seconds: seconds is num ? seconds.toInt() : 0,
          );
        });
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'listen books json broken: $e');
    }
    return map;
  }

  static void _persistListen({bool force = false, String? scope}) {
    final targetScope = scope ?? _scope;
    final nowTime = now();
    if (targetScope == _scope &&
        !force &&
        nowTime.difference(_lastPersistAt) < const Duration(minutes: 5)) {
      return;
    }
    if (targetScope == _scope) _lastPersistAt = nowTime;
    _writeHistory(targetScope);
    _writeDaysFor(targetScope, _loadDaysFor(targetScope));
    _writeBooksFor(targetScope, _loadBooksFor(targetScope));
  }

  static void _bump() => revision.value++;

  /// 清空内存里的缓存，下次读重新从存储里取（测试用）。
  @visibleForTesting
  static void resetCache() {
    _history = null;
    _days = null;
    _books = null;
    // 书库指纹一起复位：否则跨用例残留的 _scope 会让下一次 _syncScope 误判
    // 「没换书库」而跳过缓存失效/旧段结算，导致统计串到别的 scope。
    _scope = '\u0000';
  }

  /// 忘掉「正在听的这一段」，已经记下的数据不动（测试用：用例之间不串）。
  @visibleForTesting
  static void resetSession() {
    _timer?.cancel();
    _timer = null;
    _seg = null;
    _segStart = null;
    _segPosition = 0;
    _carry = 0;
    _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  }
}
