import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 播放页/书架共用的封面解析链与书库隔离回归：
/// 自定义 → 刮削 → 书目录（本地缓存）→ 占位，切书更新，失败集合不跨书库。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory temp;

  WebDavConfig config(String host) => WebDavConfig(
        scheme: WebDavConfig.schemeHttp,
        host: host,
        port: 1,
        rootPath: '/dav',
        username: 'u',
        password: '',
        rememberPassword: false,
      );

  String scopeOf(WebDavConfig cfg) => WebDavApi(cfg).scopeKey;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'webdav_config': jsonEncode({
        'scheme': 'http',
        'host': 'a.example.com',
        'port': 1,
        'rootPath': '/dav',
        'username': 'u',
        'password': '',
        'rememberPassword': false,
      }),
    });
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavCacheManager.resetForTesting();
    temp = await Directory.systemTemp.createTemp('wdav_cover_scope_');
    WebDavCacheManager.cacheRootOverride = temp.path;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => temp.path);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await WebDavCacheManager.resetForTesting();
    WebDavCacheManager.cacheRootOverride = null;
    // Windows 上 Image.file 的解码句柄可能还没释放，删不掉临时目录不影响用例结论。
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> pumpCover(WidgetTester tester, BookCover cover) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(width: 120, height: 160, child: cover),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('占位：没有书路径/没有任何封面来源时显示同款占位', (tester) async {
    await pumpCover(tester, const BookCover(bookPath: ''));
    expect(find.byType(CoverPlaceholder), findsOneWidget);
  });

  testWidgets('刮削封面优先于目录封面', (tester) async {
    final cfg = config('a.example.com');
    final scope = scopeOf(cfg);
    await tester.runAsync(() async {
      await WebDavCacheManager.saveCoverBytes('/dav/book/cover.jpg', Uint8List.fromList([1, 2, 3]), scopeKey: scope);
      WebDavStore.saveCoverHref('/dav/book', '/dav/book/cover.jpg', scopeKey: scope);
    });

    await pumpCover(
      tester,
      BookCover(
        bookPath: '/dav/book',
        config: cfg,
        scopeKey: scope,
        metaCoverUrl: 'https://img.example.com/scraped.jpg',
        label: '书',
      ),
    );

    final image = tester.widget<Image>(find.byType(Image).first);
    // cacheWidth 会把 provider 包成 ResizeImage；里面仍是刮削的网络封面。
    ImageProvider<Object> provider = image.image;
    if (provider is ResizeImage) provider = provider.imageProvider;
    expect(provider, isA<NetworkImage>());
    expect((provider as NetworkImage).url, 'https://img.example.com/scraped.jpg');
  });

  testWidgets('自定义封面优先于刮削封面', (tester) async {
    final cfg = config('a.example.com');
    final scope = scopeOf(cfg);
    // 1×1 PNG：真实可解码，Image.file 不会走错误占位。
    const png = <int>[
      137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 4, 0, 0, 0,
      181, 28, 12, 2, 0, 0, 0, 11, 73, 68, 65, 84, 120, 218, 99, 100, 248, 15, 0, 1, 5, 1, 1, 39, 24, 227,
      102, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
    ];
    late String savedPath;
    await tester.runAsync(() async {
      final source = File('${temp.path}/custom.png')..writeAsBytesSync(png);
      savedPath = (await WebDavStore.saveCustomCover('/dav/book', source.path))!;
    });

    await pumpCover(
      tester,
      BookCover(
        bookPath: '/dav/book',
        config: cfg,
        scopeKey: scope,
        metaCoverUrl: 'https://img.example.com/scraped.jpg',
        label: '书',
      ),
    );
    // 自定义封面要读真实文件：widget 测试的 fake async 里文件 IO 不会自己跑完。
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }

    final image = tester.widget<Image>(find.byType(Image).first);
    ImageProvider<Object> provider = image.image;
    if (provider is ResizeImage) provider = provider.imageProvider;
    expect(provider, isA<FileImage>(), reason: '选了本地封面后，刮削地址不能盖住它');
    expect((provider as FileImage).file.path, savedPath);
  });

  testWidgets('切书立即更新：占位 → 新书的刮削封面', (tester) async {
    const key = ValueKey<String>('cover');
    await pumpCover(tester, const BookCover(key: key, bookPath: '/dav/a', label: 'A'));
    expect(find.byType(CoverPlaceholder), findsOneWidget);

    await pumpCover(
      tester,
      const BookCover(
        key: key,
        bookPath: '/dav/b',
        metaCoverUrl: 'https://img.example.com/b.jpg',
        label: 'B',
      ),
    );
    expect(find.byType(Image), findsOneWidget);
    // 错误兜底会渲染占位，但主封面必须是 B 的刮削地址。
    final image = tester.widget<Image>(find.byType(Image).first);
    ImageProvider<Object> provider = image.image;
    if (provider is ResizeImage) provider = provider.imageProvider;
    expect((provider as NetworkImage).url, 'https://img.example.com/b.jpg');
  });

  test('本地封面解析：目录封面走缓存，自定义封面优先级最高', () async {
    final cfg = config('a.example.com');
    final scope = scopeOf(cfg);
    final href = '/dav/book/cover.jpg';
    await WebDavCacheManager.saveCoverBytes(href, Uint8List.fromList([9, 9, 9]), scopeKey: scope);
    WebDavStore.saveCoverHref('/dav/book', href, scopeKey: scope);

    final cached = await BookCover.resolveLocalCover('/dav/book', scope);
    expect(cached, isNotNull);
    expect(cached!.path, contains('webdav_covers'));

    final source = File('${temp.path}/source.jpg')..writeAsBytesSync([7, 7, 7]);
    final saved = await WebDavStore.saveCustomCover('/dav/book', source.path);
    expect(saved, isNotNull);

    final custom = await BookCover.resolveLocalCover('/dav/book', scope);
    expect(custom, isNotNull);
    expect(custom!.path, saved);
    expect(custom.path, isNot(cached.path));
  });

  test('两台服务器同路径：封面文件各自隔离', () async {
    final a = config('a.example.com');
    final b = config('b.example.com');
    final scopeA = scopeOf(a);
    final scopeB = scopeOf(b);
    final href = '/dav/book/cover.jpg';
    await WebDavCacheManager.saveCoverBytes(href, Uint8List.fromList([4, 4, 4]), scopeKey: scopeA);
    WebDavStore.saveCoverHref('/dav/book', href, scopeKey: scopeA);

    final fileA = await BookCover.resolveLocalCover('/dav/book', scopeA);
    final fileB = await BookCover.resolveLocalCover('/dav/book', scopeB);
    expect(fileA, isNotNull);
    expect(fileA!.path, contains(scopeA));
    expect(fileB, isNull, reason: 'B 不能复用 A 的封面');
  });

  testWidgets('封面失败集合按 scope|bookPath 隔离', (tester) async {
    final a = config('a.example.com');
    final b = config('b.example.com');
    final scopeA = scopeOf(a);
    final scopeB = scopeOf(b);

    BookCover.markCoverFailed(scopeB, '/dav/book');
    expect(BookCover.isCoverFailed(scopeB, '/dav/book'), isTrue);
    expect(BookCover.isCoverFailed(scopeA, '/dav/book'), isFalse);

    BookCover.resetFailures(scopeKey: scopeB);
    expect(BookCover.isCoverFailed(scopeB, '/dav/book'), isFalse);
    await pumpCover(tester, const BookCover(bookPath: ''));
  });

  test('非当前书库的自定义封面：按指定 scopeKey 存/读/清互不串库', () async {
    // 当前书库是 a（webdav_config 指向 a.example.com）；给 b 书库的书存封面。
    final scopeB = scopeOf(config('b.example.com'));
    final currentScope = WebDavStore.currentScopeKey;
    final revCurrent0 = WebDavStore.customCoverVersionOf('/dav/book', scopeKey: currentScope);
    final revB0 = WebDavStore.customCoverVersionOf('/dav/book', scopeKey: scopeB);

    final srcB = File('${temp.path}/src_b.png')..writeAsBytesSync([1, 2, 3]);
    final savedB = await WebDavStore.saveCustomCover('/dav/book', srcB.path, scopeKey: scopeB);
    expect(savedB, isNotNull);

    // 修复前 saveCustomCover 忽略 scopeKey 写进当前书库目录：这里当前书库就能读到 B 的封面。
    expect(await WebDavStore.loadCustomCover('/dav/book', scopeKey: currentScope), isNull);
    expect(await WebDavStore.loadCustomCover('/dav/book', scopeKey: scopeB), savedB);
    expect(WebDavStore.customCoverVersionOf('/dav/book', scopeKey: scopeB), revB0 + 1);
    expect(WebDavStore.customCoverVersionOf('/dav/book', scopeKey: currentScope), revCurrent0);

    await WebDavStore.clearCustomCover('/dav/book', scopeKey: scopeB);
    expect(await WebDavStore.loadCustomCover('/dav/book', scopeKey: scopeB), isNull);
    expect(WebDavStore.customCoverVersionOf('/dav/book', scopeKey: scopeB), revB0 + 2);
    expect(WebDavStore.customCoverVersionOf('/dav/book', scopeKey: currentScope), revCurrent0);
  });
}
