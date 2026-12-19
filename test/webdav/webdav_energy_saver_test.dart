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
}
