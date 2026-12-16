import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 跳过片头片尾的判断逻辑和每本书的设置存取。
void main() {
  const on = WebDavSkipSettings(introEnabled: true, introSeconds: 30, outroEnabled: true, outroSeconds: 20);
  final twentyMinutes = const Duration(minutes: 20);

  group('跳片头', () {
    test('关着、没设置、位置已过片头：不跳', () {
      expect(skipIntroTargetMs(settings: null, position: Duration.zero, duration: null), isNull);
      expect(skipIntroTargetMs(settings: const WebDavSkipSettings(), position: Duration.zero, duration: null), isNull);
      const off = WebDavSkipSettings(introEnabled: false, introSeconds: 30);
      expect(skipIntroTargetMs(settings: off, position: Duration.zero, duration: null), isNull);
      expect(skipIntroTargetMs(settings: on, position: const Duration(seconds: 30), duration: null), isNull);
      expect(skipIntroTargetMs(settings: on, position: const Duration(minutes: 3), duration: null), isNull);
    });

    test('片头范围内的位置：跳到片头结束处', () {
      expect(skipIntroTargetMs(settings: on, position: Duration.zero, duration: null), 30000);
      expect(skipIntroTargetMs(settings: on, position: const Duration(seconds: 10), duration: twentyMinutes), 30000);
    });

    test('片头设得比整集还长（或只差几秒）：不跳，那等于把整集跳掉', () {
      const long = WebDavSkipSettings(introEnabled: true, introSeconds: 300);
      expect(skipIntroTargetMs(settings: long, position: Duration.zero, duration: const Duration(seconds: 120)), isNull);
      expect(skipIntroTargetMs(settings: long, position: Duration.zero, duration: const Duration(seconds: 302)), isNull);
      expect(skipIntroTargetMs(settings: long, position: Duration.zero, duration: const Duration(seconds: 320)), 300000);
    });
  });

  group('片尾跳下一集', () {
    test('窗口内且还有下一集：跳', () {
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes - const Duration(seconds: 20), duration: twentyMinutes, hasNext: true),
        isTrue,
      );
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes - const Duration(seconds: 5), duration: twentyMinutes, hasNext: true),
        isTrue,
      );
    });

    test('窗口外、没下一集、不知道时长、已经播完：都不跳', () {
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes - const Duration(seconds: 21), duration: twentyMinutes, hasNext: true),
        isFalse,
      );
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes - const Duration(seconds: 10), duration: twentyMinutes, hasNext: false),
        isFalse,
      );
      expect(shouldSkipOutro(settings: on, position: Duration.zero, duration: Duration.zero, hasNext: true), isFalse);
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes, duration: twentyMinutes, hasNext: true),
        isFalse,
      );
    });

    test('差一点点播完时不抢：让它自然切集', () {
      expect(
        shouldSkipOutro(settings: on, position: twentyMinutes - const Duration(milliseconds: 100), duration: twentyMinutes, hasNext: true),
        isFalse,
      );
    });

    test('片头 + 片尾把整集占满：不跳（否则刚跳完片头就被送走）', () {
      const full = WebDavSkipSettings(introEnabled: true, introSeconds: 30, outroEnabled: true, outroSeconds: 60);
      expect(
        shouldSkipOutro(settings: full, position: const Duration(seconds: 55), duration: const Duration(seconds: 90), hasNext: true),
        isFalse,
      );
      // 只剩很少一点可听的时间但不至于为零：按用户设的来。
      const tight = WebDavSkipSettings(introEnabled: true, introSeconds: 30, outroEnabled: true, outroSeconds: 40);
      expect(
        shouldSkipOutro(settings: tight, position: const Duration(seconds: 55), duration: const Duration(seconds: 90), hasNext: true),
        isTrue,
      );
      // 不开片头就没这个问题。
      const noIntro = WebDavSkipSettings(outroEnabled: true, outroSeconds: 40);
      expect(
        shouldSkipOutro(settings: noIntro, position: const Duration(seconds: 55), duration: const Duration(seconds: 90), hasNext: true),
        isTrue,
      );
    });
  });

  test('设置 JSON 存取一致；非法输入按没设置算', () {
    final restored = WebDavSkipSettings.fromJson(on.toJson())!;
    expect(restored.introEnabled, isTrue);
    expect(restored.introSeconds, 30);
    expect(restored.outroSeconds, 20);
    expect(WebDavSkipSettings.fromJson('not a map'), isNull);
    expect(WebDavSkipSettings.fromJson(null), isNull);
    // 数字被存成了别的类型（旧手写数据）也能读
    final loose = WebDavSkipSettings.fromJson({'i': true, 'is': 15.0, 'o': true, 'os': 'x'})!;
    expect(loose.introSeconds, 15);
    expect(loose.outroSeconds, 0);
  });

  test('每本书各存各的；全关等于清掉', () async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    expect(WebDavStore.loadSkip('/a'), isNull);
    WebDavStore.saveSkip('/a', on);
    WebDavStore.saveSkip('/b', const WebDavSkipSettings(introEnabled: true, introSeconds: 15));
    expect(WebDavStore.loadSkip('/a')!.introSeconds, 30);
    expect(WebDavStore.loadSkip('/a')!.outroSeconds, 20);
    expect(WebDavStore.loadSkip('/b')!.introSeconds, 15);
    expect(WebDavStore.loadSkip('/b')!.outroEnabled, isFalse);
    expect(WebDavStore.loadSkip('/c'), isNull);
    WebDavStore.saveSkip('/a', const WebDavSkipSettings());
    expect(WebDavStore.loadSkip('/a'), isNull);
  });
}
