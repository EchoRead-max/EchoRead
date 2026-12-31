import 'dart:async';
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// 一次封面同步的结果。
enum CoverSyncResult {
  /// 已写入书目录（cover.jpg / cover.png）。
  uploaded,

  /// 按策略跳过：总开关关、已有用户封面、格式不支持、不是书的目录等。
  skipped,

  /// 列表或上传失败（网络/权限/服务器错误）。
  failed,
}

/// 封面同步到 WebDAV：把「刮削 / 内嵌 / 用户自定义」的封面写进书目录。
///
/// 规则：
/// * 目录里已经有任意常见封面（cover/folder/front）就不动，默认不覆盖；
/// * 只有用户主动换封面（explicitUserAction）或明确开启「允许替换」时，
///   才替换 cover.jpg / cover.jpeg / cover.png 这类本功能管理的文件；
///   用户自己的 folder.jpg / front.jpg 永远不碰；
/// * 格式按字节魔数决定扩展名（JPEG→cover.jpg，PNG→cover.png）；
/// * 走当前 WebDavApi 的连接池与安全重定向规则（跨域不带密码、HTTPS 不降级）。
class WebDavCoverSync {
  WebDavCoverSync._();

  /// 封面字节上限：再大就不是封面了。
  static const int maxCoverBytes = 10 * 1024 * 1024;

  /// 目录里认作「已有封面」的文件名（小写比较）。
  static const List<String> knownNames = [
    'cover.jpg',
    'cover.jpeg',
    'cover.png',
    'folder.jpg',
    'folder.jpeg',
    'folder.png',
    'front.jpg',
    'front.jpeg',
    'front.png',
  ];

  /// 测试可换成内存实现。
  static WebDavCoverTransport transport = const WebDavHttpCoverTransport();

  /// 按「书库 + 书路径」排队的同步锁：同一本书的同步必须串行。
  static final Map<String, Future<void>> _bookLocks = <String, Future<void>>{};

  static Future<CoverSyncResult> syncBytes({
    required WebDavConfig config,
    required String bookPath,
    required Uint8List bytes,
    bool explicitUserAction = false,
  }) async {
    if (!WebDavPrefs.coverSync) return CoverSyncResult.skipped;
    if (bytes.isEmpty || bytes.length > maxCoverBytes) return CoverSyncResult.skipped;
    final ext = _extensionOf(bytes);
    if (ext == null) return CoverSyncResult.skipped;
    final book = WebDavHref.normalize(bookPath);
    if (book.isEmpty) return CoverSyncResult.skipped;

    // 同一本书的同步串行执行：自动同步（内嵌封面）和用户手动换封面撞在一起时，
    // 两边各自「列目录 → 上传 → 清理旧格式」会交错，先发的旧封面可能后落地把
    // 新封面盖回去。锁按书库 + 书隔离，不同书互不阻塞。
    final key = '${WebDavApi.scopeKeyOf(config)}|$book';
    final previous = _bookLocks[key];
    final gate = Completer<void>();
    _bookLocks[key] = gate.future;
    try {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // 前一个同步失败不能挡住后一个。
        }
      }
      return await _syncBytesLocked(
        config: config,
        book: book,
        bytes: bytes,
        ext: ext,
        explicitUserAction: explicitUserAction,
      );
    } finally {
      if (identical(_bookLocks[key], gate.future)) _bookLocks.remove(key);
      if (!gate.isCompleted) gate.complete();
    }
  }

  static Future<CoverSyncResult> _syncBytesLocked({
    required WebDavConfig config,
    required String book,
    required Uint8List bytes,
    required String ext,
    required bool explicitUserAction,
  }) async {
    List<String> names;
    try {
      names = await transport.listFileNames(config, book);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cover sync list failed: $e');
      return CoverSyncResult.failed;
    }
    final actualByLower = {for (final name in names) name.toLowerCase(): name};
    final existing = [for (final name in knownNames) if (actualByLower.containsKey(name)) name];
    final managedExisting = [
      for (final name in knownNames)
        if (name.startsWith('cover.') && actualByLower.containsKey(name)) actualByLower[name]!,
    ];
    final mayReplace = explicitUserAction || WebDavPrefs.coverSyncOverwrite;
    if (existing.isNotEmpty) {
      final managed = managedExisting.isNotEmpty;
      if (!managed || !mayReplace) return CoverSyncResult.skipped;
    }

    final targetFileName = 'cover.$ext';
    final target = '${book == '/' ? '' : book}/$targetFileName';
    try {
      final ok = await transport.put(
        config,
        target,
        bytes,
        ext == 'png' ? 'image/png' : 'image/jpeg',
      );
      if (!ok) return CoverSyncResult.failed;
      // 新封面换了格式（如 cover.png → cover.jpg）：旧的管理文件必须删掉，
      // 否则目录里同时存在两张 cover，别的设备/下次列目录可能优先读到旧图。
      // 只动 cover.*，用户自己的 folder/front 永远不碰；删除失败只告警不反悔上传。
      for (final oldName in managedExisting) {
        if (oldName.toLowerCase() == targetFileName) continue;
        final oldPath = '${book == '/' ? '' : book}/$oldName';
        try {
          final removed = await transport.delete(config, oldPath);
          if (!removed) LogUtils.logw('WEBDAV', 'cover sync stale file delete failed: $oldPath');
        } catch (e) {
          LogUtils.logw('WEBDAV', 'cover sync stale file delete failed: $oldPath ($e)');
        }
      }
      LogUtils.log('WEBDAV', 'cover synced -> $target');
      return CoverSyncResult.uploaded;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cover sync put failed: $e');
      return CoverSyncResult.failed;
    }
  }

  /// 从 https 地址下载封面再同步（只接受 https，和元数据图源策略一致）。
  static Future<CoverSyncResult> syncFromUrl({
    required WebDavConfig config,
    required String bookPath,
    required String coverUrl,
    bool explicitUserAction = false,
  }) async {
    if (!WebDavPrefs.coverSync) return CoverSyncResult.skipped;
    final uri = Uri.tryParse(coverUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return CoverSyncResult.skipped;
    final client = http.Client();
    try {
      // 重定向必须逐跳重建请求：http.Request 绑定初始 URL，循环里复用同一个
      // 对象会把 4 跳全部打在原地址上（防盗链 302 的封面永远下不下来）。
      var currentUri = uri;
      http.StreamedResponse? streamed;
      for (var hop = 0; hop <= 3; hop++) {
        final request = http.Request('GET', currentUri)..followRedirects = false;
        streamed = await client.send(request).timeout(const Duration(seconds: 20));
        if (hop < 3 && streamed.statusCode >= 300 && streamed.statusCode < 400) {
          final location = streamed.headers['location'];
          if (location == null || location.trim().isEmpty) {
            // 没有 Location 也要把正文丢掉，别把连接一直占着。
            await streamed.stream.drain<void>().catchError((_) {});
            return CoverSyncResult.failed;
          }
          await streamed.stream.drain<void>().catchError((_) {});
          final target = currentUri.resolve(location);
          if (currentUri.scheme == 'https' && target.scheme != 'https') return CoverSyncResult.failed;
          // 重定向目标自带 user:pass@ 时不能接受（凭据会被带到第三方主机）。
          if (target.userInfo.isNotEmpty) return CoverSyncResult.failed;
          currentUri = target;
          continue;
        }
        break;
      }
      if (streamed == null) return CoverSyncResult.failed;
      if (streamed.statusCode != 200) {
        await streamed.stream.drain<void>().catchError((_) {});
        return CoverSyncResult.failed;
      }
      // 边收边限：chunked（无 Content-Length）的响应也不会把内存吃爆。
      final builder = BytesBuilder(copy: false);
      await for (final chunk in streamed.stream.timeout(const Duration(seconds: 20))) {
        builder.add(chunk);
        if (builder.length > maxCoverBytes) {
          return CoverSyncResult.skipped;
        }
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty || bytes.length > maxCoverBytes) return CoverSyncResult.skipped;
      return await syncBytes(
        config: config,
        bookPath: bookPath,
        bytes: bytes,
        explicitUserAction: explicitUserAction,
      );
    } catch (e) {
      LogUtils.loge('WEBDAV', 'cover sync download failed: $e');
      return CoverSyncResult.failed;
    } finally {
      client.close();
    }
  }

  /// JPEG / PNG 魔数；其它格式不同步（没有转码器，不能瞎写扩展名）。
  static String? _extensionOf(List<int> bytes) {
    if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return 'jpg';
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    return null;
  }

  @visibleForTesting
  static void resetForTesting() {
    transport = const WebDavHttpCoverTransport();
    _bookLocks.clear();
  }
}

/// 封面同步的传输口子（测试换成内存实现，不联网）。
abstract class WebDavCoverTransport {
  const WebDavCoverTransport();

  /// 书目录下已有文件的文件名（不含目录）。
  Future<List<String>> listFileNames(WebDavConfig config, String bookPath);

  Future<bool> put(WebDavConfig config, String path, List<int> bytes, String contentType);

  /// 删除一个文件（清理旧的 cover.* 格式文件）。
  Future<bool> delete(WebDavConfig config, String path);
}

class WebDavHttpCoverTransport implements WebDavCoverTransport {
  const WebDavHttpCoverTransport();

  @override
  Future<List<String>> listFileNames(WebDavConfig config, String bookPath) async {
    const probe = WebDavHttpProbe();
    final reply = await probe.propfind(config, bookPath, depth: 1);
    // 列目录失败（网络/权限/服务器错误）不能当成「目录里没有封面」：那会绕过
    // 「已有用户封面就不动」的判断，把 cover.jpg 硬塞进已有 folder.jpg 的书目录。
    // 抛出去让 syncBytes 记成 failed。
    if (reply == null) throw StateError('cover sync list failed');
    if (reply.status == 404) return const [];
    if (reply.status != 207 && reply.status != 200) {
      throw StateError('cover sync list status ${reply.status}');
    }
    final requestPath = reply.requestPath.isEmpty ? WebDavHref.normalize(bookPath) : reply.requestPath;
    final entries = WebDavApi.parseMultiStatus(
      reply.body,
      requestPath: requestPath,
      rootPath: WebDavHref.normalize(config.rootPath),
    );
    return [
      for (final entry in entries)
        if (!entry.isCollection) entry.name,
    ];
  }

  @override
  Future<bool> put(WebDavConfig config, String path, List<int> bytes, String contentType) {
    return WebDavApi(config).putBytes(path, Uint8List.fromList(bytes), contentType: contentType);
  }

  @override
  Future<bool> delete(WebDavConfig config, String path) {
    return WebDavApi(config).deleteFile(path);
  }
}
