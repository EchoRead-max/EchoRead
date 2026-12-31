import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_skip.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 跳过片头片尾的判断逻辑和每本书的设置存取。
void main() {
  const on = WebDavSkipSettings(
    introEnabled: true,
    introSeconds: 30,
    outroEnabled: true,
    outroSeconds: 20,
  );
  final twentyMinutes = const Duration(minutes: 20);

  group('跳片头', () {
    test('关着、没设置、位置已过片头：不跳', () {
      expect(
        skipIntroTargetMs(
          settings: null,
          position: Duration.zero,
          duration: null,
        ),
        isNull,
      );
      expect(
        skipIntroTargetMs(
          settings: const WebDavSkipSettings(),
          position: Duration.zero,
          duration: null,
        ),
        isNull,
      );
      const off = WebDavSkipSettings(introEnabled: false, introSeconds: 30);
      expect(
        skipIntroTargetMs(
          settings: off,
          position: Duration.zero,
          duration: null,
        ),
        isNull,
      );
      expect(
        skipIntroTargetMs(
          settings: on,
          position: const Duration(seconds: 30),
          duration: null,
        ),
        isNull,
      );
      expect(
        skipIntroTargetMs(
          settings: on,
          position: const Duration(minutes: 3),
          duration: null,
        ),
        isNull,
      );
    });

    test('片头范围内的位置：跳到片头结束处', () {
      expect(
        skipIntroTargetMs(
          settings: on,
          position: Duration.zero,
          duration: null,
        ),
        30000,
      );
      expect(
        skipIntroTargetMs(
          settings: on,
          position: const Duration(seconds: 10),
          duration: twentyMinutes,
        ),
        30000,
      );
    });

    test('片头设得比整集还长（或只差几秒）：不跳，那等于把整集跳掉', () {
      const long = WebDavSkipSettings(introEnabled: true, introSeconds: 300);
      expect(
        skipIntroTargetMs(
          settings: long,
          position: Duration.zero,
          duration: const Duration(seconds: 120),
        ),
        isNull,
      );
      expect(
        skipIntroTargetMs(
          settings: long,
          position: Duration.zero,
          duration: const Duration(seconds: 302),
        ),
        isNull,
      );
      expect(
        skipIntroTargetMs(
          settings: long,
          position: Duration.zero,
          duration: const Duration(seconds: 320),
        ),
        300000,
      );
    });
  });

  group('片尾跳下一集', () {
    test('窗口内且还有下一集：跳', () {
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes - const Duration(seconds: 20),
          duration: twentyMinutes,
          armed: true,
          hasNext: true,
        ),
        isTrue,
      );
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes - const Duration(seconds: 5),
          duration: twentyMinutes,
          armed: true,
          hasNext: true,
        ),
        isTrue,
      );
    });

    test('窗口外、没下一集、不知道时长、已经播完：都不跳', () {
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes - const Duration(seconds: 21),
          duration: twentyMinutes,
          armed: true,
          hasNext: true,
        ),
        isFalse,
      );
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes - const Duration(seconds: 10),
          duration: twentyMinutes,
          armed: true,
          hasNext: false,
        ),
        isFalse,
      );
      expect(
        shouldSkipOutro(
          settings: on,
          position: Duration.zero,
          duration: Duration.zero,
          armed: true,
          hasNext: true,
        ),
        isFalse,
      );
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes,
          duration: twentyMinutes,
          armed: true,
          hasNext: true,
        ),
        isFalse,
      );
    });

    test('差一点点播完时不抢：让它自然切集', () {
      expect(
        shouldSkipOutro(
          settings: on,
          position: twentyMinutes - const Duration(milliseconds: 100),
          duration: twentyMinutes,
          armed: true,
          hasNext: true,
        ),
        isFalse,
      );
    });

    test('片头 + 片尾把整集占满：不跳（否则刚跳完片头就被送走）', () {
      const full = WebDavSkipSettings(
        introEnabled: true,
        introSeconds: 30,
        outroEnabled: true,
        outroSeconds: 60,
      );
      expect(
        shouldSkipOutro(
          settings: full,
          position: const Duration(seconds: 55),
          duration: const Duration(seconds: 90),
          armed: true,
          hasNext: true,
        ),
        isFalse,
      );
      // 只剩很少一点可听的时间但不至于为零：按用户设的来。
      const tight = WebDavSkipSettings(
        introEnabled: true,
        introSeconds: 30,
        outroEnabled: true,
        outroSeconds: 40,
      );
      expect(
        shouldSkipOutro(
          settings: tight,
          position: const Duration(seconds: 55),
          duration: const Duration(seconds: 90),
          armed: true,
          hasNext: true,
        ),
        isTrue,
      );
      // 不开片头就没这个问题。
      const noIntro = WebDavSkipSettings(outroEnabled: true, outroSeconds: 40);
      expect(
        shouldSkipOutro(
          settings: noIntro,
          position: const Duration(seconds: 55),
          duration: const Duration(seconds: 90),
          armed: true,
          hasNext: true,
        ),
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
    final loose = WebDavSkipSettings.fromJson({
      'i': true,
      'is': 15.0,
      'o': true,
      'os': 'x',
    })!;
    expect(loose.introSeconds, 15);
    expect(loose.outroSeconds, 0);
  });

  test('设置面板落盘：关掉开关也保留秒数，重新打开不是「0 秒空转」', () {
    // 关掉片头开关：秒数必须留着（是否生效由 enabled 控制），否则下次打开
    // 面板时「已启用 + 0 秒」等于没开。
    final off = WebDavSkipSettings.compose(
      introEnabled: false,
      introSeconds: 30,
      outroEnabled: true,
      outroSeconds: 20,
      skipSilence: false,
      loudnessNormalize: false,
      volumeBoostLevel: 0,
      voiceEnhance: false,
    );
    expect(off.introEnabled, isFalse);
    expect(off.introSeconds, 30, reason: '关开关不能把秒数清零');
    expect(off.outroSeconds, 20);
    // 只要还有别的设置开着，这份设置就要落盘（isEmpty 为假），所以秒数
    // 必须真的被保留下来。
    expect(off.isEmpty, isFalse);
    final roundTrip = WebDavSkipSettings.fromJson(off.toJson())!;
    expect(roundTrip.introSeconds, 30);

    // 打开开关时把历史遗留的 0 / 过小值补回默认值。
    expect(WebDavSkipSettings.normalizeOnEnable(0, fallback: 30), 30);
    expect(WebDavSkipSettings.normalizeOnEnable(3, fallback: 30, min: 5), 30);
    expect(WebDavSkipSettings.normalizeOnEnable(5, fallback: 30, min: 5), 5);
    expect(WebDavSkipSettings.normalizeOnEnable(45, fallback: 30, min: 5), 45);
  });

  test('每本书各存各的；全关等于清掉', () async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    expect(WebDavStore.loadSkip('/a'), isNull);
    WebDavStore.saveSkip('/a', on);
    WebDavStore.saveSkip(
      '/b',
      const WebDavSkipSettings(introEnabled: true, introSeconds: 15),
    );
    expect(WebDavStore.loadSkip('/a')!.introSeconds, 30);
    expect(WebDavStore.loadSkip('/a')!.outroSeconds, 20);
    expect(WebDavStore.loadSkip('/b')!.introSeconds, 15);
    expect(WebDavStore.loadSkip('/b')!.outroEnabled, isFalse);
    expect(WebDavStore.loadSkip('/c'), isNull);
    WebDavStore.saveSkip('/a', const WebDavSkipSettings());
    expect(WebDavStore.loadSkip('/a'), isNull);
  });

  test('按书库隔离：不同 scope 的同路径书互不串设置', () async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavStore.saveSkip('/a', on, scopeKey: 'aaaa1111');
    WebDavStore.saveSkip(
      '/a',
      const WebDavSkipSettings(outroEnabled: true, outroSeconds: 5),
      scopeKey: 'bbbb2222',
    );
    expect(WebDavStore.loadSkip('/a', scopeKey: 'aaaa1111')!.introSeconds, 30);
    expect(WebDavStore.loadSkip('/a', scopeKey: 'aaaa1111')!.outroSeconds, 20);
    expect(
      WebDavStore.loadSkip('/a', scopeKey: 'bbbb2222')!.introEnabled,
      isFalse,
    );
    expect(WebDavStore.loadSkip('/a', scopeKey: 'bbbb2222')!.outroSeconds, 5);
    expect(WebDavStore.loadSkip('/a', scopeKey: 'cccc3333'), isNull);

    WebDavStore.clearSkip('/a', scopeKey: 'aaaa1111');
    expect(WebDavStore.loadSkip('/a', scopeKey: 'aaaa1111'), isNull);
    expect(
      WebDavStore.loadSkip('/a', scopeKey: 'bbbb2222')!.outroSeconds,
      5,
      reason: '清一个书库不能动另一个',
    );
  });

  test('显式读写别的书库不碰当前书库的旧版平铺设置', () async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavStore.saveSkip('/a', on);
    final legacyKey = 'webdav_skip_/a';
    expect(SPUtils.prefs!.getString(legacyKey), isNotNull);

    expect(
      WebDavStore.loadSkip('/a', scopeKey: 'other111'),
      isNull,
      reason: '别的书库不能借到当前书库的旧版平铺设置',
    );
    WebDavStore.saveSkip(
      '/a',
      const WebDavSkipSettings(introEnabled: true, introSeconds: 15),
      scopeKey: 'other111',
    );
    expect(
      SPUtils.prefs!.getString(legacyKey),
      isNotNull,
      reason: '写别的书库不能删当前书库的旧设置',
    );
    expect(
      WebDavStore.loadSkip('/a')!.introSeconds,
      30,
      reason: '当前书库原设置不能被串改',
    );

    WebDavStore.clearSkip('/a', scopeKey: 'other111');
    expect(
      SPUtils.prefs!.getString(legacyKey),
      isNotNull,
      reason: '清别的书库不能删当前书库的旧设置',
    );
    expect(WebDavStore.loadSkip('/a')!.introSeconds, 30);
  });

  test('音量增益/语音增强：序列化 round trip 与增益阈值', () {
    const settings = WebDavSkipSettings(
      volumeBoostLevel: 2,
      voiceEnhance: true,
    );
    final restored = WebDavSkipSettings.fromJson(settings.toJson())!;
    expect(restored.volumeBoostLevel, 2);
    expect(restored.voiceEnhance, isTrue);

    final clamped = WebDavSkipSettings.fromJson({'vb': 9, 've': 1})!;
    expect(clamped.volumeBoostLevel, 2, reason: '越界钳到 0..2');
    expect(clamped.voiceEnhance, isFalse, reason: '非 true 一律 false');

    expect(volumeBoostGainDb(null, boostLevel: 1), isNull);
    expect(volumeBoostGainDb(-30, boostLevel: 0), isNull);
    expect(volumeBoostGainDb(-30, boostLevel: 1), closeTo(8, 0.01));
    expect(volumeBoostGainDb(-30, boostLevel: 2), closeTo(2, 0.01));
  });

  test('outroArmed：起播点已落片尾窗口内 → 本次禁用片尾跳过', () {
    const twentyMinutes = Duration(minutes: 20);
    final on = const WebDavSkipSettings(
      introEnabled: true,
      introSeconds: 30,
      outroEnabled: true,
      outroSeconds: 30,
    );
    // armed=false：哪怕位置已在片尾窗口内也不跳。
    expect(
      shouldSkipOutro(
        settings: on,
        position: twentyMinutes - const Duration(seconds: 10),
        duration: twentyMinutes,
        armed: false,
        hasNext: true,
      ),
      isFalse,
      reason: '从片尾附近恢复收听时，不被立刻踢去下一集',
    );
    // armed=true：同一位置正常跳。
    expect(
      shouldSkipOutro(
        settings: on,
        position: twentyMinutes - const Duration(seconds: 10),
        duration: twentyMinutes,
        armed: true,
        hasNext: true,
      ),
      isTrue,
    );
  });
}
