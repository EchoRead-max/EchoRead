import 'package:echoread/business/webdav/webdav_sort.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// 全仓库的冒烟测试（CI 的 `flutter test` 会跑全部测试文件）。
/// 上游自带的 counter widget 测试和本 App 完全无关，已替换成这个。
void main() {
  test('AppUi.formatBytes 可读、分档正确', () {
    expect(AppUi.formatBytes(0), '0 MB');
    expect(AppUi.formatBytes(512), contains('KB'));
    expect(AppUi.formatBytes(5 * 1024 * 1024), contains('MB'));
    expect(AppUi.formatBytes(2 * 1024 * 1024 * 1024), contains('GB'));
  });

  test('AppUi.formatDuration 不足 1 小时 mm:ss，超过 h:mm:ss', () {
    expect(AppUi.formatDuration(const Duration(seconds: 5)), '00:05');
    expect(AppUi.formatDuration(const Duration(minutes: 1, seconds: 5)), '01:05');
    expect(AppUi.formatDuration(const Duration(hours: 1)), '1:00:00');
  });

  test('自然排序可独立工作（详情见 webdav_sort_test）', () {
    final names = ['第10回.mp3', '第2回.mp3'];
    expect([...names]..sort(compareNames), ['第2回.mp3', '第10回.mp3']);
  });
}
