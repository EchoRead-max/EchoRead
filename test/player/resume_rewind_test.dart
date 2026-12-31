import 'package:echoread/business/player/audio_route_guard.dart';
import 'package:echoread/business/player/playback_policy.dart';
import 'package:echoread/business/player/resume_rewind.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 统一恢复回退追踪器与共享策略回归：WebDAV 与百度/普通队列共用同一基线状态源。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    AudioRouteGuard.interruptionDurationForTesting = null;
    ResumeRewindCoordinator.resetForTesting();
    WebDavPrefs.setAutoRewind(true);
    WebDavPrefs.setRewindSeconds(10);
  });

  tearDown(() {
    AudioRouteGuard.interruptionDurationForTesting = null;
    ResumeRewindCoordinator.resetForTesting();
  });

  group('ResumeRewindTracker 单一基线状态机', () {
    test('同一集重复 ready 保留首次暂停时刻，换集重新计时', () {
      final tracker = ResumeRewindTracker();
      final t0 = DateTime(2026, 12, 31, 10, 0, 0);
      tracker.notePaused(now: t0, itemId: 'ep1');
      tracker.notePaused(now: t0.add(const Duration(seconds: 20)), itemId: 'ep1');
      expect(tracker.pausedAt, t0, reason: '同一集重复暂停事件不能把基线往后推');
      expect(tracker.pausedItemId, 'ep1');

      final t1 = t0.add(const Duration(minutes: 2));
      tracker.notePaused(now: t1, itemId: 'ep2');
      expect(tracker.pausedAt, t1);
      expect(tracker.pausedItemId, 'ep2');
    });

    test('consumePause 严格校验条目且一次性消费（不命中也清空）', () {
      final tracker = ResumeRewindTracker();
      final t0 = DateTime(2026, 12, 31, 10, 0, 0);
      tracker.notePaused(now: t0, itemId: 'ep1');

      // 切到 ep2 后恢复：不命中 ep1 的暂停基线，且 ep1 的基线被清掉。
      final mismatch = tracker.consumePause(
        now: t0.add(const Duration(minutes: 5)),
        itemId: 'ep2',
      );
      expect(mismatch, isNull);
      expect(tracker.pausedAt, isNull);

      tracker.notePaused(now: t0, itemId: 'ep1');
      final hit = tracker.consumePause(
        now: t0.add(const Duration(minutes: 2)),
        itemId: 'ep1',
      );
      expect(hit, const Duration(minutes: 2));
      expect(tracker.pausedAt, isNull, reason: '基线只能消费一次，不能叠加到下次播放');
    });

    test('restoreBaseline 支持冷启恢复用上次落盘时间预置基线', () {
      final tracker = ResumeRewindTracker();
      final savedAt = DateTime.now().subtract(const Duration(minutes: 10));
      tracker.restoreBaseline(pausedAt: savedAt, itemId: 'ep0');
      final pausedFor = tracker.consumePause(now: DateTime.now(), itemId: 'ep0');
      expect(pausedFor, isNotNull);
      expect(pausedFor!.inSeconds, greaterThanOrEqualTo(599));
    });
  });

  group('PlaybackPolicy 统一恢复回退与 completed 睡眠阻断', () {
    test('resumeRewindTarget 打断优先且不叠加普通暂停回退', () {
      const pos = Duration(minutes: 10);
      final t = PlaybackPolicy.resumeRewindTarget(
        position: pos,
        interruptedFor: const Duration(seconds: 45),
        pausedFor: const Duration(minutes: 10),
      );
      expect(t, pos - const Duration(seconds: 30), reason: '45s 长打断回退 30s，而不是再叠 Smart Rewind');
    });

    test('resumeRewindTarget 非打断遵循 minPause 门槛、maxInterval 上限与 completed 排除', () {
      const pos = Duration(seconds: 200);
      expect(
        PlaybackPolicy.resumeRewindTarget(
          position: pos,
          pausedFor: const Duration(seconds: 59),
          minPause: const Duration(minutes: 1),
          maxInterval: const Duration(seconds: 20),
        ),
        isNull,
      );
      final target = PlaybackPolicy.resumeRewindTarget(
        position: pos,
        pausedFor: const Duration(minutes: 10),
        minPause: const Duration(minutes: 1),
        maxInterval: const Duration(seconds: 20),
      );
      // 10 分钟停顿在 1 小时饱和的四次方缓出曲线下约回退 10.355s（<20s 上限）。
      expect(target, pos - const Duration(milliseconds: 10355));
      expect(
        PlaybackPolicy.resumeRewindTarget(
          position: pos,
          interruptedFor: const Duration(seconds: 40),
          completed: true,
        ),
        isNull,
      );
    });

    test('blocksCompletedAdvance 真值表', () {
      expect(PlaybackPolicy.blocksCompletedAdvance(chapterEndArmed: false, stoppedByTimer: false), isFalse);
      expect(PlaybackPolicy.blocksCompletedAdvance(chapterEndArmed: true, stoppedByTimer: false), isTrue);
      expect(PlaybackPolicy.blocksCompletedAdvance(chapterEndArmed: false, stoppedByTimer: true), isTrue);
      expect(PlaybackPolicy.blocksCompletedAdvance(chapterEndArmed: true, stoppedByTimer: true), isTrue);
    });
  });

  group('ResumeRewindCoordinator 非 WebDAV 统一驱动', () {
    test('短停顿不 seek，超 60s 停顿按 Smart Rewind 回退且基线一次清空', () {
      final t0 = DateTime(2026, 12, 31, 10, 0, 0);
      var now = t0;
      final seeks = <Duration>[];
      PlayerState st(bool playing) => PlayerState(playing, ProcessingState.ready);

      // 进入在播态。
      ResumeRewindCoordinator.trackState(st(true), clock: () => now, position: const Duration(seconds: 120), itemId: 'baidu_1', onSeek: seeks.add);
      // 暂停 30s 后恢复：< 60s 门槛，不回退。
      ResumeRewindCoordinator.trackState(st(false), clock: () => now, position: const Duration(seconds: 120), itemId: 'baidu_1', onSeek: seeks.add);
      now = t0.add(const Duration(seconds: 30));
      ResumeRewindCoordinator.trackState(st(true), clock: () => now, position: const Duration(seconds: 120), itemId: 'baidu_1', onSeek: seeks.add);
      expect(seeks, isEmpty);
      expect(ResumeRewindTracker.shared.pausedAt, isNull);

      // 再暂停 6 分钟后恢复：按 rewindSeconds=10 的四次方缓出回退（>2s 保底且 <10s 上限）。
      ResumeRewindCoordinator.trackState(st(false), clock: () => now, position: const Duration(seconds: 120), itemId: 'baidu_1', onSeek: seeks.add);
      now = now.add(const Duration(minutes: 6));
      ResumeRewindCoordinator.trackState(st(true), clock: () => now, position: const Duration(seconds: 120), itemId: 'baidu_1', onSeek: seeks.add);
      expect(seeks, hasLength(1));
      final rewindBy = const Duration(seconds: 120) - seeks.single;
      expect(rewindBy.inSeconds, greaterThan(2));
      expect(rewindBy <= const Duration(seconds: 10), isTrue);
      expect(ResumeRewindTracker.shared.pausedAt, isNull);
    });

    test('来电打断后无 ready 暂停基线也按打断分档回退，且打断时长不残留', () {
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 35);
      final seeks = <Duration>[];
      ResumeRewindCoordinator.trackState(
        PlayerState(true, ProcessingState.ready),
        position: const Duration(minutes: 10),
        itemId: 'baidu_2',
        onSeek: seeks.add,
      );
      expect(seeks, [const Duration(minutes: 10) - const Duration(seconds: 30)]);
      expect(AudioRouteGuard.consumeInterruptionDuration(), isNull);
    });

    test('autoRewind 关闭时不回退，但基线与打断时长都消费掉不污染下次播放', () {
      WebDavPrefs.setAutoRewind(false);
      final t0 = DateTime(2026, 12, 31, 10, 0, 0);
      var now = t0;
      final seeks = <Duration>[];
      PlayerState st(bool playing) => PlayerState(playing, ProcessingState.ready);

      ResumeRewindCoordinator.trackState(st(true), clock: () => now, position: const Duration(seconds: 300), itemId: 'baidu_3', onSeek: seeks.add);
      ResumeRewindCoordinator.trackState(st(false), clock: () => now, position: const Duration(seconds: 300), itemId: 'baidu_3', onSeek: seeks.add);
      now = now.add(const Duration(minutes: 5));
      AudioRouteGuard.interruptionDurationForTesting = const Duration(seconds: 40);
      ResumeRewindCoordinator.trackState(st(true), clock: () => now, position: const Duration(seconds: 300), itemId: 'baidu_3', onSeek: seeks.add);
      expect(seeks, isEmpty);
      expect(ResumeRewindTracker.shared.pausedAt, isNull);
      expect(AudioRouteGuard.consumeInterruptionDuration(), isNull, reason: '关闭回退开关时打断时长同样不能残留');
    });
  });
}
