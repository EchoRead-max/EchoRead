import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Smart Rewind 非线性曲线、打断分档回退与 rewindSeconds 可调设置回归。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    AudioRouteGuard.interruptionDurationForTesting = null;
  });

  group('Smart Rewind 四次方缓出曲线', () {
    test('停顿时长越长回退越多，单调递增并在 1 小时处饱和', () {
      Duration rewindAt(int pauseSec, {int maxSec = 30}) {
        final target = PlaybackPolicy.smartRewindTarget(
          pausedFor: Duration(seconds: pauseSec),
          position: const Duration(minutes: 60),
          maxInterval: Duration(seconds: maxSec),
        );
        expect(target, isNotNull);
        return const Duration(minutes: 60) - target!;
      }

      final r2m = rewindAt(120);
      final r10m = rewindAt(600);
      final r30m = rewindAt(1800);
      final r1h = rewindAt(3600);
      final r3h = rewindAt(3 * 3600);
      expect(r10m > r2m, isTrue, reason: '10 分钟停顿的回退应大于 2 分钟停顿');
      expect(r30m > r10m, isTrue);
      expect(r1h > r30m, isTrue);
      expect(r1h, r3h, reason: '超过 1 小时饱和阈值后不再继续增长');
      expect(r1h.inSeconds, 30, reason: '1 小时停顿达到最大回退上限 maxInterval');
    });

    test('短停顿保底 2s，上限严格受 maxInterval 约束', () {
      // 1 分钟停顿：四次方缓出曲线 ease(60/3600)≈0.065，按 maxInterval=60s
      // 得到约 3.9s（高于 2s 保底、远低于 60s 上限）。
      final t = PlaybackPolicy.smartRewindTarget(
        pausedFor: const Duration(seconds: 60),
        position: const Duration(minutes: 10),
        maxInterval: const Duration(seconds: 60),
      );
      expect(t, const Duration(minutes: 10) - const Duration(milliseconds: 3901));

      final t2 = PlaybackPolicy.smartRewindTarget(
        pausedFor: const Duration(hours: 2),
        position: const Duration(minutes: 10),
        maxInterval: const Duration(seconds: 5),
      );
      expect(t2, const Duration(minutes: 10) - const Duration(seconds: 5));
    });

    test('不越过本章起点、不超过暂停时长；距章首 <0.1s 时跳过 seek', () {
      const chapterStart = Duration(seconds: 100);
      // 当前位于本章内第 8s：最多只能退 8s，不能退进上一章。
      final clamped = PlaybackPolicy.smartRewindTarget(
        pausedFor: const Duration(hours: 1),
        position: const Duration(seconds: 108),
        chapterStart: chapterStart,
        maxInterval: const Duration(seconds: 30),
      );
      expect(clamped, const Duration(seconds: 100));

      // 停在章首后仅 50ms（如章节末睡眠定时停在下一章起点旁）：回退 <0.1s 返回 null。
      final tiny = PlaybackPolicy.smartRewindTarget(
        pausedFor: const Duration(minutes: 30),
        position: const Duration(milliseconds: 100050),
        chapterStart: chapterStart,
        maxInterval: const Duration(seconds: 30),
      );
      expect(tiny, isNull);

      // 不在本章开头（position <= chapterStart）：不回退。
      expect(
        PlaybackPolicy.smartRewindTarget(
          pausedFor: const Duration(minutes: 10),
          position: chapterStart,
          chapterStart: chapterStart,
        ),
        isNull,
      );

      // 只暂停了 0.15s：回退不得超过暂停时长 0.15s。
      final shortPause = PlaybackPolicy.smartRewindTarget(
        pausedFor: const Duration(milliseconds: 150),
        position: const Duration(seconds: 50),
        maxInterval: const Duration(seconds: 30),
      );
      expect(shortPause, const Duration(milliseconds: 49850));
    });

    test('pauseRewind 支持自定义 minPause（与 WebDAV 1 分钟门槛同口径），默认仍为 10s', () {
      expect(
        PlaybackPolicy.pauseRewind(
          pausedFor: const Duration(seconds: 30),
          position: const Duration(seconds: 120),
          minPause: const Duration(minutes: 1),
        ),
        isNull,
        reason: '百度/非 WebDAV 传入 rewindThreshold(60s) 后 30s 停顿不回退',
      );
      expect(
        PlaybackPolicy.pauseRewind(
          pausedFor: const Duration(seconds: 70),
          position: const Duration(seconds: 120),
          minPause: const Duration(minutes: 1),
        ),
        isNotNull,
      );
    });

    test('原有 pauseRewind 短停顿契约兼容：11s 停顿仍回退 2s', () {
      expect(
        PlaybackPolicy.pauseRewind(
          pausedFor: const Duration(seconds: 11),
          position: const Duration(seconds: 42),
        ),
        const Duration(seconds: 40),
      );
      expect(
        PlaybackPolicy.pauseRewind(
          pausedFor: const Duration(minutes: 20),
          position: const Duration(seconds: 120),
          maxInterval: const Duration(seconds: 30),
        ),
        lessThan(const Duration(seconds: 120) - const Duration(seconds: 2)),
      );
    });
  });

  group('打断分档回退', () {
    test('短打断用 shortSkip、超过 longThreshold 用 longSkip，边界值 30s 仍算短打断', () {
      const pos = Duration(minutes: 10);
      expect(
        PlaybackPolicy.interruptionRewindTarget(interruptedFor: const Duration(seconds: 4), position: pos),
        pos - const Duration(seconds: 5),
      );
      expect(
        PlaybackPolicy.interruptionRewindTarget(interruptedFor: const Duration(seconds: 30), position: pos),
        pos - const Duration(seconds: 5),
      );
      expect(
        PlaybackPolicy.interruptionRewindTarget(interruptedFor: const Duration(seconds: 31), position: pos),
        pos - const Duration(seconds: 30),
      );
    });

    test('分档回退不越过本章起点；位置太靠近章首返回 null', () {
      const cs = Duration(seconds: 200);
      expect(
        PlaybackPolicy.interruptionRewindTarget(
          interruptedFor: const Duration(minutes: 5),
          position: const Duration(seconds: 212),
          chapterStart: cs,
        ),
        cs,
      );
      expect(
        PlaybackPolicy.interruptionRewindTarget(
          interruptedFor: const Duration(seconds: 2),
          position: const Duration(milliseconds: 200040),
          chapterStart: cs,
        ),
        isNull,
      );
    });

    test('AudioRouteGuard 的打断时长一次性消费，不会重复回退', () {
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 42);
      expect(AudioRouteGuard.consumeInterruptionDuration(), const Duration(seconds: 42));
      expect(AudioRouteGuard.consumeInterruptionDuration(), isNull);
    });

    test('AudioRouteGuard 超龄打断时长（默认 10s 未消费）被丢弃且不残留', () {
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 42);
      expect(
        AudioRouteGuard.consumeInterruptionDuration(
          now: () => DateTime.now().add(const Duration(seconds: 11)),
        ),
        isNull,
      );
      expect(AudioRouteGuard.consumeInterruptionDuration(), isNull);
    });

    test('AudioRouteGuard 窗口内（<10s）消费仍有效；主动暂停/播放清掉残留', () {
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 42);
      expect(
        AudioRouteGuard.consumeInterruptionDuration(
          now: () => DateTime.now().add(const Duration(seconds: 5)),
        ),
        const Duration(seconds: 42),
      );
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 42);
      AudioRouteGuard.noteUserPause();
      expect(AudioRouteGuard.consumeInterruptionDuration(), isNull);
    });
  });

  group('WebDavPrefs.rewindSeconds 持久化', () {
    test('默认 10s，写入后立即生效，非法值回退默认', () async {
      expect(WebDavPrefs.rewindSeconds, 10);
      WebDavPrefs.setRewindSeconds(30);
      expect(WebDavPrefs.rewindSeconds, 30);
      SPUtils.prefs?.setInt('webdav_rewind_seconds', 9999);
      expect(WebDavPrefs.rewindSeconds, WebDavPrefs.defaultRewindSeconds);
    });
  });
}
