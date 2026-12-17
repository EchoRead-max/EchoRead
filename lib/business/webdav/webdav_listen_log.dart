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

  static void _syncScope() {
    final scope = WebDavStore.currentScopeKey;
    if (scope == _scope) return;
    _scope = scope;
    _history = null;
    _days = null;
    _books = null;
    // 换书库后的第一次落盘不能被上一个书库的 5 分钟节流挡住，否则新书库刚听
    // 的时长可能一直留在内存里。
    _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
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
    if (list.isNotEmpty && list.first.playKey == key && at.difference(list.first.at) < mergeWindow) {
      list[0] = PlayHistoryEntry(
        bookPath: bookPath,
        bookName: bookName,
        title: title,
        filePath: filePath,
        at: at,
        positionSeconds: positionSeconds,
      );
    } else {
      list.insert(0, PlayHistoryEntry(bookPath: bookPath, bookName: bookName, title: title, filePath: filePath, at: at, positionSeconds: positionSeconds));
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
  static ({String bookPath, String bookName, String filePath, String title})? _seg;
  static Timer? _timer;

  /// 不足一秒的零头攒着，下次一起算，免得每次结算都丢半秒。
  static double _carry = 0;

  /// 落盘节流：心跳 30 秒一次，但全量 JSON 写盘没必要这么频繁；
  /// 暂停、退后台、换书时强制落盘。
  static DateTime _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 播放器状态变化时调用（[item] 是当前这一集，不是 WebDAV 的书就传 null 也行）。
  static void onPlayerState(bool playing, MediaItem? item) {
    final extras = item?.extras;
    final bookPath = extras?['webdavBookPath'];
    if (playing && extras != null && extras['sourceType'] == sourceType && bookPath is String && bookPath.isNotEmpty) {
      final filePath = (extras['webdavFilePath'] as String?)?.isNotEmpty == true
          ? extras['webdavFilePath'] as String
          : (extras['webdavFileName'] as String? ?? '');
      final seg = _seg;
      if (seg == null || seg.bookPath != bookPath || seg.filePath != filePath) {
        // 上一段结算掉，再开新的一段。
        _settle();
        final at = now();
        _segStart = at;
        _seg = (
          bookPath: bookPath,
          bookName: extras['webdavBookName'] as String? ?? '',
          filePath: filePath,
          title: item?.title ?? '',
        );
        recordPlay(
          bookPath: bookPath,
          bookName: _seg!.bookName,
          title: _seg!.title,
          filePath: filePath,
          positionSeconds: 0,
        );
      }
      _ensureTimer();
    } else {
      // 暂停、停了、换了不是 WebDAV 的内容：这一段到此为止。
      _settle();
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
  }

  /// 结算并结束当前这段。
  static void _settle() {
    final seg = _seg;
    final start = _segStart;
    _seg = null;
    _segStart = null;
    _timer?.cancel();
    _timer = null;
    if (seg == null || start == null) return;
    final end = now();
    if (end.isAfter(start)) _addElapsed(start, end, seg.bookPath, seg.bookName, forcePersist: true);
  }

  static void _ensureTimer() {
    if (!useTimer) return;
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
  static void _addElapsed(DateTime from, DateTime to, String bookPath, String bookName, {bool forcePersist = false}) {
    final total = to.difference(from).inMicroseconds / 1e6 + _carry;
    final whole = total.floor();
    if (whole <= 0) {
      _carry = total;
      return;
    }
    _carry = total - whole;
    final sameDay = from.year == to.year && from.month == to.month && from.day == to.day;
    if (sameDay) {
      _addSeconds(dayKey(from), bookPath, bookName, whole);
    } else {
      // 跨天的那一段通常只有几十秒，按比例分到前后两天。
      final midnight = DateTime(from.year, from.month, from.day + 1);
      final firstPart = whole * midnight.difference(from).inMicroseconds / to.difference(from).inMicroseconds;
      final first = firstPart.round().clamp(0, whole);
      if (first > 0) _addSeconds(dayKey(from), bookPath, bookName, first);
      if (whole - first > 0) _addSeconds(dayKey(to), bookPath, bookName, whole - first);
    }
    _persistListen(force: forcePersist);
    _bump();
  }

  static void _addSeconds(String day, String bookPath, String bookName, int seconds) {
    final days = _loadDays();
    final entry = days[day] ?? ListenDay(total: 0, books: {});
    final books = Map<String, int>.from(entry.books)..[bookPath] = (entry.books[bookPath] ?? 0) + seconds;
    days[day] = ListenDay(total: entry.total + seconds, books: books);
    final allBooks = _loadBooks();
    final previous = allBooks[bookPath];
    allBooks[bookPath] = ListenBook(
      name: bookName.isNotEmpty ? bookName : previous?.name ?? '',
      seconds: (previous?.seconds ?? 0) + seconds,
    );
  }

  // ------------------------------------------------------------ 查询

  /// 有记录的每一天：日期键（yyyy-MM-dd）→ 那天的情况。
  static Map<String, ListenDay> days() => _loadDays();

  /// 每本书累计听了多久。
  static Map<String, ListenBook> books() => _loadBooks();

  static String dayKey(DateTime day) => '${day.year.toString().padLeft(4, '0')}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  static int secondsOf(DateTime day) => _loadDays()[dayKey(day)]?.total ?? 0;

  /// [from] 到 [to]（两头都算，按日期不含时间）一共听了多少秒。
  static int secondsBetween(DateTime from, DateTime to) {
    var sum = 0;
    final days = _loadDays();
    for (final entry in days.entries) {
      final date = DateTime.tryParse(entry.key);
      if (date == null) continue;
      if (!_dateBefore(date, from) && !_dateBefore(to, date)) sum += entry.value.total;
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
    final date = DateTime(day.year, day.month, day.day);
    // Dart 的 weekday：周一 = 1 … 周日 = 7。
    return date.subtract(Duration(days: date.weekday - 1));
  }

  /// 到 [day]（含）为止连续每天都听了的天数；当天没听就是 0。
  static int streakUntil(DateTime day) {
    final days = _loadDays();
    var cursor = DateTime(day.year, day.month, day.day);
    var streak = 0;
    while (days.containsKey(dayKey(cursor))) {
      if ((days[dayKey(cursor)]?.total ?? 0) <= 0) break;
      streak++;
      cursor = cursor.subtract(const Duration(days: 1));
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
      cursor = cursor.add(const Duration(days: 1));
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
    if (!list.contains(thisYear)) list..add(thisYear)..sort((a, b) => b - a);
    return list;
  }

  /// 日期比较：a 的日历日早于 b 的日历日。
  static bool _dateBefore(DateTime a, DateTime b) =>
      a.year < b.year || (a.year == b.year && (a.month < b.month || (a.month == b.month && a.day < b.day)));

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
    WebDavStore.writeScopedRecord(_keyHistory, jsonEncode([for (final e in list) e.toJson()]));
    _bump();
  }

  static Map<String, ListenDay> _loadDays() {
    _syncScope();
    final cached = _days;
    if (cached != null) return cached;
    final map = <String, ListenDay>{};
    final raw = WebDavStore.readScopedRecord(_keyDays);
    if (raw != null && raw.isNotEmpty) {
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
                if (bookPath is String && seconds is num) books[bookPath] = seconds.toInt();
              });
            }
            final total = value['t'];
            map[key] = ListenDay(total: total is num ? total.toInt() : 0, books: books);
          });
        }
      } catch (e) {
        LogUtils.loge('WEBDAV', 'listen days json broken: $e');
      }
    }
    return _days = map;
  }

  static Map<String, ListenBook> _loadBooks() {
    _syncScope();
    final cached = _books;
    if (cached != null) return cached;
    final map = <String, ListenBook>{};
    final raw = WebDavStore.readScopedRecord(_keyBooks);
    if (raw != null && raw.isNotEmpty) {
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
    }
    return _books = map;
  }

  static void _persistListen({bool force = false}) {
    final nowTime = now();
    if (!force && nowTime.difference(_lastPersistAt) < const Duration(minutes: 5)) {
      return;
    }
    _lastPersistAt = nowTime;
    WebDavStore.writeScopedRecord(
      _keyDays,
      jsonEncode({
        for (final e in _loadDays().entries)
          e.key: {'t': e.value.total, 'b': e.value.books},
      }),
    );
    WebDavStore.writeScopedRecord(
      _keyBooks,
      jsonEncode({
        for (final e in _loadBooks().entries) e.key: {'n': e.value.name, 's': e.value.seconds},
      }),
    );
  }

  static void _bump() => revision.value++;

  /// 清空内存里的缓存，下次读重新从存储里取（测试用）。
  @visibleForTesting
  static void resetCache() {
    _history = null;
    _days = null;
    _books = null;
  }

  /// 忘掉「正在听的这一段」，已经记下的数据不动（测试用：用例之间不串）。
  @visibleForTesting
  static void resetSession() {
    _timer?.cancel();
    _timer = null;
    _seg = null;
    _segStart = null;
    _carry = 0;
    _lastPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  }
}
