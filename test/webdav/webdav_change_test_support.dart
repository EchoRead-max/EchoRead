import 'package:echoread/business/webdav/webdav_change_monitor.dart';
import 'package:echoread/business/webdav/webdav_models.dart';

/// 变化监控测试用的假服务器：一个目录一个标识、一份清单，记下每次被问到什么。
/// 不是测试文件（文件名不带 `_test`），给几个测试共用。
class FakeWebDavServer implements WebDavProbeClient {
  /// 目录 → 标识。
  final stamps = <String, String>{};

  /// 目录 → 名字 → 文件自己的标识（文件夹的值是空的）。
  final listings = <String, Map<String, String>>{};

  final calls = <(String, int)>[];
  var down = false;

  /// 假装认 If-None-Match（CloudDrive2 不认，照样回整份清单）。
  var honorsConditional = false;

  /// 目录不带 ETag / Last-Modified 的服务器。
  var noStamp = false;

  /// 目录的标识每次都不一样的服务器。
  var shakyStamp = false;
  var _version = 0;
  var _asks = 0;

  /// 放一个目录：标识换成新的。
  void dir(String path, Map<String, String> files) {
    stamps[path] = 'v${++_version}';
    listings[path] = Map.of(files);
  }

  @override
  Future<WebDavProbeReply?> propfind(
    WebDavConfig config,
    String dirPath, {
    required int depth,
    String? ifNoneMatch,
  }) async {
    final dir = WebDavHref.normalize(dirPath);
    calls.add((dir, depth));
    if (down) return null;
    final stamp = stamps[dir];
    if (stamp == null) return const WebDavProbeReply(404, '');
    if (depth == 0) {
      if (honorsConditional && ifNoneMatch == stamp) return WebDavProbeReply.notModified;
      final current = shakyStamp ? 's${++_asks}' : stamp;
      return WebDavProbeReply(207, webDavMultistatus(dir, current, const {}, noStamp: noStamp));
    }
    return WebDavProbeReply(207, webDavMultistatus(dir, stamp, listings[dir] ?? const {}, noStamp: noStamp));
  }
}

/// 拼一份 207 Multi-Status：第一行是目录自己，后面是 [files]。路径都挂在
/// `/dav` 下（同测试用的书库根路径）。
String webDavMultistatus(String dir, String stamp, Map<String, String> files, {bool noStamp = false}) {
  final own = noStamp
      ? ''
      : '<d:getetag>"$stamp"</d:getetag><d:getlastmodified>Thu, 17 Dec 2026 10:26:04 GMT</d:getlastmodified>';
  final rows = <String>[];
  for (final item in files.entries) {
    final name = item.key;
    if (name.endsWith('/')) {
      rows.add(_response('${_href(dir, name.substring(0, name.length - 1))}/', _subStamp, collection: true));
    } else {
      rows.add(_response(
        _href(dir, name),
        '<d:getetag>"${item.value}"</d:getetag><d:getcontentlength>10</d:getcontentlength>',
      ));
    }
  }
  return '<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">'
      '${_response(_href(dir), own, collection: true)}'
      '${rows.join()}'
      '</d:multistatus>';
}

const _subStamp = '<d:getetag>"sub"</d:getetag><d:getlastmodified>Thu, 17 Dec 2026 10:26:04 GMT</d:getlastmodified>';

String _href(String dir, [String name = '']) {
  final base = [for (final segment in WebDavHref.split(dir)) '/${Uri.encodeComponent(segment)}'].join();
  final tail = name.isEmpty ? '/' : '/${Uri.encodeComponent(name)}';
  return '/dav$base$tail';
}

String _response(String href, String props, {bool collection = false}) =>
    '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
    '<d:resourcetype>${collection ? '<d:collection/>' : ''}</d:resourcetype>$props</d:prop>'
    '<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';

/// 一串音频文件，标识都是 `1`（[names] 里的每个名字）。
Map<String, String> webDavFiles(List<String> names) => {for (final name in names) name: '1'};
