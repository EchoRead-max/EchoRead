import 'package:echoread/business/player/playback_policy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// 纯规则层回归：播放行为不变量 + 重试决策状态机。
/// 无 IO、无播放器实例——全部决策可穷举验证。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlaybackPolicy.prevAction', () {
    test('已听 >5s → 回本集开头(不限集号)', () {
      expect(
        PlaybackPolicy.prevAction(delta: -1, index: 2, position: const Duration(seconds: 6)),
        PrevAction.replay,
      );
      expect(
        PlaybackPolicy.prevAction(delta: -1, index: 0, position: const Duration(seconds: 6)),
        PrevAction.replay,
      );
    });

    test('已听 ≤5s → 切上一集; 下一集永远是 previous 语义', () {
      expect(
        PlaybackPolicy.prevAction(delta: -1, index: 2, position: const Duration(seconds: 4)),
        PrevAction.previous,
      );
      expect(
        PlaybackPolicy.prevAction(delta: 1, index: 0, position: const Duration(seconds: 30)),
        PrevAction.previous,
      );
    });
  });

  group('PlaybackPolicy.pauseRewind', () {
    test('暂停 >10s 且位置 >4s → 回退 2s', () {
      final target = PlaybackPolicy.pauseRewind(
        pausedFor: const Duration(seconds: 11),
        position: const Duration(seconds: 42),
      );
      expect(target, const Duration(seconds: 40));
    });

    test('暂停 ≤10s / 位置 ≤4s / completed → 不回退', () {
      expect(
        PlaybackPolicy.pauseRewind(pausedFor: const Duration(seconds: 9), position: const Duration(seconds: 42)),
        isNull,
      );
      expect(
        PlaybackPolicy.pauseRewind(pausedFor: const Duration(seconds: 30), position: const Duration(seconds: 3)),
        isNull,
      );
      expect(
        PlaybackPolicy.pauseRewind(
          pausedFor: const Duration(seconds: 30),
          position: const Duration(seconds: 42),
          completed: true,
        ),
        isNull,
      );
    });

    test('回退不越零', () {
      expect(
        PlaybackPolicy.pauseRewind(pausedFor: const Duration(seconds: 30), position: const Duration(seconds: 5)),
        const Duration(seconds: 3),
      );
    });
  });

  group('PlaybackPolicy.outroArmed', () {
    final outro = const Duration(seconds: 30);
    final duration = const Duration(minutes: 20);

    test('正常起播(0)恒武装', () {
      expect(PlaybackPolicy.outroArmed(startPos: Duration.zero, duration: duration, outro: outro), isTrue);
    });

    test('起播点已落片尾窗口(留 1.5s 保护)→ 解除', () {
      // 20 分钟 - 28s > 30s+1.5s? 28s < 31.5s → 解除
      expect(
        PlaybackPolicy.outroArmed(startPos: duration - const Duration(seconds: 28), duration: duration, outro: outro),
        isFalse,
      );
    });

    test('起播点在片尾窗口外 → 武装', () {
      expect(
        PlaybackPolicy.outroArmed(startPos: duration - const Duration(seconds: 40), duration: duration, outro: outro),
        isTrue,
      );
    });

    test('duration 未知 → 武装(无信息不冒险)', () {
      expect(PlaybackPolicy.outroArmed(startPos: const Duration(seconds: 5), duration: null, outro: outro), isTrue);
    });
  });

  group('PlaybackPolicy.nextIndexAfterComplete', () {
    test('中间集 → 下一集; 末集 → 停', () {
      expect(
        PlaybackPolicy.nextIndexAfterComplete(
            currentIndex: 1, sequenceLength: 4, loopMode: LoopMode.off),
        2,
      );
      expect(
        PlaybackPolicy.nextIndexAfterComplete(
            currentIndex: 3, sequenceLength: 4, loopMode: LoopMode.off),
        isNull,
      );
    });

    test('loop.one → 停(平台原生单曲循环不会 completed, 兜底); loop.all 末集回 0', () {
      expect(
        PlaybackPolicy.nextIndexAfterComplete(
            currentIndex: 1, sequenceLength: 4, loopMode: LoopMode.one),
        isNull,
      );
      expect(
        PlaybackPolicy.nextIndexAfterComplete(
            currentIndex: 3, sequenceLength: 4, loopMode: LoopMode.all),
        0,
      );
    });

    test('currentIndex null / 空序列 → 停', () {
      expect(
        PlaybackPolicy.nextIndexAfterComplete(currentIndex: null, sequenceLength: 4, loopMode: LoopMode.off),
        isNull,
      );
      expect(
        PlaybackPolicy.nextIndexAfterComplete(currentIndex: 0, sequenceLength: 0, loopMode: LoopMode.off),
        isNull,
      );
    });
  });

  group('PlaybackPolicy.userPausedSince', () {
    final base = DateTime(2026, 12, 24, 10);
    test('错误后暂停且未再播放 → 是', () {
      expect(
        PlaybackPolicy.userPausedSince(
          pauseAt: base.add(const Duration(seconds: 5)),
          playAt: null,
          eventAt: base,
        ),
        isTrue,
      );
    });

    test('暂停发生在错误之前 → 否(与错误无关的旧暂停)', () {
      expect(
        PlaybackPolicy.userPausedSince(
          pauseAt: base.subtract(const Duration(seconds: 5)),
          playAt: null,
          eventAt: base,
        ),
        isFalse,
      );
    });

    test('暂停后又按了播放 → 否(意图已翻回播放)', () {
      expect(
        PlaybackPolicy.userPausedSince(
          pauseAt: base.add(const Duration(seconds: 5)),
          playAt: base.add(const Duration(seconds: 8)),
          eventAt: base,
        ),
        isFalse,
      );
    });

    test('没有暂停记录 → 否', () {
      expect(
        PlaybackPolicy.userPausedSince(pauseAt: null, playAt: null, eventAt: base),
        isFalse,
      );
    });
  });
}
