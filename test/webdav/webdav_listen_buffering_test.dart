import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_listen_log.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 缓冲/加载期收听时长不虚增、不重复写播放历史回归。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  var clock = DateTime(2026, 12, 31, 10);
  final today = DateTime(2026, 12, 31);

  MediaItem item(String file) => MediaItem(
        id: 'w_$file',
        title: file,
        extras: <String, dynamic>{
          'sourceType': WebDavPlayback.sourceType,
          'webdavBookPath': '/b1',
          'webdavBookName': '书',
          'webdavFilePath': file,
          'webdavScopeKey': 'scope1',
        },
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavListenLog.resetSession();
    WebDavListenLog.resetCache();
    WebDavListenLog.useTimer = false;
    clock = DateTime(2026, 12, 31, 10);
    WebDavListenLog.now = () => clock;
  });

  tearDown(() {
    WebDavListenLog.resetSession();
    WebDavListenLog.now = DateTime.now;
    WebDavListenLog.useTimer = true;
  });

  test('出声 10s → 缓冲 120s（含心跳）→ 再出声 5s：只记 15s 且播放历史不重复插入', () {
    final m = item('a.mp3');
    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 10));
    WebDavListenLog.onPlayerState(true, m, buffering: true);

    clock = clock.add(const Duration(seconds: 60));
    WebDavListenLog.heartbeat();
    clock = clock.add(const Duration(seconds: 60));
    WebDavListenLog.heartbeat();
    expect(WebDavListenLog.secondsOf(today), 10, reason: '缓冲期的 120 秒不能算进收听时长');

    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 5));
    WebDavListenLog.onPlayerState(false, m);

    expect(WebDavListenLog.secondsOf(today), 15);
    expect(WebDavListenLog.history(), hasLength(1), reason: '同一集缓冲恢复不能重复开历史条目');
  });

  test('反复多次卡顿缓冲只记出声时长；一开播就缓冲也准确起表', () {
    final m = item('b.mp3');
    // 一开播先缓冲 30s。
    WebDavListenLog.onPlayerState(true, m, buffering: true);
    clock = clock.add(const Duration(seconds: 30));
    WebDavListenLog.heartbeat();

    for (var i = 0; i < 4; i++) {
      WebDavListenLog.onPlayerState(true, m);
      clock = clock.add(const Duration(seconds: 3));
      WebDavListenLog.onPlayerState(true, m, buffering: true);
      clock = clock.add(const Duration(seconds: 40));
    }
    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 6));
    WebDavListenLog.onPlayerState(false, m);

    expect(WebDavListenLog.secondsOf(today), 18, reason: '4 段 × 3s + 最后 6s = 18s');
    expect(WebDavListenLog.history(), hasLength(1));
  });

  test('缓冲挂起态下暂停：进缓冲时因 5 分钟节流压在内存里的整秒也会强制落盘', () {
    final m = item('c.mp3');
    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 20));
    // 心跳把前 20s 写入内存（首次落盘后更新 _lastPersistAt）。
    WebDavListenLog.heartbeat();
    clock = clock.add(const Duration(seconds: 12));
    // 再出声 12s 后进入缓冲：这 12s 距上次落盘仅 12s（<5 分钟节流窗），只留在内存缓存里。
    WebDavListenLog.onPlayerState(true, m, buffering: true);
    clock = clock.add(const Duration(seconds: 45));
    WebDavListenLog.heartbeat();

    // 缓冲还没结束用户就暂停了：旧实现因 _segStart == null 提前 return 丢掉这 12s。
    WebDavListenLog.onPlayerState(false, m);
    // 清掉内存缓存模拟重启进程，从 SharedPreferences 重新读取。
    WebDavListenLog.resetCache();
    expect(WebDavListenLog.secondsOf(today), 32, reason: '20s + 进缓冲前的 12s 必须全部落盘');
    expect(WebDavListenLog.books()['/b1']?.seconds, 32);
  });

  test('缓冲恢复后继续出声再暂停：段身份不丢且计时连续准确', () {
    final m = item('d.mp3');
    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 8));
    WebDavListenLog.onPlayerState(true, m, buffering: true);
    clock = clock.add(const Duration(seconds: 60));
    WebDavListenLog.onPlayerState(true, m);
    clock = clock.add(const Duration(seconds: 7));
    WebDavListenLog.onPlayerState(false, m);

    WebDavListenLog.resetCache();
    expect(WebDavListenLog.secondsOf(today), 15);
    expect(WebDavListenLog.history(), hasLength(1));
  });
}
