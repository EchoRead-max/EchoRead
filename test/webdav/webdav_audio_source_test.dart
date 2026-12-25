import 'dart:io';

import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 安全音频流源的回归测试：认证头只能留在同源，跨域重定向必须去掉。
void main() {
  late HttpServer origin;
  late HttpServer target;
  late WebDavConfig config;
  final originAuth = <String?>[];
  final targetAuth = <String?>[];
  final bytes = List<int>.generate(64, (i) => i);

  Future<void> serve(HttpServer server, {required bool redirect}) async {
    server.listen((request) async {
      final response = request.response;
      if (redirect) {
        originAuth.add(request.headers.value(HttpHeaders.authorizationHeader));
        response.statusCode = HttpStatus.found;
        response.headers.set(HttpHeaders.locationHeader, 'http://127.0.0.1:${target.port}/b.mp3');
        await response.close();
        return;
      }
      targetAuth.add(request.headers.value(HttpHeaders.authorizationHeader));
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range == null) {
        response.add(bytes);
      } else {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
        final start = int.parse(match!.group(1)!);
        final endText = match.group(2)!;
        final end = endText.isEmpty ? bytes.length - 1 : int.parse(endText);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${bytes.length}');
        response.add(bytes.sublist(start, end + 1));
      }
      await response.close();
    });
  }

  setUp(() async {
    originAuth.clear();
    targetAuth.clear();
    target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    await serve(target, redirect: false);
    await serve(origin, redirect: true);
    config = WebDavConfig(
      scheme: 'http',
      host: '127.0.0.1',
      port: origin.port,
      rootPath: '',
      username: 'user',
      password: 'password',
      rememberPassword: false,
    );
  });

  tearDown(() async {
    await origin.close(force: true);
    await target.close(force: true);
  });

  WebDavEntry entry() => WebDavEntry(
        hrefPath: '/a.mp3',
        name: 'a.mp3',
        isCollection: false,
        contentLength: bytes.length,
      );

  test('跨域重定向后目标服务器收不到 WebDAV Authorization', () async {
    final source = WebDavStreamAudioSource(config: config, entry: entry());
    final response = await source.request(0, 10);
    final data = await response.stream.expand((chunk) => chunk).toList();

    expect(data, bytes.sublist(0, 10));
    expect(response.offset, 0);
    expect(response.sourceLength, bytes.length);
    expect(originAuth.single, isNotNull, reason: '同源首跳要带认证');
    expect(targetAuth.single, isNull, reason: '跨域后必须去掉认证');
  });

  test('服务器忽略 Range 回 200：按请求范围裁剪，偏移量正确', () async {
    await origin.close(force: true);
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      request.response.add(bytes); // 永远回整个文件
      await request.response.close();
    });
    final local = WebDavConfig(
      scheme: 'http',
      host: '127.0.0.1',
      port: origin.port,
      rootPath: '',
      username: 'user',
      password: 'password',
      rememberPassword: false,
    );
    final source = WebDavStreamAudioSource(config: local, entry: entry());
    final response = await source.request(5, 10);
    final data = await response.stream.expand((chunk) => chunk).toList();

    expect(response.offset, 5);
    expect(response.sourceLength, bytes.length);
    expect(data, bytes.sublist(5, 10));
  });

  test('206 的 Content-Range 起点对不上时拒绝，不拼出损坏数据', () async {
    await target.close(force: true);
    target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    target.listen((request) async {
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 2-3/64');
      request.response.add(bytes.sublist(2, 4));
      await request.response.close();
    });
    final source = WebDavStreamAudioSource(config: config, entry: entry());
    expect(
      () => source.request(0, 4),
      throwsA(isA<WebDavSourceException>()
          .having((e) => e.type, 'type', WebDavSourceExceptionType.invalidRange)),
    );
  });
}
