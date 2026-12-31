import 'package:echoread/business/utils/page_jump_throttle.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PageJumpThrottle 600ms 页面跳转节流', () {
    test('默认窗口内同一 key 只放行一次，连点不会叠多个页面', () {
      var now = 0;
      final throttle = PageJumpThrottle(clockMs: () => now);
      expect(throttle.allow('player_page'), isTrue);
      now = 50;
      expect(throttle.allow('player_page'), isFalse);
      now = 599;
      expect(throttle.allow('player_page'), isFalse);
      now = 600;
      expect(throttle.allow('player_page'), isTrue);
    });

    test('不同 key 互不影响（详情页不同书/子目录连续点按不误伤）', () {
      var now = 100;
      final throttle = PageJumpThrottle(clockMs: () => now);
      expect(throttle.allow('detail:/a'), isTrue);
      expect(throttle.allow('detail:/b'), isTrue, reason: '不同子目录 path 是不同 key，允许正常下钻');
      expect(throttle.allow('detail:/a'), isFalse, reason: '同一本书 600ms 内连点只开一次');
      now = 701;
      expect(throttle.allow('detail:/a'), isTrue);
    });

    test('支持自定义窗口；重置单键不影响其他键；单调时钟回拨不依赖 wall clock', () {
      var now = 1000;
      final throttle = PageJumpThrottle(clockMs: () => now);
      const shortWindow = Duration(milliseconds: 100);
      expect(throttle.allow('a', window: shortWindow), isTrue);
      expect(throttle.allow('b', window: const Duration(seconds: 5)), isTrue);
      now = 1120;
      expect(throttle.allow('a', window: shortWindow), isTrue);
      throttle.reset('a');
      expect(throttle.allow('a', window: shortWindow), isTrue);
      expect(throttle.allow('b', window: const Duration(seconds: 5)), isFalse);
      throttle.reset();
      expect(throttle.allow('b'), isTrue);
    });
  });
}
