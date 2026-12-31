import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 自动缓存的网络白名单：不确定网络类型时宁可不下载，也别跑计费流量。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    WebDavNetwork.status.value = WebDavNetworkType.unknown;
  });

  tearDown(() {
    WebDavNetwork.status.value = WebDavNetworkType.unknown;
  });

  bool allowed(WebDavNetworkType type, {required bool wifiOnly}) {
    WebDavNetwork.status.value = type;
    WebDavPrefs.setWifiOnly(wifiOnly);
    return WebDavNetwork.allowsAutoDownload();
  }

  test('unknown：不管「仅 Wi-Fi」开关都禁止自动缓存', () {
    expect(allowed(WebDavNetworkType.unknown, wifiOnly: true), isFalse);
    expect(allowed(WebDavNetworkType.unknown, wifiOnly: false), isFalse);
  });

  test('offline：永远禁止', () {
    expect(allowed(WebDavNetworkType.offline, wifiOnly: true), isFalse);
    expect(allowed(WebDavNetworkType.offline, wifiOnly: false), isFalse);
  });

  test('wifi：永远允许', () {
    expect(allowed(WebDavNetworkType.wifi, wifiOnly: true), isTrue);
    expect(allowed(WebDavNetworkType.wifi, wifiOnly: false), isTrue);
  });

  test('cellular/other：只在关闭「仅 Wi-Fi」时允许', () {
    expect(allowed(WebDavNetworkType.cellular, wifiOnly: true), isFalse);
    expect(allowed(WebDavNetworkType.cellular, wifiOnly: false), isTrue);
    expect(allowed(WebDavNetworkType.other, wifiOnly: true), isFalse);
    expect(allowed(WebDavNetworkType.other, wifiOnly: false), isTrue);
  });
}
