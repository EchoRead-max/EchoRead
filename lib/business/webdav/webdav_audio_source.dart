// StreamAudioSource 是 just_audio 官方提供的自定义数据源入口，虽标了
// @experimental，但没有别的办法在 Dart 侧控制重定向时的认证头。
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';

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
    dynamic tag,
  }) : super(tag: tag);

  final WebDavConfig config;
  final WebDavEntry entry;

  static const Duration _stallTimeout = Duration(seconds: 45);

  /// 单次向服务器请求的窗口大小。播放器的初始 Range 是「从当前位置到文件尾」
  /// 的开放区间，照单全收的话整本书都会被拉进 just_audio 本地代理的内存：
  /// 大文件内存暴涨，且代理消费端（AVPlayer 缓冲满/暂停）一停止读取，
  /// 停滞超时还会误判把流杀掉——这就是「大文件无法播放」的根因。
  /// 改为按窗口取数：一次只取 8MB，代理只缓冲一个窗口，播放器按
  /// Content-Range 知道全长后会自己按需发起后续 Range。
  static const int _windowBytes = 8 * 1024 * 1024;

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final from = start ?? 0;
    // just_audio 传进来的 end 是排他端（endEx）。
    final lastInclusive = end == null ? null : end - 1;
    final serverLast = lastInclusive == null
        ? from + _windowBytes - 1
        : math.min(lastInclusive, from + _windowBytes - 1);
    final range = 'bytes=$from-$serverLast';
    final validator = entry.etag.isNotEmpty ? entry.etag : entry.lastModified;
    final http.StreamedResponse response;
    try {
      response = await WebDavApi(config).getWithRedirects(
        entry.hrefPath,
        range: range,
        ifRange: from > 0 && validator.isNotEmpty ? validator : null,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'audio source GET ${entry.hrefPath} failed: $e');
      rethrow;
    }

    final contentType = _contentTypeOf(response.headers['content-type'], entry.name);
    final status = response.statusCode;
    try {
      if (status == 206) {
        final header = response.headers['content-range'];
        final parsed = header == null ? null : _parseContentRange(header);
        if (parsed == null) {
          throw WebDavException('webdav.err_playback_source', statusCode: status);
        }
        if (parsed.start != from) {
          throw WebDavException('webdav.err_playback_source', statusCode: status);
        }
        return StreamAudioResponse(
          sourceLength: parsed.total,
          contentLength: parsed.end - parsed.start + 1,
          offset: parsed.start,
          contentType: contentType,
          stream: response.stream.timeout(_stallTimeout),
        );
      }
      if (status != 200) {
        throw WebDavException('webdav.err_playback_source', statusCode: status);
      }

      // 服务器忽略了 Range、回了整个文件：只裁出本窗口要的字节并掐断连接，
      // 不能把整本书拉进代理内存，也不能把文件头当成请求起点交给播放器
      // （否则拖动进度后听到的是错位内容）。
      final total = response.contentLength ?? entry.contentLength;
      if (total == null || total <= from) {
        throw WebDavException('webdav.err_playback_source', statusCode: status);
      }
      final take = math.min(serverLast, total - 1) - from + 1;
      if (take <= 0) {
        throw WebDavException('webdav.err_playback_source', statusCode: status);
      }
      return StreamAudioResponse(
        sourceLength: total,
        contentLength: take,
        offset: from,
        contentType: contentType,
        stream: _slice(response, from, take).timeout(_stallTimeout),
      );
    } catch (e) {
      WebDavApi.closeBody(response);
      rethrow;
    }
  }

  /// 丢掉前 [skip] 字节，最多输出 [take] 字节；取完就掐断底层连接
  /// （不再继续拉文件剩余部分）。
  static Stream<List<int>> _slice(http.StreamedResponse response, int skip, int take) async* {
    var toSkip = skip;
    var remaining = take;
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
        yield data;
        if (remaining <= 0) break;
      }
    } finally {
      WebDavApi.closeBody(response);
    }
  }

  /// `Content-Range: bytes 100-999/1234` → (100, 999, 1234)；`*` 总长返回 null。
  static ({int start, int end, int? total})? _parseContentRange(String value) {
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null) return null;
    final total = match.group(3)!;
    return (
      start: int.parse(match.group(1)!),
      end: int.parse(match.group(2)!),
      total: total == '*' ? null : int.parse(total),
    );
  }

  static String _contentTypeOf(String? header, String fileName) {
    final value = header?.trim() ?? '';
    if (value.isNotEmpty && !value.startsWith('application/octet-stream')) return value;
    final dot = fileName.lastIndexOf('.');
    final ext = dot < 0 ? '' : fileName.substring(dot + 1).toLowerCase();
    return switch (ext) {
      'mp3' => 'audio/mpeg',
      'm4a' || 'm4b' || 'aac' => 'audio/mp4',
      'flac' => 'audio/flac',
      'wav' => 'audio/wav',
      'ogg' || 'oga' => 'audio/ogg',
      'opus' => 'audio/opus',
      _ => 'application/octet-stream',
    };
  }
}
