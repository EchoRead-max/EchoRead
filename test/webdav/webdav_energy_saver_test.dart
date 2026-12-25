import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_energy_saver.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 低电量模式感知：通道拿不到时一律当「不在低电量」（行为和从前一样）；
/// 总开关关掉时低电量也不让路；自动下载的闸口据此放行/拦住。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavPrefs.setEnergySaver(true);
    WebDavEnergySaver.resetForTesting();
    await WebDavNetwork.resetForTesting();
    WebDavNetwork.status.value = WebDavNetworkType.wifi;
  });

  tearDown(() async {
    WebDavEnergySaver.resetForTesting();
    await WebDavNetwork.resetForTesting();
  });

  test('总开关 + 低电量状态一起决定要不要让路', () {
    expect(WebDavEnergySaver.blocking, isFalse, reason: '默认不在低电量');

    WebDavEnergySaver.overrideForTesting = () => true;
    expect(WebDavEnergySaver.blocking, isTrue);

    WebDavPrefs.setEnergySaver(false);
    expect(WebDavEnergySaver.blocking, isFalse, reason: '总开关关了就不让路');
  });

  test('原生推来的变化会更新状态；ensureFresh 走 override', () {
    WebDavEnergySaver.overrideForTesting = () => true;
    WebDavEnergySaver.applyForTesting(false);
    expect(WebDavEnergySaver.lowPower.value, isFalse, reason: '推什么是什么');
    WebDavEnergySaver.applyForTesting(true);
    expect(WebDavEnergySaver.lowPower.value, isTrue);
    WebDavEnergySaver.ensureFresh();
    expect(WebDavEnergySaver.lowPower.value, isTrue);
  });

  test('测试环境里没有通道：init 完仍当「不在低电量」，行为和从前一样', () async {
    await WebDavEnergySaver.init();
    expect(WebDavEnergySaver.lowPower.value, isFalse);
    expect(WebDavEnergySaver.blocking, isFalse);
    // 再刷一次也不抛、不翻状态。
    WebDavEnergySaver.ensureFresh();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(WebDavEnergySaver.lowPower.value, isFalse);
  });

  test('自动下载的闸口：低电量时拦住，不在低电量时照常放行', () {
    WebDavEnergySaver.overrideForTesting = () => true;
    expect(WebDavNetwork.allowsAutoDownload(), isFalse, reason: 'Wi-Fi 也拦：低电量时后台下载让路');

    WebDavEnergySaver.overrideForTesting = null;
    expect(WebDavNetwork.allowsAutoDownload(), isTrue, reason: 'Wi-Fi 照常');
  });

  test('智能节能：电量低且没充电、或设备明显发热时让路；关掉开关就不让路', () {
    WebDavPrefs.setSmartPower(true);
    WebDavEnergySaver.applyPowerForTesting(level: 10, charging: false, thermal: 0);
    expect(WebDavEnergySaver.blocking, isTrue);

    WebDavEnergySaver.applyPowerForTesting(level: 10, charging: true);
    expect(WebDavEnergySaver.blocking, isFalse, reason: '在充电就不算电量焦虑');

    WebDavEnergySaver.applyPowerForTesting(level: 80, charging: false, thermal: 2);
    expect(WebDavEnergySaver.blocking, isTrue, reason: '设备明显发热也让路');

    WebDavPrefs.setSmartPower(false);
    expect(WebDavEnergySaver.blocking, isFalse);
  });

  test('智能节能命中/解除会发 powerRevision 通知，下载队列能立即中止正在跑的自动缓存', () {
    WebDavPrefs.setSmartPower(true);
    var notifications = 0;
    void listener() => notifications++;
    WebDavEnergySaver.powerRevision.addListener(listener);
    addTearDown(() => WebDavEnergySaver.powerRevision.removeListener(listener));

    WebDavEnergySaver.applyPowerForTesting(level: 80, charging: false, thermal: 0);
    expect(notifications, 0);
    expect(WebDavNetwork.allowsAutoDownload(), isTrue);

    // 电量掉到 ≤15% 且没充电：必须立刻通知，不能等当前文件传完。
    WebDavEnergySaver.applyPowerForTesting(level: 10, charging: false, thermal: 0);
    expect(notifications, 1);
    expect(WebDavEnergySaver.smartPowerBlocking, isTrue);
    expect(WebDavNetwork.allowsAutoDownload(), isFalse);

    // 插上充电恢复：同样通知让队列重新放行。
    WebDavEnergySaver.applyPowerForTesting(level: 10, charging: true, thermal: 0);
    expect(notifications, 2);
    expect(WebDavNetwork.allowsAutoDownload(), isTrue);

    // 用户在设置里切换总开关：也要通知队列。
    WebDavEnergySaver.notifySettingsChanged();
    expect(notifications, 3);
  });

  test('节能统计：暂停次数可累加，低电量时长不抛异常', () {
    WebDavEnergySaver.noteAutoPaused();
    WebDavEnergySaver.noteAutoPaused();
    expect(WebDavEnergySaver.autoPausedCount, 2);
    WebDavEnergySaver.applyForTesting(true);
    expect(WebDavEnergySaver.lowPower.value, isTrue);
    WebDavEnergySaver.applyForTesting(false);
    expect(WebDavEnergySaver.lowPowerMinutes, greaterThanOrEqualTo(0));
  });
}
