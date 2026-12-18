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

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final range = start == null ? null : 'bytes=$start-${end == null ? '' : end - 1}';
    final validator = entry.etag.isNotEmpty ? entry.etag : entry.lastModified;
    final http.StreamedResponse response;
    try {
      response = await WebDavApi(config).getWithRedirects(
        entry.hrefPath,
        range: range,
        ifRange: start != null && start > 0 && validator.isNotEmpty ? validator : null,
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
        final expectedStart = start ?? 0;
        if (parsed.start != expectedStart) {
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

      // 服务器忽略了 Range、回了整个文件：在 Dart 侧裁出请求的范围，不能把
      // 文件头当成请求起点交给播放器（否则拖动进度后听到的是错位内容）。
      final total = response.contentLength ?? entry.contentLength;
      if (start == null || start == 0) {
        return StreamAudioResponse(
          sourceLength: total,
          contentLength: total,
          offset: start == null ? null : 0,
          contentType: contentType,
          stream: response.stream.timeout(_stallTimeout),
        );
      }
      if (total == null || total <= start) {
        throw WebDavException('webdav.err_playback_source', statusCode: status);
      }
      final take = end == null ? total - start : math.min(end, total) - start;
      if (take <= 0) throw WebDavException('webdav.err_playback_source', statusCode: status);
      return StreamAudioResponse(
        sourceLength: total,
        contentLength: take,
        offset: start,
        contentType: contentType,
        stream: _slice(response.stream.timeout(_stallTimeout), start, take),
      );
    } catch (e) {
      WebDavApi.closeBody(response);
      rethrow;
    }
  }

  /// 丢掉前 [skip] 字节，最多输出 [take] 字节。
  static Stream<List<int>> _slice(Stream<List<int>> source, int skip, int take) async* {
    var toSkip = skip;
    var remaining = take;
    await for (final chunk in source) {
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
