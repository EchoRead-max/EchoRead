import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放历史 + 收听时长：记录口径和统计查询。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var clock = DateTime(2026, 12, 12, 10);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    // 「正在听的这一段」是进程级的，上一个用例没关掉会串到这个用例里。
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    WebDavListenLog.useTimer = false;
    clock = DateTime(2026, 12, 12, 10);
    WebDavListenLog.now = () => clock;
  });

  void advance(Duration duration) => clock = clock.add(duration);

  MediaItem dav(String bookPath, String filePath, {String bookName = '书'}) => MediaItem(
        id: 'webdav_${bookPath}_$filePath',
        title: '第1集',
        album: bookName,
        extras: {
          'sourceType': WebDavPlayback.sourceType,
          'webdavBookPath': bookPath,
          'webdavBookName': bookName,
          'webdavFileIndex': 0,
          'webdavFilePath': filePath,
        },
      );

  final today = DateTime(2026, 12, 12);

  group('收听计时', () {
    test('播了 30 分钟再暂停：当天和这本书各记 1800 秒', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3', bookName: '第一本书'));
      advance(const Duration(minutes: 10));
      WebDavListenLog.heartbeat();
      advance(const Duration(minutes: 20));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));

      expect(WebDavListenLog.secondsOf(today), 1800);
      expect(WebDavListenLog.bookSecondsBetween(today, today), {'/b1': 1800});
      expect(WebDavListenLog.books()['/b1']!.seconds, 1800);
      expect(WebDavListenLog.books()['/b1']!.name, '第一本书');
    });

    test('暂停期间不计时；同一集接着播继续累加', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      advance(const Duration(hours: 2));
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      expect(WebDavListenLog.secondsOf(today), 600);
    });

    test('换集、换书各记各的', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 3));
      WebDavListenLog.onPlayerState(true, dav('/b1', 'b.mp3'));
      advance(const Duration(minutes: 4));
      WebDavListenLog.onPlayerState(true, dav('/b2', 'c.mp3'));
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(false, dav('/b2', 'c.mp3'));
      expect(WebDavListenLog.bookSecondsBetween(today, today), {'/b1': 420, '/b2': 300});
      expect(WebDavListenLog.secondsOf(today), 720);
    });

    test('退到后台时 flush：还在播就只结算、不断开，接着播的时间照样记', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 5));
      WebDavListenLog.flush();
      expect(WebDavListenLog.secondsOf(today), 300);
      // flush 之后后台又听了 5 分钟，再来一个心跳
      advance(const Duration(minutes: 5));
      WebDavListenLog.heartbeat();
      expect(WebDavListenLog.secondsOf(today), 600);
      // 期间没有因为 flush 重新开一段：历史还是一条
      expect(WebDavListenLog.history(), hasLength(1));
    });

    test('暂停之后再 flush 不会重复计时', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 30));
      WebDavListenLog.flush();
      WebDavListenLog.flush();
      expect(WebDavListenLog.secondsOf(today), 300);
    });

    test('跨午夜：前半段记在前一天，后半段记在后一天', () {
      clock = DateTime(2026, 12, 12, 23, 50);
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 30));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 12)), 600);
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 13)), 1200);
    });

    test('跨 3 个自然日切片（如休眠后定时器延迟触发）：按每个自然日各自分配，不能全堆到最后一天', () {
      clock = DateTime(2026, 12, 12, 23);
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      // 23:00 → 第 4 天 01:00 共 50 小时：
      // 12-12 当天 1h(3600s)、12-13 全天 24h(86400s)、12-14 全天 24h(86400s)、12-15 当天 1h(3600s)。
      advance(const Duration(hours: 50));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));

      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 12)), 3600);
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 13)), 86400);
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 14)), 86400);
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 15)), 3600);
      expect(WebDavListenLog.books()['/b1']!.seconds, 50 * 3600);
    });

    test('不足一秒的零头攒着，不丢', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      for (var i = 0; i < 4; i++) {
        advance(const Duration(milliseconds: 600));
        WebDavListenLog.heartbeat();
      }
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      expect(WebDavListenLog.secondsOf(today), 2);
    });

    test('不是 WebDAV 的内容、或者没有当前集：不计时也不记历史', () {
      final abs = MediaItem(id: 'abs1', title: 'x', extras: {'sourceType': 'audiobookshelf'});
      WebDavListenLog.onPlayerState(true, abs);
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(true, null);
      advance(const Duration(minutes: 5));
      WebDavListenLog.onPlayerState(false, null);
      expect(WebDavListenLog.days(), isEmpty);
      expect(WebDavListenLog.history(), isEmpty);
    });

    test('记下来的数据从存储里重新读一遍是一样的（换一次启动）', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 7));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      WebDavListenLog.resetCache();
      expect(WebDavListenLog.secondsOf(today), 420);
      expect(WebDavListenLog.history(), hasLength(1));
    });
  });

  group('播放历史', () {
    test('每开一集记一条，最新的在前', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3', bookName: '第一本书'));
      advance(const Duration(minutes: 1));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      WebDavListenLog.onPlayerState(true, dav('/b2', 'x.mp3', bookName: '第二本书'));
      final history = WebDavListenLog.history();
      expect(history, hasLength(2));
      expect(history.first.bookPath, '/b2');
      expect(history.first.bookName, '第二本书');
      expect(history.first.title, '第1集');
      expect(history.first.filePath, 'x.mp3');
      expect(history.first.at, clock);
    });

    test('同一集 10 分钟内暂停又继续：只算一条，时间更新', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 2));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      advance(const Duration(minutes: 3));
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      expect(WebDavListenLog.history(), hasLength(1));
      expect(WebDavListenLog.history().first.at, clock);
      // 隔了 10 分钟以上再来：另记一条
      advance(const Duration(minutes: 11));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      expect(WebDavListenLog.history(), hasLength(2));
    });

    test('删一条只删那一条；清空就没了', () {
      WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      WebDavListenLog.onPlayerState(true, dav('/b1', 'b.mp3'));
      WebDavListenLog.onPlayerState(false, dav('/b1', 'b.mp3'));
      final first = WebDavListenLog.history().first;
      WebDavListenLog.removeHistory(first);
      expect(WebDavListenLog.history().map((e) => e.filePath), ['a.mp3']);
      WebDavListenLog.clearHistory();
      expect(WebDavListenLog.history(), isEmpty);
    });

    test('最多留 1000 条', () {
      for (var i = 0; i < 1010; i++) {
        WebDavListenLog.recordPlay(bookPath: '/b', bookName: '书', title: '第 $i 集', filePath: '$i.mp3');
      }
      expect(WebDavListenLog.history(), hasLength(WebDavListenLog.maxHistory));
      expect(WebDavListenLog.history().first.filePath, '1009.mp3');
    });
  });

  group('统计查询', () {
    setUp(() {
      // 12-05 周六：600 秒；12-07 周一：两本书 1800 + 600；12-12 周六：1200；11-30：300
      for (final (path, day, seconds) in [
        ('/b1', DateTime(2026, 12, 5), 600),
        ('/b1', DateTime(2026, 12, 7), 1800),
        ('/b2', DateTime(2026, 12, 7), 600),
        ('/b1', DateTime(2026, 12, 12), 1200),
        ('/b3', DateTime(2026, 11, 30), 300),
      ]) {
        clock = day.add(const Duration(hours: 20));
        WebDavListenLog.onPlayerState(true, dav(path, 'a.mp3', bookName: '书$path'));
        clock = clock.add(Duration(seconds: seconds));
        WebDavListenLog.onPlayerState(false, dav(path, 'a.mp3', bookName: '书$path'));
      }
      clock = DateTime(2026, 12, 12, 23);
    });

    test('周一是一周的第一天', () {
      expect(WebDavListenLog.weekStart(DateTime(2026, 12, 12)), DateTime(2026, 12, 7)); // 周六
      expect(WebDavListenLog.weekStart(DateTime(2026, 12, 13)), DateTime(2026, 12, 7)); // 周日
      expect(WebDavListenLog.weekStart(DateTime(2026, 12, 14)), DateTime(2026, 12, 14)); // 周一
    });

    test('某天 / 某周 / 某月 / 某年', () {
      expect(WebDavListenLog.secondsOf(DateTime(2026, 12, 7)), 2400);
      expect(WebDavListenLog.secondsBetween(DateTime(2026, 12, 7), DateTime(2026, 12, 13)), 3600);
      expect(WebDavListenLog.secondsBetween(DateTime(2026, 12, 1), DateTime(2026, 12, 31)), 4200);
      expect(WebDavListenLog.secondsBetween(DateTime(2026, 11, 1), DateTime(2026, 11, 30)), 300);
      expect(WebDavListenLog.secondsBetween(DateTime(2026, 1, 1), DateTime(2026, 12, 31)), 4500);
    });

    test('某段时间里每本书各听了多久，听书天数，有记录的年份', () {
      final week = WebDavListenLog.bookSecondsBetween(DateTime(2026, 12, 7), DateTime(2026, 12, 13));
      expect(week, {'/b1': 3000, '/b2': 600});
      expect(WebDavListenLog.listenedDays(DateTime(2026, 12, 7), DateTime(2026, 12, 13)), 2);
      expect(WebDavListenLog.listenedDays(DateTime(2026, 12, 1), DateTime(2026, 12, 31)), 3);
      expect(WebDavListenLog.listenedDays(DateTime(2026, 10, 1), DateTime(2026, 10, 31)), 0);
      expect(WebDavListenLog.years(), [2026]);
    });

    test('连续天数：到某天为止每天都听才算；最长连续也一样', () {
      // 12-07、12-08、12-09 连续（上面只播了 12-07 和 12-12）→ 补两天。
      for (final day in [DateTime(2026, 12, 8), DateTime(2026, 12, 9)]) {
        clock = day.add(const Duration(hours: 20));
        WebDavListenLog.onPlayerState(true, dav('/b1', 'a.mp3'));
        clock = clock.add(const Duration(minutes: 5));
        WebDavListenLog.onPlayerState(false, dav('/b1', 'a.mp3'));
      }
      clock = DateTime(2026, 12, 12, 23);
      // 09 → 10、11 断了 → 12 当天有：连续 1 天。
      expect(WebDavListenLog.streakUntil(DateTime(2026, 12, 12)), 1);
      expect(WebDavListenLog.streakUntil(DateTime(2026, 12, 9)), 3);
      expect(WebDavListenLog.streakUntil(DateTime(2026, 12, 11)), 0, reason: '当天没听就是 0');
      // 全年最长的一段 = 07..09 的 3 天。
      expect(WebDavListenLog.longestStreakBetween(DateTime(2026, 1, 1), DateTime(2026, 12, 31)), 3);
    });

    test('某天的播放记录：早→晚排列，别天的不混进来', () {
      // 组的 setUp 里已经给 12-12 记过 /b1 的种子；这里用一本独立的书断言。
      clock = DateTime(2026, 12, 12, 9);
      WebDavListenLog.onPlayerState(true, dav('/z9', 'z.mp3'));
      WebDavListenLog.onPlayerState(false, dav('/z9', 'z.mp3'));
      clock = DateTime(2026, 12, 12, 21);
      WebDavListenLog.onPlayerState(true, dav('/z9', 'y.mp3'));
      WebDavListenLog.onPlayerState(false, dav('/z9', 'y.mp3'));
      clock = DateTime(2026, 12, 11, 21);
      WebDavListenLog.onPlayerState(true, dav('/z9', 'x.mp3'));
      WebDavListenLog.onPlayerState(false, dav('/z9', 'x.mp3'));
      clock = DateTime(2026, 12, 12, 23);

      final records = WebDavListenLog.recordsBetween(DateTime(2026, 12, 12), DateTime(2026, 12, 12));
      final mine = records.where((r) => r.bookPath == '/z9').map((r) => r.filePath).toList();
      expect(mine, ['z.mp3', 'y.mp3'], reason: '时间早→晚');
      expect(records.any((r) => r.filePath == 'x.mp3'), isFalse, reason: '前一天的不该混进来');
      expect(records.singleWhere((r) => r.filePath == 'z.mp3').at.hour, 9);
    });

    test('一条记录都没有时年份里也给个今年，日历才有地方落', () {
      WebDavListenLog.clearHistory();
      for (final key in ['webdav_history', 'webdav_listen_days', 'webdav_listen_books']) {
        SPUtils.prefs?.remove(key);
      }
      WebDavListenLog.resetCache();
      expect(WebDavListenLog.years(), [2026]);
    });
  });

  test('计时模块认的来源标识和播放模块的一致', () {
    expect(WebDavListenLog.sourceType, WebDavPlayback.sourceType);
  });
}
