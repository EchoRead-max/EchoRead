import 'dart:async';

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 大文件窗口化取数回归：
/// 播放器的初始 Range 是「到文件尾」的开放区间，如果照单全收会把整本书
/// 拉进 just_audio 本地代理的内存（大文件内存暴涨 + 消费端停止读取时
/// 停滞超时误判，表现为「大文件无法播放」）。源必须把服务器请求裁到窗口。
void main() {
  // 纯 Dart 网络测试：不挂 TestWidgetsFlutterBinding（它会把所有 HTTP 拦成 400）。

  // 9MB 的模拟音频，大于 8MB 窗口，才能验证窗口裁剪。
  final body = Uint8List(9 * 1024 * 1024 + 4096);
  for (var i = 0; i < body.length; i++) {
    body[i] = i & 0xFF;
  }

  late HttpServer server;
  final receivedRanges = <String?>[];
  var ignoreRange = false;

  setUp(() async {
    receivedRanges.clear();
    ignoreRange = false;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      receivedRanges.add(request.headers.value('range'));
      if (ignoreRange) {
        request.response.statusCode = 200;
        request.response.contentLength = body.length;
        request.response.add(body);
        await request.response.close();
        return;
      }
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      // 按 RFC 7233：越界的 end 要收敛到文件尾。
      final endInclusive = (match?.group(2) == null || match!.group(2)!.isEmpty)
          ? body.length - 1
          : min(int.parse(match.group(2)!), body.length - 1);
      final slice = body.sublist(start, endInclusive + 1);
      request.response.statusCode = 206;
      request.response.headers.set('content-range', 'bytes $start-$endInclusive/${body.length}');
      request.response.contentLength = slice.length;
      request.response.add(slice);
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  WebDavStreamAudioSource source() => WebDavStreamAudioSource(
        config: WebDavConfig(
          scheme: WebDavConfig.schemeHttp,
          host: '127.0.0.1',
          port: server.port,
          rootPath: '/dav',
          username: 'u',
          password: 'p',
          rememberPassword: true,
        ),
        entry: WebDavEntry(
          hrefPath: '/dav/audio/big.mp3',
          name: 'big.mp3',
          isCollection: false,
          contentLength: body.length,
          etag: '',
          lastModified: '',
        ),
      );

  Future<int> drain(Stream<List<int>> stream) async {
    var total = 0;
    await for (final chunk in stream) {
      total += chunk.length;
    }
    return total;
  }

  test('初始开放区间被裁到窗口：服务器只收到 8MB 请求，返回带全长', () async {
    final res = await source().request(0, null);
    expect(receivedRanges.single, 'bytes=0-8388607', reason: '服务器请求必须裁到窗口');
    expect(res.sourceLength, body.length, reason: '全长必须如实告知播放器');
    expect(res.contentLength, 8 * 1024 * 1024);
    expect(res.offset, 0);
    expect(await drain(res.stream), 8 * 1024 * 1024);
  });

  test('显式区间照常透传（不超窗口时）', () async {
    final res = await source().request(0, 1024);
    expect(receivedRanges.single, 'bytes=0-1023');
    expect(res.contentLength, 1024);
    expect(await drain(res.stream), 1024);
  });

  test('服务器忽略 Range 回 200 整文件：Dart 侧裁窗口并掐断连接', () async {
    ignoreRange = true;
    final res = await source().request(1024 * 1024, null);
    expect(res.offset, 1024 * 1024);
    expect(res.sourceLength, body.length);
    expect(res.contentLength, 8 * 1024 * 1024);
    expect(await drain(res.stream), 8 * 1024 * 1024);
  });

  test('文件尾部的最后一个窗口不越界', () async {
    final tailStart = body.length - 100;
    final res = await source().request(tailStart, null);
    expect(res.contentLength, 100);
    expect(await drain(res.stream), 100);
  });
}
