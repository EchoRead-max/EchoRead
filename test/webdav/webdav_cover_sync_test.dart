import 'dart:typed_data';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_cover_sync.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeCoverTransport implements WebDavCoverTransport {
  List<String> existing = const [];

  final Map<String, List<int>> puts = {};
  final List<String> deletes = [];

  @override
  Future<List<String>> listFileNames(WebDavConfig config, String bookPath) async => existing;

  @override
  Future<bool> put(WebDavConfig config, String path, List<int> bytes, String contentType) async {
    puts[path] = bytes;
    return true;
  }

  @override
  Future<bool> delete(WebDavConfig config, String path) async {
    deletes.add(path);
    return true;
  }
}

/// 封面同步策略：缺则写、有不覆盖、手动可替换 cover.*、folder/front 永不改。
void main() {
  const config = WebDavConfig(
    scheme: 'http',
    host: '127.0.0.1',
    port: 1,
    rootPath: '/dav',
    username: 'u',
    password: '',
    rememberPassword: false,
  );

  final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4]);
  final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1]);

  late _FakeCoverTransport fake;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    fake = _FakeCoverTransport();
    WebDavCoverSync.transport = fake;
  });

  tearDown(() {
    WebDavCoverSync.resetForTesting();
  });

  test('目录里没有封面：写 cover.jpg', () async {
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: jpeg);
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/b/cover.jpg');
  });

  test('PNG 内容写 cover.png', () async {
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: png);
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/b/cover.png');
  });

  test('已有 folder.jpg：默认跳过，不碰用户图片', () async {
    fake.existing = ['folder.jpg'];
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: jpeg);
    expect(result, CoverSyncResult.skipped);
    expect(fake.puts, isEmpty);
  });

  test('已有 cover.jpg：默认不覆盖', () async {
    fake.existing = ['cover.jpg'];
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: jpeg);
    expect(result, CoverSyncResult.skipped);
    expect(fake.puts, isEmpty);
  });

  test('用户手动换封面：可替换 cover.jpg', () async {
    fake.existing = ['cover.jpg'];
    final result = await WebDavCoverSync.syncBytes(
      config: config,
      bookPath: '/b',
      bytes: jpeg,
      explicitUserAction: true,
    );
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/b/cover.jpg');
  });

  test('手动换封面也不替换 folder.jpg', () async {
    fake.existing = ['folder.jpg'];
    final result = await WebDavCoverSync.syncBytes(
      config: config,
      bookPath: '/b',
      bytes: jpeg,
      explicitUserAction: true,
    );
    expect(result, CoverSyncResult.skipped);
    expect(fake.puts, isEmpty);
  });

  test('开启覆盖策略后可替换 cover.png', () async {
    fake.existing = ['cover.png'];
    WebDavPrefs.setCoverSyncOverwrite(true);
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: jpeg);
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/b/cover.jpg');
    expect(fake.deletes, ['/b/cover.png'], reason: '换格式后旧 cover.png 必须清掉，不能留两张封面');
  });

  test('手动换格式：清掉旧 cover.*，但绝不动 folder/front', () async {
    fake.existing = ['Cover.PNG', 'folder.jpg'];
    WebDavPrefs.setCoverSyncOverwrite(true);
    final result = await WebDavCoverSync.syncBytes(
      config: config,
      bookPath: '/b',
      bytes: jpeg,
      explicitUserAction: true,
    );
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/b/cover.jpg');
    expect(fake.deletes, ['/b/Cover.PNG']);
  });

  test('总开关关闭：完全不发请求', () async {
    WebDavPrefs.setCoverSync(false);
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/b', bytes: jpeg);
    expect(result, CoverSyncResult.skipped);
    expect(fake.puts, isEmpty);
  });

  test('不是 JPEG / PNG：跳过', () async {
    final result = await WebDavCoverSync.syncBytes(
      config: config,
      bookPath: '/b',
      bytes: Uint8List.fromList([1, 2, 3, 4]),
    );
    expect(result, CoverSyncResult.skipped);
    expect(fake.puts, isEmpty);
  });

  test('书库根目录的书：写到 /cover.jpg', () async {
    final result = await WebDavCoverSync.syncBytes(config: config, bookPath: '/', bytes: jpeg);
    expect(result, CoverSyncResult.uploaded);
    expect(fake.puts.keys.single, '/cover.jpg');
  });
}
