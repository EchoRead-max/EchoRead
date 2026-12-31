import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_book_files.dart' as book_files;
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_network.dart';
import 'package:echoread/business/webdav/webdav_playback.dart';
import 'package:echoread/business/webdav/webdav_prefs.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, immutable, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

/// 服务器上的文件变化监控：哪本书添了新的一集、书架新来了哪几本。
///
/// 听连载的书，服务器上不时会添新的一集。这里回答「哪本书更新了」：
///   * 每个被监控的目录（在听的书、它的子文件夹、书架根目录）留一份清单，和
///     目录自己的标识（ETag，没有就 Last-Modified）；
///   * 检查时先发 `Depth: 0` 的 PROPFIND，只问目录的标识。和上次一样，这个
///     目录就不列；变了才 `Depth: 1` 列出来和上次的清单比——所以只更新变过的
///     目录，不必每次整库扫描；
///   * 比出来的新增 / 少了 / 换了内容的音频记成一条「更新」，详情页和书架
///     顶上的横幅拿去提示用户。
///
/// 服务器认条件请求（带 If-None-Match 回 304）时省得更彻底；不认也没关系，
/// Depth: 0 的正文只有几百字节（实测 CloudDrive2 经 nginx：约 0.15 秒）。
///
/// 文件原地换了内容、目录里没增没减时，目录的标识多半不变，这种要等下次
/// 有人列出这个目录（打开详情页）才会发现。

/// 目录自己的标识。
@immutable
class WebDavDirStamp {
  const WebDavDirStamp({required this.etag, required this.lastModified});

  final String etag;
  final String lastModified;

  bool get isEmpty => etag.isEmpty && lastModified.isEmpty;

  /// 比较和落盘用的样子：有 ETag 就以 ETag 为准。
  String get key => etag.isNotEmpty ? 'e$etag' : 'm$lastModified';

  factory WebDavDirStamp.fromKey(String key) => key.startsWith('e')
      ? WebDavDirStamp(etag: key.substring(1), lastModified: '')
      : WebDavDirStamp(etag: '', lastModified: key.substring(1));
}

/// 一次检查里，一个目录的变化。只数音频：换了张封面图不算「更新」。
class WebDavDirChange {
  WebDavDirChange(this.dirPath);

  final String dirPath;

  /// 新出现的音频文件。
  final List<WebDavEntry> added = [];

  /// 没了的音频文件名。
  final List<String> removed = [];

  /// 还在、但内容换了（重新上传 / 修过音）的音频文件名。
  final List<String> changed = [];

  bool get isEmpty => added.isEmpty && removed.isEmpty && changed.isEmpty;
}

/// 一本书（连同它的子文件夹）的变化。
class WebDavBookChange {
  WebDavBookChange(this.bookPath);

  final String bookPath;
  final List<WebDavDirChange> dirs = [];

  bool get hasChanges => dirs.any((dir) => !dir.isEmpty);
  List<WebDavEntry> get added => [for (final dir in dirs) ...dir.added];
  int get removed => dirs.fold(0, (sum, dir) => sum + dir.removed.length);
  int get changed => dirs.fold(0, (sum, dir) => sum + dir.changed.length);
}

/// 一条还没给用户看过的更新。
class WebDavChangeNotice {
  const WebDavChangeNotice({
    required this.bookPath,
    required this.bookName,
    this.added = const [],
    this.removed = 0,
    this.changed = 0,
    this.shelfAdded = const [],
    this.shelfRemoved = const [],
    required this.at,
  });

  /// 书路径；书架一级的变化是 `/`。
  final String bookPath;
  final String bookName;

  /// 新增的音频（相对书库根的路径）。
  final List<String> added;
  final int removed;
  final int changed;

  /// 书架上新来 / 少了的书（文件夹名）。只用于 [isShelf]。
  final List<String> shelfAdded;
  final List<String> shelfRemoved;

  /// 发现时间（毫秒时间戳）。
  final int at;

  bool get isShelf => bookPath == '/';

  Map<String, dynamic> toJson() => {
        'b': bookPath,
        'n': bookName,
        'a': added,
        'r': removed,
        'c': changed,
        'sa': shelfAdded,
        'sr': shelfRemoved,
        't': at,
      };

  factory WebDavChangeNotice.fromJson(Map<String, dynamic> json) {
    List<String> strings(Object? raw) =>
        raw is List ? [for (final item in raw) '$item'] : const <String>[];
    int count(Object? raw) => raw is num ? raw.toInt() : int.tryParse('$raw') ?? 0;
    return WebDavChangeNotice(
      bookPath: json['b']?.toString() ?? '',
      bookName: json['n']?.toString() ?? '',
      added: strings(json['a']),
      removed: count(json['r']),
      changed: count(json['c']),
      shelfAdded: strings(json['sa']),
      shelfRemoved: strings(json['sr']),
      at: count(json['t']),
    );
  }
}

/// 一次 PROPFIND 的结果。[requestPath] 是最终请求地址的规范路径，解析正文时
/// 靠它认出「目录自己」那一行。
class WebDavProbeReply {
  const WebDavProbeReply(this.status, this.body, {this.requestPath = ''});

  final int status;
  final String body;
  final String requestPath;

  static const notModified = WebDavProbeReply(304, '');
}

/// 发 PROPFIND 的口子。网络失败返回 null，不抛。
abstract class WebDavProbeClient {
  /// [depth] 0 只问目录自己的标识，1 列出目录内容。
  Future<WebDavProbeReply?> propfind(
    WebDavConfig config,
    String dirPath, {
    required int depth,
    String? ifNoneMatch,
  });
}

class WebDavHttpProbe implements WebDavProbeClient {
  const WebDavHttpProbe();

  static const String _propfindBody = '<?xml version="1.0" encoding="utf-8"?>\n'
      '<d:propfind xmlns:d="DAV:">\n'
      '  <d:prop>\n'
      '    <d:resourcetype/>\n'
      '    <d:getcontentlength/>\n'
      '    <d:getlastmodified/>\n'
      '    <d:getetag/>\n'
      '  </d:prop>\n'
      '</d:propfind>\n';

  /// Depth: 0 只有目录自己一行，大了不对劲；整份清单给到 8 MB（几百本的
  /// 书架根目录约 400 KB）。
  static const int _maxStampBytes = 64 * 1024;
  static const int _maxListingBytes = 8 * 1024 * 1024;

  @override
  Future<WebDavProbeReply?> propfind(
    WebDavConfig config,
    String dirPath, {
    required int depth,
    String? ifNoneMatch,
  }) async {
    final api = WebDavApi(config);
    final origin = config.uriFor('/');
    var uri = config.uriFor(dirPath);
    final first = await _send(uri, origin, api, depth: depth, ifNoneMatch: ifNoneMatch);
    if (first == null) return null;
    var reply = first;
    // 目录地址带斜杠时部分反向代理才匹配，不带斜杠会 404（同 WebDavApi.listDir）。
    if (reply.status == 404) {
      final slashed = config.uriFor(dirPath, trailingSlash: true);
      final retry = await _send(slashed, origin, api, depth: depth, ifNoneMatch: ifNoneMatch);
      if (retry != null && retry.status != 404) {
        uri = slashed;
        reply = retry;
      }
    }
    // PROPFIND 的重定向要自己跟（http 包只对 GET/HEAD 自动跟）。跳到别的主机
    // 不再带密码；HTTPS 绝不降到 HTTP。
    for (var hop = 0; hop < 2 && _isRedirect(reply.status); hop++) {
      final location = reply.location;
      if (location == null || location.isEmpty) break;
      final target = config.resolveLocation(location, uri);
      WebDavApi.ensureSafeRedirect(uri, target);
      uri = target;
      final next = await _send(uri, origin, api, depth: depth, ifNoneMatch: ifNoneMatch);
      if (next == null) return null;
      reply = next;
    }
    return WebDavProbeReply(reply.status, reply.body, requestPath: WebDavHref.normalize(uri.path));
  }

  Future<_RawReply?> _send(
    Uri uri,
    Uri origin,
    WebDavApi api, {
    required int depth,
    String? ifNoneMatch,
  }) async {
    final request = http.Request('PROPFIND', uri)
      ..headers.addAll(_sameOrigin(uri, origin) ? api.authHeaders : const <String, String>{})
      ..headers['Depth'] = '$depth'
      ..headers['Content-Type'] = 'application/xml; charset=utf-8'
      ..followRedirects = false;
    if (ifNoneMatch != null && ifNoneMatch.isNotEmpty) request.headers['If-None-Match'] = ifNoneMatch;
    request.bodyBytes = utf8.encode(_propfindBody);
    http.StreamedResponse? streamed;
    try {
      streamed = await WebDavApi.sharedClient.send(request).timeout(WebDavApi.timeout);
      final limit = depth == 0 ? _maxStampBytes : _maxListingBytes;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in streamed.stream.timeout(WebDavApi.timeout)) {
        builder.add(chunk);
        if (builder.length > limit) {
          WebDavApi.closeBody(streamed);
          LogUtils.loge('WEBDAV', 'PROPFIND depth=$depth $uri: body too large');
          return null;
        }
      }
      return _RawReply(
        streamed.statusCode,
        utf8.decode(builder.takeBytes(), allowMalformed: true),
        streamed.headers['location'],
      );
    } catch (e) {
      if (streamed != null) WebDavApi.closeBody(streamed);
      LogUtils.loge('WEBDAV', 'PROPFIND depth=$depth $uri failed: $e');
      return null;
    }
  }

  static bool _isRedirect(int status) => status == 301 || status == 302 || status == 307 || status == 308;

  static bool _sameOrigin(Uri a, Uri b) => a.scheme == b.scheme && a.host == b.host && a.port == b.port;
}

/// 一次 PROPFIND 响应的状态码、正文和 Location 头。
class _RawReply {
  const _RawReply(this.status, this.body, this.location);

  final int status;
  final String body;
  final String? location;
}

/// 从 207 正文里认出目录自己的标识。
///
/// 认不出（首行不是目录自己、没带 ETag 和 Last-Modified、正文不是 XML）返回 null。
/// 个别反向代理会增删路径前缀：目录自己那行的 href 和请求路径是首尾关系时
/// 也算它。根目录那行的 href 是书库根路径（[rootPath]，比如 `/dav`），不是 `/`。
WebDavDirStamp? parseWebDavDirStamp(String body, {required String requestPath, String rootPath = '/'}) {
  final List<XmlElement> responses;
  try {
    responses = XmlDocument.parse(body)
        .descendants
        .whereType<XmlElement>()
        .where((node) => node.name.local == 'response')
        .toList();
  } on Object {
    return null;
  }
  if (responses.isEmpty) return null;
  final self = responses.first;
  final selfPath = WebDavHref.normalize(requestPath);
  final rawHref = _firstText(self, 'href');
  final href = rawHref == null ? null : WebDavHref.normalize(rawHref);
  final roots = {selfPath, WebDavHref.normalize(rootPath)};
  final isSelf = href == null ||
      roots.contains(href) ||
      roots.any((root) => root != '/' && href.endsWith(root)) ||
      (selfPath != '/' && href != '/' && selfPath.endsWith(href));
  if (!isSelf) return null;
  final sources = _propSources(self);
  if (sources == null) return null;
  final stamp = WebDavDirStamp(
    etag: _propText(sources, 'getetag') ?? '',
    lastModified: _propText(sources, 'getlastmodified') ?? '',
  );
  // 没带 ETag 也没带 Last-Modified：等于没有标识。
  return stamp.isEmpty ? null : stamp;
}

/// 这个 response 里「可信」的属性节点（同 WebDavApi 里的规矩：只认状态 2xx 的
/// propstat）。全部失败返回 null。
List<XmlElement>? _propSources(XmlElement response) {
  final status = _directText(response, 'status');
  if (status != null && !_isSuccess(status)) return null;
  final propstats = response.children.whereType<XmlElement>().where((node) => node.name.local == 'propstat').toList();
  if (propstats.isEmpty) return <XmlElement>[response];
  final ok = <XmlElement>[
    for (final propstat in propstats)
      if (_isSuccess(_directText(propstat, 'status') ?? '')) propstat,
  ];
  return ok.isEmpty ? null : ok;
}

bool _isSuccess(String status) {
  final match = RegExp(r'\b(\d{3})\b').firstMatch(status);
  final code = match == null ? null : int.tryParse(match.group(1)!);
  return code != null && code >= 200 && code < 300;
}

String? _directText(XmlElement parent, String local) {
  for (final child in parent.children.whereType<XmlElement>()) {
    if (child.name.local == local) return child.innerText.trim();
  }
  return null;
}

String? _firstText(XmlElement parent, String local) {
  for (final node in parent.descendants) {
    if (node is XmlElement && node.name.local == local) return node.innerText.trim();
  }
  return null;
}

String? _propText(List<XmlElement> sources, String local) {
  for (final source in sources) {
    final text = _firstText(source, local);
    if (text != null) return text;
  }
  return null;
}

// ------------------------------------------------------------------ 清单比对

/// 文件自己的标识：ETag 优先，其次 Last-Modified，都没有只好认大小。
String webDavEntryIdent(WebDavEntry entry) {
  if (entry.etag.isNotEmpty) return 'e${entry.etag}';
  if (entry.lastModified.isNotEmpty) return 'm${entry.lastModified}';
  return 's${entry.contentLength ?? 0}';
}

/// 类别：`d` 文件夹、`a` 音频、`f` 其它文件。
String webDavEntryKind(WebDavEntry entry) =>
    entry.isCollection ? 'd' : (book_files.isAudioEntry(entry) ? 'a' : 'f');

/// 清单落盘和比较用的样子：名字 → 类别 + 标识。
Map<String, String> webDavSnapMap(List<WebDavEntry> entries) => {
      for (final entry in entries) entry.name: '${webDavEntryKind(entry)}${webDavEntryIdent(entry)}',
    };

/// 比两份清单。只把音频的新增、少了、换内容算成「更新」；第二个值是整个目录
/// 有没有不同（换了张封面也算不同，但不必告诉用户）。
(WebDavDirChange, bool) diffWebDavDir(String dirPath, Map<String, String> before, List<WebDavEntry> after) {
  final change = WebDavDirChange(dirPath);
  final names = <String>{};
  var anyDifferent = before.length != after.length;
  for (final entry in after) {
    names.add(entry.name);
    final old = before[entry.name];
    final now = '${webDavEntryKind(entry)}${webDavEntryIdent(entry)}';
    if (old == null) {
      anyDifferent = true;
      if (book_files.isAudioEntry(entry)) change.added.add(entry);
    } else if (old != now) {
      anyDifferent = true;
      if (old.startsWith('a') && now.startsWith('a')) change.changed.add(entry.name);
    }
  }
  for (final item in before.entries) {
    if (names.contains(item.key)) continue;
    anyDifferent = true;
    if (item.value.startsWith('a')) change.removed.add(item.key);
  }
  return (change, anyDifferent);
}

/// 一个目录留下的底：目录自己的标识 + 上次清单。
class _DirSnap {
  _DirSnap({
    this.stamp,
    required this.files,
    required this.at,
    this.listedAt = 0,
    this.flaky = 0,
    this.partial = false,
    this.asked = false,
  });

  WebDavDirStamp? stamp;

  /// 名字 → 类别 + 标识，见 [webDavSnapMap]。
  Map<String, String> files;

  /// 上次检查（问标识 / 列清单）的时间（毫秒时间戳）；0 = 还没检查过。
  int at;

  /// 清单是什么时候拿到的（详情页刚列完目录留下的底）。
  int listedAt;

  /// 标识连着几次「变了、清单却没变」。
  int flaky;

  /// 只知道这个目录存在、不知道里面有什么（文件所在目录的中间层）。
  bool partial;

  /// 问过目录的标识没有。
  bool asked;

  Map<String, dynamic> toJson() => {
        if (stamp != null && !stamp!.isEmpty) 's': stamp!.key,
        'f': files,
        'a': at,
        if (flaky > 0) 'x': flaky,
        if (partial) 'p': 1,
      };
}

class WebDavChangeMonitor {
  WebDavChangeMonitor();

  /// 全 App 一个。测试里换一个新实例、注入 [WebDavProbeClient] 就不用联网。
  static WebDavChangeMonitor instance = WebDavChangeMonitor();

  WebDavProbeClient probe = const WebDavHttpProbe();

  /// 后台检查时，同一个目录两次检查至少隔这么久。
  Duration recheckInterval = const Duration(minutes: 15);

  /// 后台一次最多查几本在听的书（含置顶）。
  int maxWatchedBooks = 12;

  /// 一本书最多钻几个目录（其实是个「分类」的大目录封顶）。
  int maxDirsPerBook = 60;

  /// 启动后过多久做第一次后台检查（等书架首屏扫完目录，别抢它的连接）。
  Duration firstRunDelay = const Duration(seconds: 25);

  /// 两次后台检查至少隔这么久（回到前台和定时器撞上了只跑一次）。
  Duration minRunGap = const Duration(minutes: 5);

  /// 还没给用户看过的更新（[activate] 选定的书库）。横幅听它刷新。
  final ValueNotifier<List<WebDavChangeNotice>> notices = ValueNotifier<List<WebDavChangeNotice>>(const []);

  /// 测试用：现在的毫秒时间、正在播哪本书（按书库隔离键）。
  @visibleForTesting
  static int Function()? clockForTesting;

  @visibleForTesting
  static String? Function(String scopeKey)? playingBookForTesting;

  static const String _snapPrefix = 'webdav_dirsnap_';
  static const String _noticePrefix = 'webdav_changes_';

  /// 最多记这么多个目录；超了把最久没查的让出去。
  static const int _maxDirs = 400;
  static const int _maxNotices = 20;
  static const Duration _noticeTtl = Duration(days: 14);

  /// 清单刚建好的这么一会儿内，标识还没问过的目录只问标识、不再列一遍
  /// （清单本来就是刚拿到的）。
  static const int _trustListingMs = 30 * 1000;

  /// 标识连着这么多次「变了、清单却没变」就当它不可靠。
  static const int _flakyLimit = 3;

  final Map<String, Map<String, _DirSnap>> _scopes = {};
  String? _noticesScope;
  bool _noticesLoaded = false;

  // ------------------------------------------------------------------ 对外

  /// 横幅显示这个书库的更新；换书库时重读一遍。不动网络。
  void activate(WebDavConfig config) {
    final scope = WebDavApi.scopeKeyOf(config);
    if (_noticesLoaded && _noticesScope == scope) return;
    _noticesScope = scope;
    _noticesLoaded = true;
    notices.value = List<WebDavChangeNotice>.unmodifiable(_loadNotices(scope));
  }

  /// 详情页列完目录后调用：给这本书留一份底（每个目录各一份），之后才知道
  /// 什么算「新增」。只补没有的目录，已有的不覆盖——手里的清单可能还没有
  /// 监控刚拿到的全。
  Future<void> observeBook(
    WebDavConfig config,
    String bookPath, {
    required List<WebDavEntry> top,
    required List<WebDavEntry> files,
  }) async {
    final scope = WebDavApi.scopeKeyOf(config);
    final dirs = _dirSnaps(scope);
    final book = WebDavHref.normalize(bookPath);
    final now = _now();
    var changed = false;
    if (!dirs.containsKey(book)) {
      // 还没检查过（at = 0，不受「刚查过」的限制），清单是刚拿到的。
      dirs[book] = _DirSnap(files: webDavSnapMap(top), at: 0, listedAt: now);
      changed = true;
    }
    final byDir = <String, List<WebDavEntry>>{};
    for (final file in files) {
      final dir = _parentOf(file.hrefPath);
      if (dir == book || !dir.startsWith('$book/')) continue;
      (byDir[dir] ??= <WebDavEntry>[]).add(file);
    }
    for (final item in byDir.entries) {
      // 从文件所在的目录往上到书目录，每一层都登记：新加进来一张碟时，
      // 中间层的标识会变，才知道要往里看。
      final chain = <String>[];
      var dir = item.key;
      while (dir != book && dir.startsWith('$book/')) {
        chain.add(dir);
        dir = _parentOf(dir);
      }
      for (final path in chain.reversed) {
        if (dirs.containsKey(path)) continue;
        final own = path == item.key;
        dirs[path] = _DirSnap(files: own ? webDavSnapMap(item.value) : const {}, at: 0, listedAt: now, partial: !own);
        changed = true;
      }
    }
    if (changed) _saveDirs(scope);
  }

  /// 增量检查一本书：先问每个目录的标识，没变不列，变了才列出来比。
  ///
  /// 返回 null：这本书还没有底（第一次见），或者没查成（断网）也没有别的
  /// 变化；否则返回变化（可能为空）。有变化时顺手记一条更新，详情页和
  /// 横幅用 [takeNotice] 取。[minGap] 是刚查过的目录多久内不再查。
  Future<WebDavBookChange?> checkBook(WebDavConfig config, String bookPath, {Duration? minGap}) async {
    final scope = WebDavApi.scopeKeyOf(config);
    activate(config);
    final dirs = _dirSnaps(scope);
    final book = WebDavHref.normalize(bookPath);
    final gapMs = (minGap ?? const Duration(minutes: 2)).inMilliseconds;
    final now = _now();
    final known = dirs.containsKey(book);
    final rootPath = WebDavHref.normalize(config.rootPath);
    final change = WebDavBookChange(book);
    final fresh = <String, List<WebDavEntry>>{};
    // 书目录和它下面已知的每个目录都要各自问一遍：碟目录里添了文件，书目录
    // 自己的标识是不变的，只看书目录会漏。
    // 子目录按「上次检查时间」从旧到新排队：超过 maxDirsPerBook 的大书，
    // 每轮都从同一位置截断会永远漏掉尾部的目录，轮转保证最终全覆盖。
    final subdirs = <String>[
      for (final path in dirs.keys)
        if (path.startsWith('$book/')) path,
    ]..sort((a, b) => (dirs[a]?.at ?? 0).compareTo(dirs[b]?.at ?? 0));
    final queue = <String>[book, ...subdirs];
    final visited = <String>{};
    var failed = false;

    while (queue.isNotEmpty && visited.length < maxDirsPerBook) {
      final dir = queue.removeAt(0);
      if (!visited.add(dir)) continue;
      final snap = dirs[dir];
      // 刚查过：跳过。
      if (snap != null && now - snap.at < gapMs) continue;
      // 清单刚建好、标识还没问过：只问标识，不用再列一遍。
      final freshBaseline = snap != null && !snap.asked && now - snap.listedAt < _trustListingMs;
      // 注意：不在这里更新 snap.at。检查成功才更新（见下面各成功分支），
      // 否则断网/失败一次也会被按「刚查过」挡到下一轮。

      var stampMoved = false;
      WebDavDirStamp? probed;
      if (snap != null && (snap.stamp?.isEmpty == false || freshBaseline) && snap.flaky < _flakyLimit) {
        final reply = await probe.propfind(config, dir, depth: 0, ifNoneMatch: snap.stamp?.etag);
        if (reply == null) {
          failed = true;
          continue;
        }
        if (reply.status == 404) {
          // 目录没了（或者网关闪断）：把底去掉，下次见到重新建。
          _forgetDir(dirs, dir);
          continue;
        }
        final current = reply.status == 304
            ? snap.stamp
            : parseWebDavDirStamp(reply.body, requestPath: _requestPathOf(reply, dir), rootPath: rootPath);
        snap.asked = true;
        if (current != null && current.key == snap.stamp?.key) {
          // 目录没变。
          snap.flaky = 0;
          snap.at = now;
          continue;
        }
        if (snap.stamp == null && freshBaseline) {
          snap.stamp = current;
          snap.at = now;
          continue;
        }
        probed = current;
        stampMoved = current != null && snap.stamp != null;
      }

      final reply = await probe.propfind(config, dir, depth: 1);
      if (reply == null) {
        failed = true;
        continue;
      }
      if (reply.status == 404) {
        _forgetDir(dirs, dir);
        continue;
      }
      final List<WebDavEntry> entries;
      try {
        entries = WebDavApi.parseMultiStatus(
          reply.body,
          requestPath: _requestPathOf(reply, dir),
          rootPath: rootPath,
        );
      } on Object {
        failed = true;
        continue;
      }
      fresh[dir] = entries;
      final stamp = parseWebDavDirStamp(reply.body, requestPath: _requestPathOf(reply, dir)) ?? probed;
      final knownDir = snap != null && !snap.partial;
      if (knownDir) {
        final (dirChange, anyDifferent) = diffWebDavDir(dir, snap.files, entries);
        if (!dirChange.isEmpty) change.dirs.add(dirChange);
        // 标识变了、清单却一模一样：这种标识不可靠（有的服务器每次给的不一样）。
        // 连着几次都这样，就不再拿它当「有没有变」的依据，老老实实列清单比。
        // 没问标识（已经在不可信名单里、或者服务器不给）时不动这个计数。
        if (probed != null) snap.flaky = stampMoved && !anyDifferent ? snap.flaky + 1 : 0;
      }
      final next = snap ?? _DirSnap(files: const {}, at: now);
      next
        ..stamp = stamp
        ..files = webDavSnapMap(entries)
        ..partial = false
        ..asked = true
        ..at = now;
      dirs[dir] = next;
      for (final entry in entries) {
        if (!entry.isCollection) continue;
        final sub = entry.hrefPath;
        if (!sub.startsWith('$book/')) continue;
        if (dirs[sub] == null) {
          // 新出现的文件夹：整本书有底时，里面的文件都算新增；没底时只记不报。
          dirs[sub] = _DirSnap(files: const {}, at: 0, partial: !known);
        }
        queue.add(sub);
      }
    }

    // 变过的目录把新清单放进目录缓存：详情页接着重列一次就是新的。
    if (fresh.isNotEmpty) {
      final api = WebDavApi(config);
      for (final item in fresh.entries) {
        WebDavDirCache.put(api, item.key, item.value);
      }
    }
    _saveDirs(scope);
    if (!known) return WebDavBookChange(book);
    if (failed && !change.hasChanges) return null;
    if (change.hasChanges) await _pushNotice(scope, _noticeOf(change));
    return change;
  }

  /// 后台检查：在听的书（没听完的，最近听过的在前）加上正在播的那本。
  /// 返回这次发现的更新。开关关着、离线时不查。
  Future<List<WebDavChangeNotice>> checkWatched(WebDavConfig config) async {
    if (!WebDavPrefs.changeMonitor || WebDavNetwork.isOffline) return const [];
    final scope = WebDavApi.scopeKeyOf(config);
    activate(config);
    final watched = <String>{};
    final playing = (playingBookForTesting?.call(scope)) ?? _playingBook(scope);
    if (playing != null && playing != '/') watched.add(WebDavHref.normalize(playing));
    // 置顶的书也算「在听」：连载更新最常发生在常听的书上。
    for (final book in WebDavStore.loadFavorites()) {
      if (watched.length >= maxWatchedBooks) break;
      if (book == '/') continue;
      watched.add(WebDavHref.normalize(book));
    }
    final progress = WebDavStore.loadAllProgress(scopeKey: scope)..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    for (final item in progress) {
      if (watched.length >= maxWatchedBooks) break;
      if (item.isFinished || item.bookPath == '/') continue;
      watched.add(WebDavHref.normalize(item.bookPath));
    }
    final changed = <String>{};
    for (final book in watched) {
      final change = await checkBook(config, book, minGap: recheckInterval);
      if (change == null || !change.hasChanges) continue;
      changed.add(book);
    }
    if (changed.isEmpty) return <WebDavChangeNotice>[];
    // 只看不取：更新要留给横幅（takeNotice）。每本书的 checkBook 都已把自己发现的
    // 更新写进通知表，循环结束后读一次就够，不必每本书都把整份 JSON 重新解析一遍。
    // 输出顺序仍跟着检查顺序（正在播的在前）：Set 保留插入顺序，通知表本身是新旧排。
    final notices = _loadNotices(scope);
    return [
      for (final book in changed)
        for (final notice in notices)
          if (notice.bookPath == book) notice,
    ];
  }

  /// 书架一级：根目录里新来了 / 少了哪些书。先问根目录的标识，变了才把
  /// （几百本的）整份清单拉下来比；计流量的网络不拉这一步。
  Future<WebDavChangeNotice?> checkShelf(WebDavConfig config, {Duration? minGap}) async {
    if (!WebDavPrefs.changeMonitor || WebDavNetwork.isOffline) return null;
    final scope = WebDavApi.scopeKeyOf(config);
    activate(config);
    final dirs = _dirSnaps(scope);
    final snap = dirs['/'];
    final now = _now();
    if (snap != null && now - snap.at < (minGap ?? const Duration(minutes: 30)).inMilliseconds) return null;
    final freshBaseline = snap != null && !snap.asked && now - snap.at < _trustListingMs;
    // 只有真正完成一次检查（304 / 标识没变 / 目录比完）才推进 snap.at。
    // 失败、蜂窝只问标识、响应异常都不算成功：否则失败会被当成「刚查过」，
    // 切回 Wi-Fi 后还要再等一个 minGap 才会重查。

    var stampMoved = false;
    WebDavDirStamp? probed;
    if (snap != null && (snap.stamp?.isEmpty == false || freshBaseline) && snap.flaky < _flakyLimit) {
      final reply = await probe.propfind(config, '/', depth: 0, ifNoneMatch: snap.stamp?.etag);
      if (reply == null) {
        return null;
      }
      final current = reply.status == 304
          ? snap.stamp
          : parseWebDavDirStamp(reply.body, requestPath: _requestPathOf(reply, '/'), rootPath: WebDavHref.normalize(config.rootPath));
      snap.asked = true;
      if (current != null && current.key == snap.stamp?.key) {
        snap.flaky = 0;
        snap.at = now;
        _saveDirs(scope);
        return null;
      }
      if (snap.stamp == null && freshBaseline) {
        snap.stamp = current;
        snap.at = now;
        _saveDirs(scope);
        return null;
      }
      probed = current;
      stampMoved = current != null && snap.stamp != null;
    }
    if (WebDavNetwork.isCellular) {
      // 只问标识、不拉整份清单：这次不算查完，at 保持旧值，换 Wi-Fi 立即重查。
      _saveDirs(scope);
      return null;
    }

    final reply = await probe.propfind(config, '/', depth: 1);
    if (reply == null || reply.status == 404) {
      return null;
    }
    final List<WebDavEntry> entries;
    try {
      entries = WebDavApi.parseMultiStatus(
        reply.body,
        requestPath: _requestPathOf(reply, '/'),
        rootPath: WebDavHref.normalize(config.rootPath),
      );
    } on Object {
      _saveDirs(scope);
      return null;
    }
    final books = [for (final entry in entries) if (entry.isCollection) entry];
    final files = webDavSnapMap(books);
    final added = snap == null
        ? const <String>[]
        : [for (final book in books) if (!snap.files.containsKey(book.name)) book.name];
    final removed = snap == null
        ? const <String>[]
        : [for (final name in snap.files.keys) if (!files.containsKey(name)) name];
    final next = snap ?? _DirSnap(files: const {}, at: now);
    // 标识变了、书却没多没少：这种标识不可靠（同 checkBook）。
    if (probed != null) next.flaky = stampMoved && added.isEmpty && removed.isEmpty ? next.flaky + 1 : 0;
    next
      ..stamp = parseWebDavDirStamp(
        reply.body,
        requestPath: _requestPathOf(reply, '/'),
        rootPath: WebDavHref.normalize(config.rootPath),
      ) ?? probed
      ..files = files
      ..partial = false
      ..asked = true
      ..at = now;
    dirs['/'] = next;
    _saveDirs(scope);
    if (added.isEmpty && removed.isEmpty) return null;
    final notice = WebDavChangeNotice(
      bookPath: '/',
      bookName: '',
      shelfAdded: added,
      shelfRemoved: removed,
      at: now,
    );
    await _pushNotice(scope, notice);
    return notice;
  }

  /// 取出这本书还没看过的更新（取走即算看过）。
  Future<WebDavChangeNotice?> takeNotice(WebDavConfig config, String bookPath) async {
    final scope = WebDavApi.scopeKeyOf(config);
    activate(config);
    return _takeNotice(scope, WebDavHref.normalize(bookPath));
  }

  /// 横幅上的「知道了」。
  Future<void> dismissNotice(WebDavConfig config, String bookPath) async {
    await takeNotice(config, bookPath);
  }

  /// 测试用：清空内存里的状态，横幅回到空的。
  @visibleForTesting
  void resetForTesting() {
    _scopes.clear();
    _noticesScope = null;
    _noticesLoaded = false;
    notices.value = const [];
  }

  // ------------------------------------------------------------------ 内部

  static int _now() => clockForTesting?.call() ?? DateTime.now().millisecondsSinceEpoch;

  /// 上级目录；一级目录的上级是 `/`。
  static String _parentOf(String hrefPath) {
    final cut = hrefPath.lastIndexOf('/');
    return cut <= 0 ? '/' : hrefPath.substring(0, cut);
  }

  static String _requestPathOf(WebDavProbeReply reply, String dirPath) =>
      reply.requestPath.isEmpty ? WebDavHref.normalize(dirPath) : reply.requestPath;

  /// 正在播的那本书（不在这个书库就当没有）。
  static String? _playingBook(String scope) {
    try {
      final now = WebDavPlayback.nowPlaying();
      if (now == null || now.bookPath.isEmpty || now.bookPath == '/') return null;
      return now.scopeKey == scope ? now.bookPath : null;
    } catch (_) {
      return null;
    }
  }

  Map<String, _DirSnap> _dirSnaps(String scope) => _scopes[scope] ??= _loadDirs(scope);

  Map<String, _DirSnap> _loadDirs(String scope) {
    final dirs = <String, _DirSnap>{};
    final raw = SPUtils.prefs?.getString('$_snapPrefix$scope');
    if (raw == null || raw.isEmpty) return dirs;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return dirs;
      for (final item in decoded.entries) {
        final value = item.value;
        if (value is! Map) continue;
        final stampKey = value['s'];
        final files = value['f'];
        dirs['${item.key}'] = _DirSnap(
          stamp: stampKey is String && stampKey.isNotEmpty ? WebDavDirStamp.fromKey(stampKey) : null,
          files: files is Map ? {for (final file in files.entries) '${file.key}': '${file.value}'} : const {},
          at: (value['a'] as num?)?.toInt() ?? 0,
          flaky: (value['x'] as num?)?.toInt() ?? 0,
          partial: value['p'] == 1,
          asked: true,
        );
      }
    } catch (_) {
      // 落盘的底坏了就当没有，重新建。
    }
    return dirs;
  }

  void _saveDirs(String scope) {
    final dirs = _scopes[scope];
    if (dirs == null) return;
    if (dirs.length > _maxDirs) {
      final oldest = dirs.entries.toList()..sort((a, b) => a.value.at.compareTo(b.value.at));
      for (final item in oldest.take(dirs.length - _maxDirs)) {
        dirs.remove(item.key);
      }
    }
    try {
      SPUtils.prefs?.setString('$_snapPrefix$scope', jsonEncode(dirs));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'save dir snapshots failed: $e');
    }
  }

  /// 目录没了：它自己的底和它下面所有目录的底一起去掉。
  static void _forgetDir(Map<String, _DirSnap> dirs, String dir) {
    dirs.remove(dir);
    final prefix = '$dir/';
    dirs.removeWhere((path, _) => path.startsWith(prefix));
  }

  WebDavChangeNotice _noticeOf(WebDavBookChange change) => WebDavChangeNotice(
        bookPath: change.bookPath,
        bookName: WebDavHref.nameOf(change.bookPath),
        added: [for (final entry in change.added) entry.hrefPath],
        removed: change.removed,
        changed: change.changed,
        at: _now(),
      );

  List<WebDavChangeNotice> _loadNotices(String scope) {
    final now = _now();
    final raw = SPUtils.prefs?.getString('$_noticePrefix$scope');
    final list = <WebDavChangeNotice>[];
    if (raw == null || raw.isEmpty) return list;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return list;
      for (final item in decoded) {
        if (item is! Map) continue;
        final notice = WebDavChangeNotice.fromJson(Map<String, dynamic>.from(item));
        // 放了太久的不必再提。
        if (now - notice.at < _noticeTtl.inMilliseconds) list.add(notice);
      }
    } catch (_) {
      // 坏了就当没有。
    }
    return list;
  }

  /// 通知表读改写串行链：后台 watcher 扫描和详情页的即时 checkBook 并发跑，
  /// 不串行的话，后落盘的那份会把先写者刚插的/刚取走的通知整份盖回旧快照——
  /// 更新通知被静默丢掉（此后 diff 底已更新，永远不会再推），或把用户已关掉的
  /// 通知「复活」。
  Future<void> _noticeWrites = Future<void>.value();

  Future<T> _withNotices<T>(Future<T> Function() task) {
    final prev = _noticeWrites;
    final completer = Completer<void>();
    _noticeWrites = completer.future;
    return prev.catchError((_) {}).then((_) async {
      try {
        return await task();
      } finally {
        if (!completer.isCompleted) completer.complete();
      }
    });
  }

  Future<void> _pushNotice(String scope, WebDavChangeNotice notice) {
    return _withNotices(() async {
      final list = _loadNotices(scope)..removeWhere((item) => item.bookPath == notice.bookPath);
      list.insert(0, notice);
      if (list.length > _maxNotices) list.removeRange(_maxNotices, list.length);
      await _saveNotices(scope, list);
    });
  }

  Future<void> _saveNotices(String scope, List<WebDavChangeNotice> list) async {
    if (_noticesScope == scope) notices.value = List<WebDavChangeNotice>.unmodifiable(list);
    try {
      await SPUtils.prefs?.setString('$_noticePrefix$scope', jsonEncode(list));
    } catch (e) {
      LogUtils.loge('WEBDAV', 'save change notices failed: $e');
    }
  }

  Future<WebDavChangeNotice?> _takeNotice(String scope, String book) {
    return _withNotices(() async {
      final list = _loadNotices(scope);
      for (final notice in list) {
        if (notice.bookPath != book) continue;
        list.remove(notice);
        await _saveNotices(scope, list);
        return notice;
      }
      return null;
    });
  }
}
