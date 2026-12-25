import 'dart:async';

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// StreamAudioResponse 是 just_audio 的实验接口，与源文件同样的豁免。
// ignore_for_file: experimental_member_use
import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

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
  final receivedIfRange = <String?>[];
  var ignoreRange = false;
  String? badRangeMode;
  double writeFraction = 1.0;
  int? statusOverride;

  setUp(() async {
    receivedRanges.clear();
    receivedIfRange.clear();
    ignoreRange = false;
    badRangeMode = null;
    writeFraction = 1.0;
    statusOverride = null;
    WebDavStreamAudioSource.lastErrorType = null;
    WebDavStreamAudioSource.lastErrorKey = null;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      receivedRanges.add(request.headers.value('range'));
      receivedIfRange.add(request.headers.value('if-range'));
      final forced = statusOverride;
      if (forced != null) {
        request.response.statusCode = forced;
        await request.response.close();
        return;
      }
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
      final claimedStart = badRangeMode == 'start' ? 0 : start;
      final claimedEnd = badRangeMode == 'end' ? endInclusive + 8 : endInclusive;
      request.response.headers.set('content-range', 'bytes $claimedStart-$claimedEnd/${body.length}');
      request.response.contentLength = slice.length;
      if (writeFraction < 1.0) {
        final count = (slice.length * writeFraction).floor();
        request.response.add(slice.sublist(0, count));
      } else {
        request.response.add(slice);
      }
      try {
        await request.response.close();
      } catch (_) {
        // 故意少写：HttpServer 会在 close 时抱怨，客户端收到的短流才是测试目标。
      }
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  WebDavStreamAudioSource source({String etag = '', String lastModified = ''}) => WebDavStreamAudioSource(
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
          etag: etag,
          lastModified: lastModified,
        ),
      );

  Future<int> drain(Stream<List<int>> stream) async {
    var total = 0;
    await for (final chunk in stream) {
      total += chunk.length;
    }
    return total;
  }

  Future<WebDavSourceException> catches(Future<Object?> future) async {
    try {
      final result = await future;
      if (result is StreamAudioResponse) await drain(result.stream);
    } on WebDavSourceException catch (e) {
      return e;
    }
    throw StateError('expected WebDavSourceException');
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

  test('206 起点和请求不一致：立即失败，不交给播放器', () async {
    badRangeMode = 'start';
    final e = await catches(source().request(1024, 2048));
    expect(e.type, WebDavSourceExceptionType.invalidRange);
  });

  test('206 终点超出请求窗口：立即失败', () async {
    badRangeMode = 'end';
    final e = await catches(source().request(0, 1024));
    expect(e.type, WebDavSourceExceptionType.invalidRange);
  });

  test('206 实际字节不足（短读）：流报 incomplete', () async {
    writeFraction = 0.5;
    final e = await catches(source().request(0, 1024));
    expect(e.type, WebDavSourceExceptionType.incomplete);
  });

  test('200 从 0 顺序读取允许；超过 2 个窗口的偏移报 seekUnsupported', () async {
    ignoreRange = true;
    final res = await source().request(0, 1024);
    expect(res.offset, 0);
    expect(await drain(res.stream), 1024);

    final e = await catches(source().request(3 * 8 * 1024 * 1024, null));
    expect(e.type, WebDavSourceExceptionType.seekUnsupported);
  });

  test('强验证器下服务器忽略 Range 回 200：判为版本变化，不拼接', () async {
    ignoreRange = true;
    final e = await catches(source(etag: '"v1"').request(1024 * 1024, null));
    expect(e.type, WebDavSourceExceptionType.versionChanged);
  });

  test('弱 ETag 不发 If-Range', () async {
    final res = await source(etag: 'W/"weak"').request(1024, 2048);
    expect(await drain(res.stream), 1024);
    expect(receivedIfRange.single, isNull, reason: '弱 ETag 不能作为强 If-Range');
  });

  test('401/403 抛 authFailed：调用方据此提示改账号，而不是当网络抖动退避', () async {
    statusOverride = 401;
    final e = await catches(source().request(0, 1024));
    expect(e.type, WebDavSourceExceptionType.authFailed);
    expect(WebDavStreamAudioSource.lastErrorType, WebDavSourceExceptionType.authFailed);
    expect(WebDavStreamAudioSource.lastErrorKey, '/dav/audio/big.mp3');

    statusOverride = 403;
    final forbidden = await catches(source().request(0, 1024));
    expect(forbidden.type, WebDavSourceExceptionType.authFailed);
  });

  test('404/410 抛 notFound：这一集在服务器上没了，不该等网络恢复', () async {
    statusOverride = 404;
    final e = await catches(source().request(0, 1024));
    expect(e.type, WebDavSourceExceptionType.notFound);
    expect(WebDavStreamAudioSource.lastErrorType, WebDavSourceExceptionType.notFound);

    statusOverride = 410;
    final gone = await catches(source().request(0, 1024));
    expect(gone.type, WebDavSourceExceptionType.notFound);
  });
}
