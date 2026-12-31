// StreamAudioSource 是 just_audio 官方提供的自定义数据源入口，虽标了
// @experimental，但没有别的办法在 Dart 侧控制重定向时的认证头。
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

/// 音频窗口/版本校验失败的类型。
///
/// 这些错误不能当成「成功但短」的音频交给播放器：必须让 errorStream 收到，
/// 由 [WebDavPlayback.handleError] 触发重新载入。
enum WebDavSourceExceptionType {
  /// 206 的起点/终点/总长和请求窗口对不上。
  invalidRange,

  /// Content-Length 声明长度和 Content-Range 不一致，或实际字节数超出。
  lengthMismatch,

  /// 实际收到的字节数少于声明（断流/短读）。
  incomplete,

  /// 同文件后续窗口的验证器/总长/内容类型和首次锁定值不一致。
  versionChanged,

  /// 服务器忽略 Range 且起始偏移太大，无法在不下载整文件的情况下定位。
  seekUnsupported,

  /// 服务器拒绝播放请求（401/403）：账号密码或访问权限问题。
  /// 重试同一份流不会变好，不能按断网等 30 分钟。
  authFailed,

  /// 服务器上找不到这一集（404/410）：文件被移动或删除。
  /// 同样不应进入「等网络恢复」的恢复链。
  notFound,

  /// 响应 200/206 但 Content-Type 是 text/html 等非音频类型（典型：公共 Wi-Fi
  /// 未认证的登录跳转页）。不能交给播放器，更不能进边播边缓存。
  unexpectedContent,
}

class WebDavSourceException implements Exception {
  const WebDavSourceException(this.type, {this.detail = ''});

  final WebDavSourceExceptionType type;
  final String detail;

  @override
  String toString() => switch (type) {
        WebDavSourceExceptionType.seekUnsupported => 'webdav.err_seek_unsupported'.tr(),
        WebDavSourceExceptionType.versionChanged => 'webdav.err_source_changed'.tr(),
        WebDavSourceExceptionType.authFailed => 'webdav.err_source_auth'.tr(),
        WebDavSourceExceptionType.notFound => 'webdav.err_source_missing'.tr(),
        _ => 'webdav.err_playback_source'.tr(),
      };
}

/// 首次响应锁定的验证器类型。弱 ETag 不作为强验证器（不能用于 If-Range）。
enum AudioValidatorType { strongEtag, strongLastModified, weak, none }

/// 后续窗口与锁定版本的关系。UNKNOWN 明确表示「无法证明同一版本」，
/// 绝不能被当成 VALID；是否继续由播放器的弱一致策略决定。
enum AudioVersionState { valid, unknown, changed }

class AudioVersionComparison {
  const AudioVersionComparison(this.state, {this.detail = ''});

  final AudioVersionState state;
  final String detail;

  bool get changed => state == AudioVersionState.changed;
}

/// 一个音频源锁定的版本信息：后续窗口必须与它一致，否则不得拼接。
class AudioSourceVersion {
  const AudioSourceVersion({
    this.etag = '',
    this.lastModified = '',
    this.total,
    this.contentType = '',
    this.validatorType = AudioValidatorType.none,
  });

  final String etag;
  final String lastModified;
  final int? total;
  final String contentType;
  final AudioValidatorType validatorType;

  factory AudioSourceVersion.fromHeaders(
    Map<String, String> headers, {
    int? total,
    required String contentType,
  }) {
    final rawEtag = headers['etag']?.trim() ?? '';
    // W/"..." 是弱验证器：不能当强 If-Range，也不参与强一致性匹配。
    final strongEtag = rawEtag.startsWith('W/') ? '' : rawEtag;
    final lastModified = headers['last-modified']?.trim() ?? '';
    final type = strongEtag.isNotEmpty
        ? AudioValidatorType.strongEtag
        : (lastModified.isNotEmpty ? AudioValidatorType.strongLastModified : (rawEtag.isNotEmpty ? AudioValidatorType.weak : AudioValidatorType.none));
    return AudioSourceVersion(
      etag: strongEtag,
      lastModified: lastModified,
      total: total,
      contentType: contentType,
      validatorType: type,
    );
  }

  /// If-Range 只能带强验证器；弱 ETag/缺失时返回 null，让服务器自行判断。
  String? get ifRangeValue => switch (validatorType) {
        AudioValidatorType.strongEtag => etag,
        AudioValidatorType.strongLastModified => lastModified,
        AudioValidatorType.weak || AudioValidatorType.none => null,
      };

  /// 后续响应和锁定版本的差异状态。
  ///
  /// VALID 只给「能被强验证器证明一致」的组合；强 ETag/Last-Modified 一侧缺失
  /// 或降级为弱 ETag 时统一是 UNKNOWN——继续播放是兼容策略，不代表版本已证明。
  AudioVersionComparison compare(AudioSourceVersion next) {
    if (total != null && next.total != null && total != next.total) {
      return const AudioVersionComparison(AudioVersionState.changed, detail: 'total');
    }
    if (contentType.isNotEmpty && next.contentType.isNotEmpty && contentType != next.contentType) {
      return const AudioVersionComparison(AudioVersionState.changed, detail: 'content-type');
    }
    if (validatorType == AudioValidatorType.strongEtag && next.validatorType == AudioValidatorType.strongEtag) {
      return etag == next.etag
          ? const AudioVersionComparison(AudioVersionState.valid)
          : const AudioVersionComparison(AudioVersionState.changed, detail: 'etag');
    }
    if (validatorType == AudioValidatorType.strongLastModified &&
        next.validatorType == AudioValidatorType.strongLastModified) {
      return lastModified == next.lastModified
          ? const AudioVersionComparison(AudioVersionState.valid)
          : const AudioVersionComparison(AudioVersionState.changed, detail: 'last-modified');
    }
    // 一侧有强验证器、另一侧没有（或只有弱 ETag）：无法证明同一版本，
    // 不声称强一致，但也不能据此判定变化。
    return const AudioVersionComparison(AudioVersionState.unknown, detail: 'validator-downgrade');
  }

  /// 兼容入口：仅 CHANGED 返回差异原因；VALID/UNKNOWN 都返回 null。
  String? difference(AudioSourceVersion next) {
    final result = compare(next);
    return result.changed ? result.detail : null;
  }
}

/// 一次 206 窗口的请求/响应数据，供校验器判断是否可以交给播放器。
class AudioWindow {
  const AudioWindow({
    required this.requestedStart,
    required this.requestedEndInclusive,
    required this.responseStart,
    required this.responseEndInclusive,
    required this.total,
    this.declaredLength,
    this.receivedBytes,
  });

  final int requestedStart;
  final int requestedEndInclusive;
  final int responseStart;
  final int responseEndInclusive;
  final int? total;
  final int? declaredLength;
  final int? receivedBytes;

  int get expectedBytes => responseEndInclusive - responseStart + 1;

  /// 校验范围/长度；通过返回 null，否则返回具体错误。
  WebDavSourceException? validate() {
    if (responseStart != requestedStart) {
      return WebDavSourceException(
        WebDavSourceExceptionType.invalidRange,
        detail: 'start $responseStart != $requestedStart',
      );
    }
    if (responseEndInclusive < responseStart || responseEndInclusive > requestedEndInclusive) {
      return WebDavSourceException(
        WebDavSourceExceptionType.invalidRange,
        detail: 'end $responseEndInclusive outside $requestedStart-$requestedEndInclusive',
      );
    }
    final value = total;
    if (value != null && value <= responseEndInclusive) {
      return WebDavSourceException(
        WebDavSourceExceptionType.invalidRange,
        detail: 'total $value <= end $responseEndInclusive',
      );
    }
    final declared = declaredLength;
    if (declared != null && declared != expectedBytes) {
      return WebDavSourceException(
        WebDavSourceExceptionType.lengthMismatch,
        detail: 'declared $declared != $expectedBytes',
      );
    }
    final received = receivedBytes;
    if (received != null && received != expectedBytes) {
      return WebDavSourceException(
        received < expectedBytes ? WebDavSourceExceptionType.incomplete : WebDavSourceExceptionType.lengthMismatch,
        detail: 'received $received != $expectedBytes',
      );
    }
    return null;
  }
}

/// 通过应用自己的安全网络层给 just_audio 供流。
///
/// 不能把 WebDAV 的 `Authorization` 直接交给 just_audio：它为了携带请求头会在
/// 本地起代理，而代理跟随跨域重定向后仍会把原始请求头带到新域名（0.10.6 的
/// `_proxyHandlerForUri` 会复用 `redirectedUri` 和原始 headers）。这里改用
/// [WebDavApi.getWithRedirects]：同源才带认证、跨域自动去掉，HTTPS 不允许降级，
/// 并且每次 Range 请求都重新解析重定向（签名 URL 过期也能拿到新地址）。
class WebDavStreamAudioSource extends StreamAudioSource {
  WebDavStreamAudioSource({
    required this.config,
    required this.entry,
    super.tag,
    this.onChunk,
    this.onWindowEnd,
  });

  final WebDavConfig config;
  final WebDavEntry entry;

  /// 边播边缓存：收到的字节（绝对偏移 + 数据）顺手交给缓存写盘器。
  final void Function(int offset, List<int> bytes)? onChunk;

  /// 一个窗口的流结束：让写盘器把句柄关掉，下个窗口再追加。
  final Future<void> Function()? onWindowEnd;

  /// 最近一次失败的源错误类型（播放侧据此决定要不要继续重试：
  /// 「服务器不支持定位」重试同一份流没有意义）。
  static WebDavSourceExceptionType? lastErrorType;

  /// 出错音源的归属（entry.href）：静态错误可能被队列里其它集覆盖，
  /// 恢复逻辑采信前先核对是不是当前出错集。
  static String? lastErrorKey;

  /// 网络活动超时：这么久收不到任何数据才认为连接死了。播放器输出端停住
  /// （AVPlayer 缓冲满/暂停）不会触发它——输出停滞不是网络停滞，不能误杀。
  static const Duration _networkTimeout = Duration(seconds: 45);

  /// 单次向服务器请求的窗口大小。播放器的初始 Range 是「从当前位置到文件尾」
  /// 的开放区间，照单全收的话整本书都会被拉进 just_audio 本地代理的内存：
  /// 大文件内存暴涨，且代理消费端（AVPlayer 缓冲满/暂停）一停止读取，
  /// 停滞超时还会误判把流杀掉——这就是「大文件无法播放」的根因。
  /// 改为按窗口取数：一次只取 8MB，代理只缓冲一个窗口，播放器按
  /// Content-Range 知道全长后会自己按需发起后续 Range。
  static const int _windowBytes = 8 * 1024 * 1024;

  /// 服务器忽略 Range 返回 200 时最多允许从文件头跳过这么多字节（2 个窗口）。
  /// 再大就不值得等：直接报 seekUnsupported，让用户看到明确原因。
  static const int _maxSkipBytes = 2 * _windowBytes;

  /// 206 但缺 Content-Range 的兼容兜底上限：不能因为网关不合法就一次把几百 MB
  /// 剩余文件直接交给播放器（会绕过正常分窗口策略）。
  static const int _maxNoContentRangeBytes = 8 * 1024 * 1024;

  /// 首次响应锁定的版本（强 ETag/Last-Modified、总长、内容类型）。
  /// 后续窗口必须与它一致，否则不得拼接不同版本。
  AudioSourceVersion? _version;

  /// If-Range 的初值：服务器目录里给的强验证器；弱 ETag 不能当强 If-Range。
  String? get _entryIfRange {
    final etag = entry.etag.trim();
    if (etag.isNotEmpty && !etag.startsWith('W/')) return etag;
    return entry.lastModified.trim().isEmpty ? null : entry.lastModified.trim();
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    try {
      return await _request(start, end);
    } on WebDavSourceException catch (e) {
      lastErrorType = e.type;
      lastErrorKey = entry.hrefPath;
      rethrow;
    }
  }

  Future<StreamAudioResponse> _request([int? start, int? end]) async {
    final from = start ?? 0;
    if (from < 0) {
      throw const WebDavSourceException(WebDavSourceExceptionType.invalidRange, detail: 'negative start');
    }
    // just_audio 传进来的 end 是排他端（endEx）。
    final lastInclusive = end == null ? null : end - 1;
    final requestedEnd = lastInclusive == null
        ? from + _windowBytes - 1
        : math.min(lastInclusive, from + _windowBytes - 1);
    if (requestedEnd < from) {
      throw WebDavSourceException(
        WebDavSourceExceptionType.invalidRange,
        detail: 'empty window $from-$requestedEnd',
      );
    }
    final range = 'bytes=$from-$requestedEnd';
    // 同文件后续窗口用锁定的强验证器；首个窗口用目录里的强验证器。
    final ifRange = from > 0 ? (_version?.ifRangeValue ?? _entryIfRange) : null;
    final http.StreamedResponse response;
    try {
      response = await WebDavApi(config).getWithRedirects(
        entry.hrefPath,
        range: range,
        ifRange: ifRange,
        // 让服务器别压缩音频：Content-Length 才和 Content-Range 对得上。
        extraHeaders: const {'Accept-Encoding': 'identity'},
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'audio source GET ${entry.hrefPath} failed: $e');
      rethrow;
    }

    final contentType = _contentTypeOf(response.headers['content-type'], entry.name);
    final status = response.statusCode;
    try {
      // 公共 Wi-Fi（酒店/机场/高铁）未认证时会返回 200 text/html 登录页；
      // 必须在这里拦下，避免播放器误播 HTML 或 onChunk 把 HTML 写进缓存。
      final lowerContentType = contentType.toLowerCase();
      if (lowerContentType.contains('text/html') ||
          lowerContentType.contains('application/xhtml')) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.unexpectedContent,
          detail: 'Content-Type "$contentType"',
        );
      }
      if (status == 206) {
        final header = response.headers['content-range'];
        final parsed = header == null ? null : _parseContentRange(header);
        if (parsed == null) {
          // 有的 WebDAV 网关 206 但不带 Content-Range。没有它就没法核对
          // 「这截数据从哪开始」，只能拿目录里登记的长度自证：
          //   * 目录有长度：实收字节必须正好等于「目录长度 - 起点」；
          //   * 目录没长度：只敢接从 0 开始的响应，且不猜总长（sourceLength 留空）。
          final declared = response.contentLength;
          if (declared == null || declared <= 0) {
            throw WebDavSourceException(
              WebDavSourceExceptionType.invalidRange,
              detail: 'bad content-range "$header"',
            );
          }
          if (declared > _maxNoContentRangeBytes) {
            throw WebDavSourceException(
              WebDavSourceExceptionType.invalidRange,
              detail: 'no content-range and response too large ($declared bytes)',
            );
          }
          final listed = entry.contentLength;
          final knownTotal = listed != null && listed > 0 ? listed : null;
          if (knownTotal != null) {
            final remaining = knownTotal - from;
            if (remaining <= 0 || declared != remaining) {
              throw WebDavSourceException(
                WebDavSourceExceptionType.invalidRange,
                detail: 'no content-range: declared $declared != remaining $remaining',
              );
            }
          } else if (from > 0) {
            throw WebDavSourceException(
              WebDavSourceExceptionType.invalidRange,
              detail: 'no content-range and no listed size at offset $from',
            );
          }
          final version = AudioSourceVersion.fromHeaders(
            response.headers,
            total: knownTotal,
            contentType: contentType,
          );
          _checkVersion(version, total: knownTotal);
          LogUtils.logw('WEBDAV', 'audio source 206 without content-range: ${entry.hrefPath} @$from/${knownTotal ?? '?'}');
          return StreamAudioResponse(
            sourceLength: knownTotal,
            contentLength: declared,
            offset: from,
            contentType: contentType,
            stream: _checkedStream(
              response,
              declared,
              offset: from,
              onChunk: onChunk,
              onWindowEnd: onWindowEnd,
            ).timeout(_networkTimeout),
          );
        }
        final window = AudioWindow(
          requestedStart: from,
          requestedEndInclusive: requestedEnd,
          responseStart: parsed.start,
          responseEndInclusive: parsed.end,
          // 有的网关回 `bytes a-b/*`（不给总长）。目录里登记过大小就拿来用：
          // 播放器必须知道整份多长，否则大文件可能被当成「就这一窗口」。
          total: parsed.total ?? entry.contentLength,
          declaredLength: response.contentLength,
        );
        final invalid = window.validate();
        if (invalid != null) throw invalid;
        final knownTotal = parsed.total ?? entry.contentLength;
        final version = AudioSourceVersion.fromHeaders(
          response.headers,
          total: knownTotal,
          contentType: contentType,
        );
        _checkVersion(version, total: knownTotal);
        final expected = window.expectedBytes;
        return StreamAudioResponse(
          sourceLength: knownTotal,
          contentLength: expected,
          offset: parsed.start,
          contentType: contentType,
          stream: _checkedStream(
            response,
            expected,
            offset: parsed.start,
            onChunk: onChunk,
            onWindowEnd: onWindowEnd,
          ).timeout(_networkTimeout),
        );
      }
      if (status != 200) {
        // 非 200 的正文不会再用：先释放连接，避免 401/404 一路把连接池占住。
        WebDavApi.closeBody(response);
        // 认证/权限失败和「这一集没了」都不是网络抖动：播放侧要据此直接
        // 给出具体原因，而不是退避三轮后再等网络 30 分钟。
        if (status == 401 || status == 403) {
          throw WebDavSourceException(
            WebDavSourceExceptionType.authFailed,
            detail: 'HTTP $status',
          );
        }
        if (status == 404 || status == 410) {
          throw WebDavSourceException(
            WebDavSourceExceptionType.notFound,
            detail: 'HTTP $status',
          );
        }
        throw WebDavException('webdav.err_playback_source'.tr(), statusCode: status);
      }

      // 服务器忽略了 Range、回了整个文件。
      // 发过 If-Range 还回 200 有两种可能：文件真的换了，或者服务器根本
      // 不认 Range。只有响应里的强验证器和 If-Range 对得上，才能确认是
      // 「同一份文件、只是不认 Range」，继续顺序读；否则不能拼接。
      if (from > 0 && ifRange != null) {
        final responseVersion = AudioSourceVersion.fromHeaders(
          response.headers,
          total: response.contentLength ?? entry.contentLength,
          contentType: contentType,
        );
        final sameEtag = responseVersion.validatorType == AudioValidatorType.strongEtag &&
            responseVersion.etag == ifRange;
        final sameLastModified = responseVersion.validatorType == AudioValidatorType.strongLastModified &&
            responseVersion.lastModified == ifRange;
        if (!sameEtag && !sameLastModified) {
          throw WebDavSourceException(
            WebDavSourceExceptionType.versionChanged,
            detail: 'If-Range ignored at $from',
          );
        }
        LogUtils.logw('WEBDAV', 'server ignored range (version unchanged), sequential fallback at $from');
      }
      // 从文件头开始顺序读：允许。中途拖动后想跳过一大段：只允许有限跳过，
      // 再大就是不支持高效定位，明确失败而不是先下几百 MB。
      if (from > _maxSkipBytes) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.seekUnsupported,
          detail: 'from $from > $_maxSkipBytes',
        );
      }
      final total = response.contentLength ?? entry.contentLength;
      if (total == null || total <= from) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.invalidRange,
          detail: 'total $total <= from $from',
        );
      }
      final declared = response.contentLength;
      if (declared != null && declared != total) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.lengthMismatch,
          detail: '200 length $declared != total $total',
        );
      }
      if (entry.contentLength != null && entry.contentLength! > 0 && entry.contentLength != total) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.versionChanged,
          detail: 'listed ${entry.contentLength} != 200 total $total',
        );
      }
      final take = math.min(requestedEnd, total - 1) - from + 1;
      if (take <= 0) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.invalidRange,
          detail: 'take $take',
        );
      }
      final version = AudioSourceVersion.fromHeaders(
        response.headers,
        total: total,
        contentType: contentType,
      );
      _checkVersion(version, total: total);
      return StreamAudioResponse(
        sourceLength: total,
        contentLength: take,
        offset: from,
        contentType: contentType,
        stream: _slice(
          response,
          from,
          take,
          chunkOffset: from,
          onChunk: onChunk,
          onWindowEnd: onWindowEnd,
        ).timeout(_networkTimeout),
      );
    } catch (e) {
      WebDavApi.closeBody(response);
      rethrow;
    }
  }

  /// 首次响应锁定版本；后续窗口比较总长/强验证器/内容类型。
  void _checkVersion(AudioSourceVersion next, {required int? total}) {
    final locked = _version;
    if (locked == null) {
      // 目录里登记过的大小也是版本的一部分：对不上说明服务器文件换过了。
      final listed = entry.contentLength;
      if (listed != null && listed > 0 && total != null && listed != total) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.versionChanged,
          detail: 'listed $listed != response total $total',
        );
      }
      _version = next;
      return;
    }
    final comparison = locked.compare(next);
    if (comparison.changed) {
      throw WebDavSourceException(
        WebDavSourceExceptionType.versionChanged,
        detail: comparison.detail,
      );
    }
  }

  /// 逐块核对实际字节数：短读报 incomplete，超长报 lengthMismatch，
  /// 绝不把「成功但短/多」的流交给播放器。
  ///
  /// [onChunk] 是边播边缓存的旁路：按绝对偏移把收到的字节交给写盘器；
  /// [onWindowEnd] 在每个窗口结束时关掉写盘句柄（下个窗口再追加）。
  static Stream<List<int>> _checkedStream(
    http.StreamedResponse response,
    int expected, {
    int offset = 0,
    void Function(int offset, List<int> bytes)? onChunk,
    Future<void> Function()? onWindowEnd,
  }) async* {
    var received = 0;
    try {
      try {
        await for (final chunk in response.stream) {
          if (chunk.isEmpty) continue;
          if (received + chunk.length > expected) {
            throw WebDavSourceException(
              WebDavSourceExceptionType.lengthMismatch,
              detail: 'received > $expected',
            );
          }
          onChunk?.call(offset + received, chunk);
          received += chunk.length;
          yield chunk;
        }
      } catch (e) {
        // 连接中途断开（HTTP 层异常）同样是短读：统一成可识别的播放源错误。
        if (e is WebDavSourceException) rethrow;
        throw WebDavSourceException(
          WebDavSourceExceptionType.incomplete,
          detail: '$e',
        );
      }
      if (received != expected) {
        throw WebDavSourceException(
          received < expected ? WebDavSourceExceptionType.incomplete : WebDavSourceExceptionType.lengthMismatch,
          detail: 'received $received != $expected',
        );
      }
    } finally {
      WebDavApi.closeBody(response);
      if (onWindowEnd != null) await onWindowEnd();
    }
  }

  /// 丢掉前 [skip] 字节，最多输出 [take] 字节；取完就掐断底层连接
  /// （不再继续拉文件剩余部分）。跳过没完成/剩余没取满都算失败。
  static Stream<List<int>> _slice(
    http.StreamedResponse response,
    int skip,
    int take, {
    int chunkOffset = 0,
    void Function(int offset, List<int> bytes)? onChunk,
    Future<void> Function()? onWindowEnd,
  }) async* {
    var toSkip = skip;
    var remaining = take;
    var produced = 0;
    try {
      try {
        await for (final chunk in response.stream) {
          var data = chunk;
          if (toSkip > 0) {
            if (data.length <= toSkip) {
              toSkip -= data.length;
              continue;
            }
            data = data.sublist(toSkip);
            toSkip = 0;
          }
          if (data.length > remaining) data = data.sublist(0, remaining);
          if (data.isEmpty) continue;
          remaining -= data.length;
          onChunk?.call(chunkOffset + produced, data);
          produced += data.length;
          yield data;
          if (remaining <= 0) break;
        }
      } catch (e) {
        if (e is WebDavSourceException) rethrow;
        throw WebDavSourceException(
          WebDavSourceExceptionType.incomplete,
          detail: '$e',
        );
      }
      if (toSkip > 0) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.incomplete,
          detail: 'could not skip $skip (left $toSkip)',
        );
      }
      if (remaining > 0) {
        throw WebDavSourceException(
          WebDavSourceExceptionType.incomplete,
          detail: 'slice ended with $remaining bytes missing',
        );
      }
    } finally {
      WebDavApi.closeBody(response);
      if (onWindowEnd != null) await onWindowEnd();
    }
  }

  /// `Content-Range: bytes 100-999/1234` → (100, 999, 1234)；`*` 总长返回 null。
  static ({int start, int end, int? total})? _parseContentRange(String value) {
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalText = match.group(3)!;
    final total = totalText == '*' ? null : int.tryParse(totalText);
    // 超长/畸形数字 tryParse 会给 null：整条 Content-Range 视为不可解析。
    if (start == null || end == null || (totalText != '*' && total == null)) return null;
    return (start: start, end: end, total: total);
  }

  static String _contentTypeOf(String? header, String fileName) {
    final value = header?.trim() ?? '';
    if (value.isNotEmpty && !value.startsWith('application/octet-stream')) return value;
    return audioMimeType(fileName);
  }
}
