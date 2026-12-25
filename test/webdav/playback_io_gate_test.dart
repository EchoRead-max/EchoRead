import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:flutter_test/flutter_test.dart';

/// 播放优先闸门：起播缓冲时缓存让路，但不能把缓存永久堵死。
void main() {
  setUp(PlaybackIoGate.resetForTesting);
  tearDown(PlaybackIoGate.resetForTesting);

  test('闸门打开前一直等待：起播缓冲结束才放缓存继续', () async {
    PlaybackIoGate.setAwaitingPlayback(true);
    var done = false;
    final wait = PlaybackIoGate.waitUntilIdle().then((_) => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(done, isFalse, reason: '播放器还在缓冲，缓存不能开跑');
    PlaybackIoGate.setAwaitingPlayback(false);
    await wait;
    expect(done, isTrue);
  });

  test('播放器卡在缓冲里时超时放行，不把缓存永久堵住', () async {
    PlaybackIoGate.setAwaitingPlayback(true);
    final watch = Stopwatch()..start();
    await PlaybackIoGate.waitUntilIdle(timeout: const Duration(milliseconds: 200));
    watch.stop();
    expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(180));
    expect(PlaybackIoGate.awaitingPlayback, isTrue, reason: '超时只是放行这一次，不假设播放器已恢复');
  });

  test('任务被取消时立即返回，不陪满超时', () async {
    PlaybackIoGate.setAwaitingPlayback(true);
    final watch = Stopwatch()..start();
    await PlaybackIoGate.waitUntilIdle(
      timeout: const Duration(seconds: 15),
      shouldAbort: () => true,
    );
    watch.stop();
    expect(watch.elapsedMilliseconds, lessThan(500));
  });

  test('闸门本来就开着：立即返回，不引入额外延迟', () async {
    final watch = Stopwatch()..start();
    await PlaybackIoGate.waitUntilIdle();
    watch.stop();
    expect(watch.elapsedMilliseconds, lessThan(100));
  });
}
