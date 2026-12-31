// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:io' show File, FileMode, Platform, RandomAccessFile;
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

import 'package:echoread/business/baidu/baidu_cache_manager.dart';
import 'package:echoread/business/baidu/baidu_dlink_cache.dart';
import 'package:echoread/business/baidu/baidu_http.dart';
import 'package:echoread/business/baidu/baidu_pan_api.dart';
import 'package:echoread/business/baidu/baidu_store.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart' as book_files;
import 'package:echoread/business/webdav/webdav_network.dart';

/// 响应是 HTML 登录页而非音频（公共 Wi-Fi 认证页等）：重试也不会变好，直接抛。
class _BaiduNonAudioResponseException implements Exception {}

/// 流源 429 原地退避预算耗尽（或退避中离线）：直接交上层恢复，不能被外层
/// 通用 catch 当成瞬时网络错误再热重试一次、也不能因此作废仍有效的 dlink。
class _BaiduStreamRateLimitException extends BaiduApiError {
  _BaiduStreamRateLimitException(super.message);
}

/// 百度网盘音频流源：`StreamAudioSource` 实现，点播网盘音频直接走官方 API。
///
/// 流程：懒解析 dlink（`User-Agent: pan.baidu.com` 的 302 签名直链，原生支持
/// Range）→ 按播放器要的区间发 GET → 把响应流转给 just_audio 本地代理。
///
/// 直链会过期（约 8 小时）/可能 403：遇到 403/410 丢弃缓存直链重新解析一次；
/// 令牌失效（errno=111）在 API 层已带「忘掉 access_token → 刷新 → 重试一次」。
///
/// tag 必须是 [MediaItem]：锁屏/控制中心按 tag 识别当前媒体条目。
/// `source.tag is MediaItem`，传字符串会直接炸（Boolean 断言/转型错误）。
/// extras 留空——百度源与书架/WebDAV 进度体系完全解耦，只做纯展示。
class BaiduStreamAudioSource extends StreamAudioSource {
  BaiduStreamAudioSource({
    required this.fsId,
    required this.path,
    required this.name,
    required this.size,
    this.folderPath,
    this.fileIndex,
    this.fileCount,
    this.onResolved,
    this.privacy = false,
    this.privacyTitle,
    BaiduDlinkCache? dlinkCache,
  })  : _dlinkCache = dlinkCache ?? BaiduDlinkCache(),
        super(
          tag: MediaItem(
            id: 'baidu_$fsId',
            // 隐私模式：锁屏/通知不露文件名/书名。
            title: privacy ? (privacyTitle?.trim().isNotEmpty == true ? privacyTitle!.trim() : '♪') : _displayName(name),
            album: privacy ? 'EchoRead' : '百度网盘',
            extras: _skipExtras(folderPath, path, fileIndex, fileCount),
          ),
        );

  /// 跳过片头片尾按「目录（书）+ 文件」定位；Baidu 源也带上这份上下文。
  static Map<String, dynamic>? _skipExtras(
    String? folderPath,
    String path,
    int? fileIndex,
    int? fileCount,
  ) {
    final hasFolder = folderPath != null && folderPath.isNotEmpty;
    if (!hasFolder && fileIndex == null) return null;
    final extras = <String, dynamic>{};
    if (hasFolder) {
      extras['baiduFolderPath'] = folderPath;
      extras['baiduFilePath'] = path;
    }
    if (fileIndex != null) extras['baiduFileIndex'] = fileIndex;
    if (fileCount != null) extras['baiduFileCount'] = fileCount;
    return extras;
  }

  final int fsId;
  final String path;
  final String name;

  /// 所在网盘目录（书）路径与集下标：供跳过片头片尾/设置面板识别「哪本书哪一集」。
  final String? folderPath;
  final int? fileIndex;
  final int? fileCount;

  /// 隐私模式：锁屏/控制中心只显示占位标题。
  final bool privacy;
  final String? privacyTitle;

  /// 文件总字节数（StreamAudioResponse.sourceLength 用）。
  final int size;

  /// 直链解析成功回调（调试/日志）。
  final void Function(String dlink)? onResolved;

  final BaiduDlinkCache _dlinkCache;

  /// 服务器忽略 Range 回 200 时，最多顺序跳读这么多字节再交付；
  /// 超过就明确报错（seek 不受支持），别为了跳一下拖几百 MB。
  static const int _maxSequentialSkip = 8 * 1024 * 1024;

  /// 响应体读取空闲超时：这么久收不到任何字节就认为连接死了。
  /// [BaiduHttp.sendWithRedirects] 的 30s 只保护「等响应头」，覆盖不到慢慢滴
  /// 数据的半断开连接。下游（播放器缓冲满/暂停）pause 订阅时计时器随之停摆，
  /// 不会误杀正常背压。测试可缩短。
  static Duration idleTimeoutForTesting = const Duration(seconds: 45);

  /// 测试注入点：替换 http 客户端工厂（MockClient）。
  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  /// CDN 429 退避等待实现（测试注入假时钟/瞬时完成，避免真实等待）。
  @visibleForTesting
  static Future<void> Function(Duration duration) rateLimitSleep = (d) async {
    await Future<void>.delayed(d);
  };

  static int? _retryAfterMs(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header.trim());
    if (seconds == null || seconds < 0) return null;
    return seconds * 1000;
  }

  static String _displayName(String name) => book_files.cleanAudioTitle(name);

  /// 直链解析：走带过期预判与在途单飞的 [_dlinkCache]（同一缓存实例可由
  /// 播放队列在切集前预解析下一集，切过去后首个区间请求直接命中缓存 URL，
  /// 不必先等一次 filemetas 网络往返）。URL 临期或缺失时才重新解析。
  Future<String> _resolveDlink() {
    return _dlinkCache.resolve(fsId, (id) async {
      final link = await fetchRemoteDlink(id);
      onResolved?.call(link);
      return link;
    });
  }

  /// 从百度 API 现取一条带 access_token 的 dlink（API 层自带 111 刷新重试与限频退避）。
  static Future<String> fetchRemoteDlink(int fsId) async {
    final api = BaiduPanApi(tokenProvider: () async {
      final token = await BaiduStore.validAccessToken();
      if (token == null) throw const BaiduAuthRequired();
      return token;
    });
    return api.downloadLink(fsId);
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final from = start ?? 0;
    if (from < 0) {
      throw BaiduApiError('非法 Range 起点($from): $name');
    }
    if (end != null && end <= from) {
      throw BaiduApiError('非法 Range 区间($from-$end): $name');
    }
    // 缓存优先：自动缓存已下好的集直接读本地文件——断网也能连播、
    // 不吃流量、不吃 dlink 8 小时时效。
    final cached = await BaiduCacheManager.instance.cachedFileFor(fsId, path);
    if (cached != null) {
      return _serveLocal(cached, from, end);
    }
    // 彻底离线且无本地缓存：别连打两轮 _resolveDlink + dlink GET，
    // 立即失败交给播放侧「离线暂停等网」逻辑处理。
    if (WebDavNetwork.isOffline) {
      LogUtils.logw('BAIDU', 'stream $name offline and not cached, skip remote resolve');
      throw BaiduApiError('离线且未缓存: $name');
    }
    // attempt 只统计直链请求尝试（最多 2 次：原链 + 403/410 或瞬时网络异常后重解析一次）；
    // CDN 429 限频单独预算退避重试，不占直链名额、也不作废还有效的 dlink。
    var attempt = 0;
    var rateLimitRetries = 0;
    while (attempt < 2) {
      attempt++;
      String? triedDlink;
      try {
        final dlink = await _resolveDlink();
        triedDlink = dlink;
        // 每个响应一个独立 client：iOS AVPlayer 可能并发多个区间请求，
        // 共享 client 会在新请求进来时掐死仍在交付中的旧流。
        final client = clientFactory();
        http.StreamedResponse response;
        try {
          // just_audio 传入的 end 是排他端（AVPlayer 首个探测请求常为 bytes=0-1）。
          final String? range = end != null
              ? 'bytes=$from-${end - 1}'
              : (from > 0 ? 'bytes=$from-' : null);
          response = await BaiduHttp.sendWithRedirects(
            client,
            Uri.parse(dlink),
            range: range,
          );
        } catch (e) {
          client.close();
          rethrow;
        }

        // CDN 429 限频：dlink 签名并未失效，不能 invalidate 去重打 filemetas（否则加剧 API 31034）。
        // 在请求层原地退避重试，避免直接抛给上层触发「整队重装」恢复而放大请求风暴。
        if (response.statusCode == 429) {
          await response.stream.drain<void>().catchError((_) {});
          client.close();
          rateLimitRetries++;
          if (rateLimitRetries > 3 || WebDavNetwork.isOffline) {
            // 429 预算耗尽直接交还上层恢复，不走外层「重解析直链再试」分支，
            // 否则会多打一轮 CDN 请求（首发 1 + 退避 3 = 4 次后就该停手）。
            throw _BaiduStreamRateLimitException('dlink GET 429: $name');
          }
          final retryAfterMs = _retryAfterMs(response.headers['retry-after']);
          final rawMs = retryAfterMs ?? 500 * (1 << rateLimitRetries);
          final delayMs = rawMs > 15000 ? 15000 : (rawMs < 200 ? 200 : rawMs);
          LogUtils.logw('BAIDU', 'stream $name HTTP 429，第 $rateLimitRetries 次原地退避 ${delayMs}ms');
          await rateLimitSleep(Duration(milliseconds: delayMs));
          attempt--; // 不消耗直链重解析名额
          continue;
        }

        // 直链失效/权限没了：丢弃缓存直链重解析一次，还不行就真抛（第二次仍 403 也要清缓存，别把坏链留给下一集/重试）。
        if (response.statusCode == 403 || response.statusCode == 410) {
          await response.stream.drain<void>().catchError((_) {});
          client.close();
          _dlinkCache.invalidate(fsId, expectedUrl: dlink);
          if (attempt == 1) continue;
          throw BaiduApiError('dlink GET ${response.statusCode}: $name');
        }
        if (response.statusCode != 200 && response.statusCode != 206) {
          await response.stream.drain<void>().catchError((_) {});
          client.close();
          throw BaiduApiError('dlink GET ${response.statusCode}: $name');
        }
        final respCt = (response.headers['content-type'] ?? '').toLowerCase();
        if (respCt.contains('text/html') || respCt.contains('application/xhtml')) {
          await response.stream.drain<void>().catchError((_) {});
          client.close();
          LogUtils.loge('BAIDU', 'stream $name reject Content-Type $respCt');
          throw _BaiduNonAudioResponseException();
        }
        try {
          return _responseOf(client, response, from: from, end: end);
        } catch (_) {
          await response.stream.drain<void>().catchError((_) {});
          client.close();
          rethrow;
        }
      } catch (e) {
        if (e is _BaiduStreamRateLimitException) rethrow;
        if (attempt >= 2 ||
            e is BaiduAuthRequired ||
            e is _BaiduNonAudioResponseException ||
            WebDavNetwork.isOffline) {
          if (e is BaiduAuthRequired) BaiduStore.noteAuthRequired();
          // 网络异常消息可能内嵌完整 URL（含 dlink 签名/token）：只落已脱敏消息或类型名。
          final detail = e is BaiduApiError ? e.message : '${e.runtimeType}';
          LogUtils.loge('BAIDU', 'stream $name failed: $detail');
          rethrow;
        }
        if (triedDlink != null) _dlinkCache.invalidate(fsId, expectedUrl: triedDlink);
      }
    }
    throw BaiduApiError('dlink 重试后仍失败: $name');
  }

  /// 本地缓存文件伺服：分块流式读（async* 按需拉取，背压安全，不整读进内存），
  /// Range 语义与远端一致；流结束/取消即关句柄。
  Future<StreamAudioResponse> _serveLocal(File file, int from, int? end) async {
    final total = await file.length();
    final start = from.clamp(0, total);
    final lastExclusive = (end ?? total).clamp(start, total);
    final raf = await file.open(mode: FileMode.read);
    await raf.setPosition(start);
    final length = lastExclusive - start;
    return StreamAudioResponse(
      sourceLength: total,
      contentLength: length,
      offset: start,
      contentType: _contentTypeOf(path),
      stream: _fileChunks(raf, length),
      rangeRequestsSupported: true,
    );
  }

  /// 本地缓存文件分块读取：读不满声明长度就是缓存被外部截断/写坏，
  /// 发 error 让播放器走恢复（重下），不能当正常文件交付。
  Stream<List<int>> _fileChunks(RandomAccessFile raf, int remaining) async* {
    var left = remaining;
    try {
      const chunkSize = 512 * 1024;
      while (left > 0) {
        final data = await raf.read(math.min(chunkSize, left));
        if (data.isEmpty) {
          throw BaiduApiError('本地缓存短读(${remaining - left}/$remaining 字节): $name');
        }
        left -= data.length;
        yield data;
      }
    } finally {
      await raf.close();
    }
  }

  /// 把已建立的响应按 206/200 两种形态翻译成播放器要的语义。
  StreamAudioResponse _responseOf(
    http.Client client,
    http.StreamedResponse response, {
    required int from,
    required int? end,
  }) {
    final contentType = _contentTypeOf(path);
    if (response.statusCode == 206) {
      // 206 必须能自证「这截数据从哪开始、总共多长」，否则拼接就是瞎拼。
      final header = response.headers['content-range'];
      final match = header == null
          ? null
          : RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(header.trim());
      if (match == null) {
        throw BaiduApiError('206 缺 Content-Range: $name');
      }
      final respStart = int.tryParse(match.group(1)!);
      final respEnd = int.tryParse(match.group(2)!);
      final totalText = match.group(3)!;
      final parsedTotal = int.tryParse(totalText);
      // 超长/畸形数字 tryParse 会给 null：当成「协议不可信」拒绝，而不是让
      // FormatException 从流里炸出去。
      if (respStart == null || respEnd == null || (totalText != '*' && parsedTotal == null)) {
        throw BaiduApiError('206 Content-Range 数值非法: $name');
      }
      final total = totalText == '*' ? (size > 0 ? size : null) : parsedTotal;
      if (respStart != from) {
        throw BaiduApiError('206 起点错位($respStart!=$from): $name');
      }
      if (respEnd < respStart) {
        throw BaiduApiError('206 区间非法($respStart-$respEnd): $name');
      }
      if (total != null && size > 0 && total != size) {
        throw BaiduApiError('206 总长与目录不符($total/$size): $name');
      }
      if (total != null && respEnd >= total) {
        throw BaiduApiError('206 终点越界($respEnd/$total): $name');
      }
      final windowLength = respEnd - respStart + 1;
      // Content-Length 必须和 Content-Range 声明一致；不一致说明中间有代理截断/
      // 压缩，交给播放器就是错位拼接。
      final declared = response.contentLength;
      if (declared != null && declared != windowLength) {
        throw BaiduApiError('206 Content-Length 与 Content-Range 不一致($declared/$windowLength): $name');
      }
      // 播放器要的是 [from, end)：服务器给多了只交付请求区间；给少了按实际窗口
      // 交付（通常是文件尾）。两种都按声明长度核对实收字节，短读不得当正常 EOF。
      final requestedLength = end == null ? null : end - from;
      final expected = requestedLength != null && requestedLength < windowLength ? requestedLength : windowLength;
      return StreamAudioResponse(
        sourceLength: total,
        contentLength: expected,
        offset: respStart,
        contentType: contentType,
        stream: _ownedBy(
          client,
          response.stream,
          take: expected < windowLength ? expected : null,
          expectedBytes: expected,
          idleTimeout: idleTimeoutForTesting,
        ),
        rangeRequestsSupported: true,
      );
    }
    // 200：完整文件从字节 0 开始。目录里登记过大小就交叉核对（防串版本）。
    final declared = response.contentLength;
    final total = declared ?? (size > 0 ? size : null);
    if (total != null && size > 0 && total != size) {
      throw BaiduApiError('200 长度与目录不符($total/$size): $name');
    }
    if (from > _maxSequentialSkip) {
      throw BaiduApiError('服务器不支持 Range 且跳读过大会下载整文件: $name');
    }
    final remaining = total == null ? null : total - from;
    if (remaining != null && remaining < 0) {
      throw BaiduApiError('200 起点越界($from/$total): $name');
    }
    final requestedLength = end == null ? null : end - from;
    final contentLength = requestedLength == null
        ? remaining
        : (remaining == null ? requestedLength : math.min(requestedLength, remaining));
    return StreamAudioResponse(
      sourceLength: total,
      contentLength: contentLength,
      offset: from,
      contentType: contentType,
      // 播放器要的是 [from, end) 的数据：先跳过 from 字节，有 end 时只交付 requestedLength 字节。
      stream: _ownedBy(
        client,
        response.stream,
        skip: from,
        take: end == null ? null : contentLength,
        expectedBytes: contentLength,
        idleTimeout: idleTimeoutForTesting,
      ),
      rangeRequestsSupported: true,
    );
  }

  /// 流的归属包装：转发暂停/恢复（保住背压），流完/出错/取消时关掉专属 client。
  /// [skip] > 0 时先丢弃这么多字节（服务器忽略 Range 回了整个文件）。
  /// [take] != null 时最多交付这么多字节（如 AVPlayer 的 `bytes=0-1` 探测请求）。
  /// [expectedBytes] != null 时核对实收字节：少一个字节都算短读，发 error 而不是
  /// 安静地以 EOF 结束（否则播放器会把截断的音频当完整文件）。
  /// [idleTimeout] 期间收不到任何字节 → 关连接并报错，防半断开连接无限缓冲。
  Stream<List<int>> _ownedBy(
    http.Client client,
    Stream<List<int>> inner, {
    int skip = 0,
    int? take,
    int? expectedBytes,
    Duration? idleTimeout,
  }) {
    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? sub;
    Timer? idleTimer;
    var remainingSkip = skip;
    var remainingTake = take;
    var delivered = 0;
    var closed = false;

    void cancelIdle() {
      idleTimer?.cancel();
      idleTimer = null;
    }

    void armIdle() {
      cancelIdle();
      final timeout = idleTimeout;
      if (timeout == null || closed) return;
      idleTimer = Timer(timeout, () {
        idleTimer = null;
        if (closed) return;
        closed = true;
        unawaited(sub?.cancel());
        client.close();
        if (!controller.isClosed) {
          controller.addError(
            BaiduApiError('流读取空闲超时(${timeout.inSeconds}s, 已收 $delivered/${expectedBytes ?? '?'} 字节): $name'),
          );
          unawaited(controller.close());
        }
      });
    }

    void finish() {
      if (closed) return;
      closed = true;
      cancelIdle();
      unawaited(sub?.cancel());
      client.close();
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }

    controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        if (remainingTake != null && remainingTake! <= 0) {
          finish();
          return;
        }
        armIdle();
        sub = inner.listen((chunk) {
          if (closed) return;
          armIdle();
          if (remainingSkip > 0) {
            if (chunk.length <= remainingSkip) {
              remainingSkip -= chunk.length;
              return;
            }
            chunk = chunk.sublist(remainingSkip);
            remainingSkip = 0;
          }
          if (remainingTake != null) {
            if (remainingTake! <= 0) {
              finish();
              return;
            }
            if (chunk.length >= remainingTake!) {
              final piece = chunk.length == remainingTake! ? chunk : chunk.sublist(0, remainingTake!);
              remainingTake = 0;
              delivered += piece.length;
              controller.add(piece);
              finish();
              return;
            }
            remainingTake = remainingTake! - chunk.length;
          }
          delivered += chunk.length;
          controller.add(chunk);
        }, onError: (Object e, StackTrace st) {
          if (closed) return;
          closed = true;
          cancelIdle();
          client.close();
          if (!controller.isClosed) {
            controller.addError(e, st);
            // just_audio 本地代理忽略 onError 并等待 onDone 结束响应；
            // 出错后不 close 会导致请求永久挂起。
            unawaited(controller.close());
          }
        }, onDone: () {
          if (closed) return;
          final expected = expectedBytes;
          final short = expected != null && delivered < expected;
          closed = true;
          cancelIdle();
          client.close();
          if (!controller.isClosed) {
            if (short) {
              controller.addError(BaiduApiError('响应短读($delivered/$expected 字节): $name'));
            }
            unawaited(controller.close());
          }
        });
      },
      onPause: () {
        sub?.pause();
        cancelIdle();
      },
      onResume: () {
        sub?.resume();
        armIdle();
      },
      onCancel: () async {
        closed = true;
        cancelIdle();
        await sub?.cancel();
        client.close();
      },
    );
    return controller.stream;
  }
}

/// 按扩展名给 MIME（与 WebDAV 共用 book_files.audioMimeType 单一真相源）。
String _contentTypeOf(String path) => book_files.audioMimeType(path);

/// 百度音频扩展名白名单（委托给 [book_files.isPlayablePath]，与 WebDAV 播放侧
/// 共用一份口径：FLAC / WAV / Ogg / Opus / AIFF / CAF 按平台解码能力放行；
/// APE / WMA 两个平台都没有原生解码器，不能假装支持）。
class BaiduAudioFilter {
  BaiduAudioFilter._();

  static bool isAudio(String path, {bool? ios}) =>
      book_files.isPlayablePath(path, ios: ios ?? Platform.isIOS);

  /// 目录里的音频条目（过滤 + 保序）。
  static List<BaiduEntry> audioEntriesOf(List<BaiduEntry> entries, {bool? ios}) =>
      entries.where((e) => !e.isDirectory && isAudio(e.path, ios: ios)).toList();
}
