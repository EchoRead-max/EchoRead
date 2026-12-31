// StreamAudioResponse 仍是 just_audio 的实验性类型；测试只读它的 stream/offset。
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:echoread/business/webdav/webdav_audio_source.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

/// 音频源版本锁定回归：
/// 首次响应锁定强 ETag/Last-Modified/总长/内容类型；后续窗口不一致必须失败，
/// 弱 ETag / 无验证器按「同进程弱一致」处理，不声称强一致。
void main() {
  final body = Uint8List(1024 * 1024);
  for (var i = 0; i < body.length; i++) {
    body[i] = i & 0xFF;
  }

  late HttpServer server;
  final ifRanges = <String?>[];
  var etag = '"v1"';
  var lastModified = '';
  var contentType = 'audio/mpeg';
  var totalOverride = 0;
  var ignoreRange = false;
  var hideTotal = false;

  setUp(() async {
    ifRanges.clear();
    etag = '"v1"';
    lastModified = '';
    contentType = 'audio/mpeg';
    totalOverride = 0;
    ignoreRange = false;
    hideTotal = false;
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      ifRanges.add(request.headers.value('if-range'));
      final range = request.headers.value('range');
      final match = range == null ? null : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      final start = int.parse(match?.group(1) ?? '0');
      final endInclusive = (match?.group(2) == null || match!.group(2)!.isEmpty)
          ? body.length - 1
          : min(int.parse(match.group(2)!), body.length - 1);
      final total = totalOverride > 0 ? totalOverride : body.length;
      final slice = body.sublist(start, min(endInclusive + 1, body.length));
      request.response.headers.set('content-type', contentType);
      if (etag.isNotEmpty) request.response.headers.set('etag', etag);
      if (lastModified.isNotEmpty) request.response.headers.set('last-modified', lastModified);
      if (ignoreRange) {
        request.response.statusCode = 200;
        request.response.contentLength = body.length;
        request.response.add(body);
      } else {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-$endInclusive/${hideTotal ? '*' : total}');
        request.response.contentLength = slice.length;
        request.response.add(slice);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  WebDavEntry entry() => WebDavEntry(
        hrefPath: '/dav/a.mp3',
        name: 'a.mp3',
        isCollection: false,
        contentLength: body.length,
        etag: etag,
        lastModified: lastModified,
      );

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
        entry: entry(),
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

  test('同一 ETag 跨窗口可读；ETag 变化立即 versionChanged', () async {
    final audio = source();
    final first = await audio.request(0, 1024);
    expect(await drain(first.stream), 1024);

    final second = await audio.request(1024, 2048);
    expect(await drain(second.stream), 1024);
    expect(ifRanges.last, '"v1"');

    etag = '"v2"';
    final e = await catches(audio.request(2048, 3072));
    expect(e.type, WebDavSourceExceptionType.versionChanged);
  });

  test('206 不带总长（bytes a-b/*）：用目录里的大小当整份长度', () async {
    hideTotal = true;
    final response = await source().request();
    expect(response.sourceLength, body.length, reason: '不能把窗口当成整份');
    expect(response.offset, 0);
    expect(response.contentLength, body.length);
    expect(await drain(response.stream), body.length);
  });

  test('服务器不认 Range、强 ETag 没变：按顺序读，不误判版本变化', () async {
    ignoreRange = true;
    final audio = source();
    expect(await drain((await audio.request()).stream), body.length);
    final next = await audio.request(1024);
    expect(next.offset, 1024);
    expect(next.sourceLength, body.length);
    expect(await drain(next.stream), body.length - 1024);
  });

  test('服务器不认 Range 但 ETag 变了：仍然判 versionChanged', () async {
    ignoreRange = true;
    final audio = source();
    await drain((await audio.request()).stream);
    etag = '"v2"';
    final error = await catches(audio.request(1024));
    expect(error.type, WebDavSourceExceptionType.versionChanged);
  });

  test('总长变化：versionChanged', () async {
    final audio = source();
    await drain((await audio.request(0, 1024)).stream);

    totalOverride = body.length + 4096;
    final e = await catches(audio.request(1024, 2048));
    expect(e.type, WebDavSourceExceptionType.versionChanged);
  });

  test('内容类型变化：versionChanged', () async {
    final audio = source();
    await drain((await audio.request(0, 1024)).stream);

    contentType = 'audio/mp4';
    final e = await catches(audio.request(1024, 2048));
    expect(e.type, WebDavSourceExceptionType.versionChanged);
  });

  test('Last-Modified 作为强验证器：变了 versionChanged', () async {
    etag = '';
    lastModified = 'Mon, 01 Jan 2026 00:00:00 GMT';
    final audio = source();
    await drain((await audio.request(0, 1024)).stream);

    final old = lastModified;
    lastModified = 'Tue, 02 Jan 2026 00:00:00 GMT';
    final e = await catches(audio.request(1024, 2048));
    expect(e.type, WebDavSourceExceptionType.versionChanged);
    expect(ifRanges.last, old);
  });

  test('双方都没有验证器：按同进程弱一致继续，不发 If-Range', () async {
    etag = '';
    final audio = source();
    await drain((await audio.request(0, 1024)).stream);
    await drain((await audio.request(1024, 2048)).stream);
    expect(ifRanges.every((value) => value == null), isTrue);
  });

  test('弱 ETag 变化不当作强变化；If-Range 不携带弱 ETag', () async {
    etag = 'W/"weak-1"';
    final audio = source();
    await drain((await audio.request(0, 1024)).stream);

    etag = 'W/"weak-2"';
    await drain((await audio.request(1024, 2048)).stream);
    expect(ifRanges.every((value) => value == null), isTrue);

    // 目录里只有弱 ETag 时，首个非零窗口也不发 If-Range。
    ifRanges.clear();
    final another = source();
    await drain((await another.request(2048, 3072)).stream);
    expect(ifRanges.single, isNull);
  });

  group('AudioWindow / AudioSourceVersion 校验', () {
    test('起点/终点/总长/长度/实际字节', () {
      expect(
        const AudioWindow(
          requestedStart: 100,
          requestedEndInclusive: 200,
          responseStart: 99,
          responseEndInclusive: 150,
          total: 1000,
        ).validate()?.type,
        WebDavSourceExceptionType.invalidRange,
      );
      expect(
        const AudioWindow(
          requestedStart: 100,
          requestedEndInclusive: 200,
          responseStart: 100,
          responseEndInclusive: 250,
          total: 1000,
        ).validate()?.type,
        WebDavSourceExceptionType.invalidRange,
      );
      // 总长未知（网关不回 Content-Range 的总长）：Content-Length 与实收字节能对上就放行。
      expect(
        const AudioWindow(
          requestedStart: 0,
          requestedEndInclusive: 99,
          responseStart: 0,
          responseEndInclusive: 99,
          total: null,
        ).validate()?.type,
        isNull,
      );
      expect(
        const AudioWindow(
          requestedStart: 0,
          requestedEndInclusive: 99,
          responseStart: 0,
          responseEndInclusive: 99,
          total: 100,
          declaredLength: 90,
        ).validate()?.type,
        WebDavSourceExceptionType.lengthMismatch,
      );
      expect(
        const AudioWindow(
          requestedStart: 0,
          requestedEndInclusive: 99,
          responseStart: 0,
          responseEndInclusive: 99,
          total: 100,
          receivedBytes: 50,
        ).validate()?.type,
        WebDavSourceExceptionType.incomplete,
      );
      expect(
        const AudioWindow(
          requestedStart: 0,
          requestedEndInclusive: 99,
          responseStart: 0,
          responseEndInclusive: 99,
          total: 100,
          receivedBytes: 120,
        ).validate()?.type,
        WebDavSourceExceptionType.lengthMismatch,
      );
      expect(
        const AudioWindow(
          requestedStart: 0,
          requestedEndInclusive: 99,
          responseStart: 0,
          responseEndInclusive: 99,
          total: 100,
          declaredLength: 100,
          receivedBytes: 100,
        ).validate(),
        isNull,
      );
    });

    test('If-Range 只带强验证器', () {
      const strong = AudioSourceVersion(
        etag: '"v1"',
        validatorType: AudioValidatorType.strongEtag,
      );
      expect(strong.ifRangeValue, '"v1"');
      const lm = AudioSourceVersion(
        lastModified: 'Mon, 01 Jan 2026 00:00:00 GMT',
        validatorType: AudioValidatorType.strongLastModified,
      );
      expect(lm.ifRangeValue, 'Mon, 01 Jan 2026 00:00:00 GMT');
      const weak = AudioSourceVersion(
        etag: 'W/"v1"',
        validatorType: AudioValidatorType.weak,
      );
      expect(weak.ifRangeValue, isNull);
      expect(
        strong.difference(const AudioSourceVersion(etag: '"v2"', validatorType: AudioValidatorType.strongEtag)),
        'etag',
      );
      expect(
        strong.difference(const AudioSourceVersion(etag: '"v1"', validatorType: AudioValidatorType.strongEtag)),
        isNull,
      );
      // 一侧没有强验证器：无法证明，但也不能据此判为变化。
      expect(strong.difference(const AudioSourceVersion()), isNull);
    });

    test('验证器降级/缺失是 UNKNOWN，不是 VALID，也不误判为变化', () {
      const locked = AudioSourceVersion(
        etag: '"v1"',
        total: 100,
        contentType: 'audio/mpeg',
        validatorType: AudioValidatorType.strongEtag,
      );
      final noValidator = const AudioSourceVersion(total: 100, contentType: 'audio/mpeg');
      expect(locked.compare(noValidator).state, AudioVersionState.unknown);
      expect(locked.difference(noValidator), isNull);

      const weak = AudioSourceVersion(
        etag: 'W/"v1"',
        total: 100,
        contentType: 'audio/mpeg',
        validatorType: AudioValidatorType.weak,
      );
      expect(locked.compare(weak).state, AudioVersionState.unknown, reason: '弱 ETag 不是强一致');
      expect(locked.difference(weak), isNull);

      const differentLm = AudioSourceVersion(
        lastModified: 'Tue, 02 Jan 2026 00:00:00 GMT',
        total: 100,
        contentType: 'audio/mpeg',
        validatorType: AudioValidatorType.strongLastModified,
      );
      expect(locked.compare(differentLm).state, AudioVersionState.unknown,
          reason: '锁定强 ETag 后只拿到 Last-Modified：无法证明，也不能据此判变化');

      const lmLocked = AudioSourceVersion(
        lastModified: 'Mon, 01 Jan 2026 00:00:00 GMT',
        total: 100,
        contentType: 'audio/mpeg',
        validatorType: AudioValidatorType.strongLastModified,
      );
      expect(lmLocked.compare(differentLm).state, AudioVersionState.changed);
      expect(locked.compare(const AudioSourceVersion(total: 99, contentType: 'audio/mpeg')).state,
          AudioVersionState.changed, reason: '总长变化必须拒绝');
    });

    test('服务器忽略 If-Range 仍回 206 且 ETag 已变：判为变化而不是继续拼接', () {
      const locked = AudioSourceVersion(etag: '"v1"', total: 100, validatorType: AudioValidatorType.strongEtag);
      const changed = AudioSourceVersion(etag: '"v2"', total: 100, validatorType: AudioValidatorType.strongEtag);
      final comparison = locked.compare(changed);
      expect(comparison.state, AudioVersionState.changed);
      expect(comparison.detail, 'etag');
    });
  });
}
