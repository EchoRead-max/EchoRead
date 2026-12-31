import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

// StreamAudioResponse 是 just_audio 的实验接口，与源文件同样豁免。
// ignore_for_file: experimental_member_use
import 'package:echoread/business/utils/playback_io_gate.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// WebDAV 多网络与协议兼容回归：
/// * 公共 Wi-Fi 认证页（200 text/html）在播放流与缓存下载双双被拦截
/// * If-Range 收到 200 且无强验证器时，总长一致允许顺序回退；强验证器冲突仍拒绝
/// * 非 200/206/401/403/404 状态（429/5xx）抛 WebDavException 且保留状态码
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  final body = Uint8List.fromList(List<int>.generate(64 * 1024, (i) => (i * 5 + 1) & 0xFF));
  var serveHtml = false;
  var serveStatus = 0;
  var weakEtagOnly = false;
  String? forcedEtag;

  WebDavConfig config() => WebDavConfig(
        scheme: WebDavConfig.schemeHttp,
        host: '127.0.0.1',
        port: server.port,
        rootPath: '/dav',
        username: 'u',
        password: 'p',
        rememberPassword: true,
      );

  WebDavEntry entry() => WebDavEntry(
        hrefPath: '/dav/book/a.mp3',
        name: 'a.mp3',
        isCollection: false,
        contentLength: body.length,
        etag: '"v1"',
      );

  setUp(() async {
    HttpOverrides.global = null;
    serveHtml = false;
    serveStatus = 0;
    weakEtagOnly = false;
    forcedEtag = null;
    WebDavStreamAudioSource.lastErrorType = null;
    WebDavStreamAudioSource.lastErrorKey = null;

    SharedPreferences.setMockInitialValues(<String, Object>{});
    SPUtils.prefs = await SharedPreferences.getInstance();
    StorageSpace.resetCache();
    StorageSpace.debugFreeBytesOverride = () async => 5 * 1024 * 1024 * 1024;
    PlaybackIoGate.resetForTesting();
    await WebDavNetwork.resetForTesting();
    await WebDavCacheManager.resetForTesting();

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (serveHtml) {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html><body>sign in to wifi</body></html>');
        await request.response.close();
        return;
      }
      if (serveStatus != 0) {
        request.response.statusCode = serveStatus;
        await request.response.close();
        return;
      }
      if (weakEtagOnly) {
        // 服务器忽略 Range 且只给弱 ETag（模拟无强 If-Range 的反代/NAS）。
        request.response.statusCode = 200;
        request.response.headers.set('etag', 'W/"weak-1"');
        request.response.contentLength = body.length;
        request.response.add(body);
        await request.response.close();
        return;
      }
      if (forcedEtag != null) {
        request.response.statusCode = 200;
        request.response.headers.set('etag', forcedEtag!);
        request.response.contentLength = body.length;
        request.response.add(body);
        await request.response.close();
        return;
      }
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final endInclusive = match?.group(2) == null || match!.group(2)!.isEmpty
          ? body.length - 1
          : int.parse(match.group(2)!).clamp(0, body.length - 1);
      request.response.statusCode = 206;
      request.response.headers.set('etag', '"v1"');
      request.response.headers.set('content-range', 'bytes $start-$endInclusive/${body.length}');
      request.response.contentLength = endInclusive - start + 1;
      request.response.add(body.sublist(start, endInclusive + 1));
      await request.response.close();
    });
  });

  tearDown(() async {
    await WebDavCacheManager.resetForTesting();
    await WebDavNetwork.resetForTesting();
    StorageSpace.resetCache();
    PlaybackIoGate.resetForTesting();
    await server.close(force: true);
  });

  test('播放流拒绝 200 text/html 认证页并标记 unexpectedContent', () async {
    serveHtml = true;
    final src = WebDavStreamAudioSource(config: config(), entry: entry());
    await expectLater(
      src.request(0, 100),
      throwsA(isA<WebDavSourceException>().having(
        (e) => e.type,
        'type',
        WebDavSourceExceptionType.unexpectedContent,
      )),
    );
    expect(WebDavStreamAudioSource.lastErrorType, WebDavSourceExceptionType.unexpectedContent);
  });

  test('弱 ETag 不发强 If-Range：服务端忽略 Range 回 200 仍可顺序回退', () async {
    weakEtagOnly = true;
    final weakEntry = WebDavEntry(
      hrefPath: '/dav/book/a.mp3',
      name: 'a.mp3',
      isCollection: false,
      contentLength: body.length,
      etag: 'W/"weak"',
    );
    final src = WebDavStreamAudioSource(config: config(), entry: weakEntry);
    final resp = await src.request(1024, 2048);
    final bytes = <int>[];
    await for (final chunk in resp.stream) {
      bytes.addAll(chunk);
    }
    expect(resp.offset, 1024);
    expect(bytes, body.sublist(1024, 2048));
  });

  test('If-Range 被忽略但服务端给了不同的强 ETag：仍拒绝拼接防串版本', () async {
    forcedEtag = '"v2-changed"';
    final src = WebDavStreamAudioSource(config: config(), entry: entry());
    await expectLater(
      src.request(1024, 2048),
      throwsA(isA<WebDavSourceException>().having(
        (e) => e.type,
        'type',
        WebDavSourceExceptionType.versionChanged,
      )),
    );
  });

  test('HTTP 429 抛 WebDavException 并带状态码（非裸 key 崩溃）', () async {
    serveStatus = 429;
    final src = WebDavStreamAudioSource(config: config(), entry: entry());
    await expectLater(
      src.request(0, 100),
      throwsA(isA<WebDavException>().having((e) => e.statusCode, 'statusCode', 429)),
    );
  });

  test('缓存下载拒绝 text/html 认证页：不生成任何转正 mp3 文件', () async {
    final temp = await Directory.systemTemp.createTemp('wdav_portal_cache_');
    addTearDown(() async {
      try {
        if (await temp.exists()) await temp.delete(recursive: true);
      } catch (_) {}
    });
    WebDavCacheManager.cacheRootOverride = temp.path;
    WebDavCacheManager.retryDelays = const [Duration(milliseconds: 20)];
    final bus = EventBus();
    WebDavCacheManager.bindEventBus(bus);
    serveHtml = true;
    final cfg = config();
    final files = [WebDavEntry.under('/book', 'a.mp3', size: body.length)];

    final done = Completer<void>();
    final sub = bus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath == '/book' && event.finished && !done.isCompleted) done.complete();
    });
    addTearDown(() async => sub.cancel());

    WebDavCacheManager.downloadBook(
      config: cfg,
      bookPath: '/book',
      bookName: 'book',
      files: files,
      manual: true,
    );
    await done.future.timeout(const Duration(seconds: 10));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final promoted = <File>[];
    await for (final e in temp.list(recursive: true)) {
      if (e is File && e.path.endsWith('.mp3') && !e.path.contains('.part')) promoted.add(e);
    }
    expect(promoted, isEmpty, reason: 'HTML 认证页绝不能转正成音频缓存');
  });
}
