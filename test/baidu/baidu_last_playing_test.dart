import 'package:echoread/business/baidu/baidu_pan_api.dart' show BaiduEntry;
import 'package:echoread/business/baidu/baidu_playback.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「上次在听」只有一个：最后播放的源说了算。
///
/// 百度开播要清 WebDAV 记录；WebDAV 开播要清百度记录。否则重启时
/// main 的百度分流会拿旧记录把用户恢复成上一本已经不再听的书。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = WebDavConfig(
    scheme: 'http',
    host: 'a.example.com',
    port: 80,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  List<BaiduEntry> entries() => const [
        BaiduEntry(fsId: 1, path: '/听书/书一/01.mp3', name: '01.mp3', isDirectory: false, size: 100),
        BaiduEntry(fsId: 2, path: '/听书/书一/02.mp3', name: '02.mp3', isDirectory: false, size: 100),
      ];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.saveConfig(config);
  });

  tearDown(() async {
    BaiduPlayback.resetForTesting();
    await WebDavStore.saveConfig(config);
  });

  test('百度开播：写自己的记录并清掉 WebDAV 的最近播放', () async {
    WebDavStore.saveLastPlaying(bookPath: '/dav/旧书', bookName: '旧书');
    await WebDavStore.flushWrites();
    expect(WebDavStore.loadLastPlaying(), isNotNull);

    BaiduPlayback.saveLastPlaying(folderPath: '/听书/书一', entries: entries(), index: 1);
    expect(BaiduPlayback.hasLastPlaying, isTrue);
    expect(WebDavStore.loadLastPlaying(), isNull, reason: '最后听的是百度，WebDAV 旧记录必须让位');
  });

  test('WebDAV 开播：清掉百度的「上次在听」', () async {
    BaiduPlayback.saveLastPlaying(folderPath: '/听书/书一', entries: entries(), index: 1);
    expect(BaiduPlayback.hasLastPlaying, isTrue);

    WebDavStore.saveLastPlaying(bookPath: '/dav/新书', bookName: '新书');
    await WebDavStore.flushWrites();
    // WebDavStore 里 remove 是 fire-and-forget：等一个事件循环让 mock prefs 落完。
    await Future<void>.delayed(Duration.zero);
    expect(BaiduPlayback.hasLastPlaying, isFalse, reason: '最后听的是 WebDAV，百度旧记录必须让位');
    expect(WebDavStore.loadLastPlaying()?['bookPath'], '/dav/新书');
  });

  test('退出百度登录：清掉「上次在听」，下次启动不恢复旧号的书', () async {
    BaiduPlayback.saveLastPlaying(folderPath: '/听书/书一', entries: entries(), index: 0);
    expect(BaiduPlayback.hasLastPlaying, isTrue);

    BaiduPlayback.forgetQueue();
    await Future<void>.delayed(Duration.zero);
    expect(BaiduPlayback.hasLastPlaying, isFalse);
  });
}
