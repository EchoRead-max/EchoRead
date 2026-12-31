import 'dart:async';
import 'dart:math' as math;

import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:echoread/business/webdav/webdav_sort.dart';

/// 判断目录条目是不是音频、能不能播，以及一本书的播放列表怎么排。
///
/// 这里的排序/展开规则是纯函数，不依赖 Flutter，有单元测试盯着；播放、缓存、
/// 离线重建都必须走这里，不然在线和离线的顺序会对不上。

/// 列表里会显示的音频后缀。
const Set<String> audioExtensions = {
  'mp3', 'm4a', 'm4b', 'aac', 'flac', 'wav', 'aif', 'aiff', 'caf', 'm4r',
  'ogg', 'oga', 'opus', 'wma', 'ape',
};

/// iOS 的 AVPlayer 解不了的封装格式，列表里直接跳过，免得播到一半卡住。
/// AIFF / CAF / M4R 是 AVFoundation 原生支持的，保留。
const Set<String> audioUnsupportedOnIos = {'ogg', 'oga', 'opus', 'wma', 'ape'};

/// Android 的 ExoPlayer 解不了的封装格式。
/// Ogg / Opus / FLAC 由 ExoPlayer 原生支持；APE / WMA / AIFF / CAF 不支持。
const Set<String> audioUnsupportedOnAndroid = {'wma', 'ape', 'aif', 'aiff', 'caf'};

String extensionOf(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0 || dot == fileName.length - 1) return '';
  return fileName.substring(dot + 1).toLowerCase();
}

/// 按扩展名给音频 MIME——WebDAV 与百度网盘两条流播链路共用的单一真相源。
/// 交给 just_audio 本地代理的 Content-Type；未知格式给 octet-stream，让原生
/// 播放器按内容嗅探，不假装成 mp3（此前两处各写一份，.aac / .wav / 默认
/// fallback 三处不一致）。
String audioMimeType(String fileName) {
  return switch (extensionOf(fileName)) {
    'mp3' => 'audio/mpeg',
    'm4a' || 'm4b' || 'm4r' => 'audio/mp4',
    'aac' => 'audio/aac',
    'flac' => 'audio/flac',
    'wav' => 'audio/wav',
    'ogg' || 'oga' => 'audio/ogg',
    'opus' => 'audio/opus',
    'aif' || 'aiff' => 'audio/aiff',
    'caf' => 'audio/x-caf',
    _ => 'application/octet-stream',
  };
}

bool isAudioEntry(WebDavEntry entry) {
  return !entry.isCollection && audioExtensions.contains(extensionOf(entry.name));
}

/// 能不能放进播放列表。[ios] 传运行平台是否 iOS。
bool isPlayableEntry(WebDavEntry entry, {required bool ios}) =>
    isPlayablePath(entry.name, ios: ios);

/// 与 [isPlayableEntry] 同口径，但以路径/文件名字符串为单位——百度网盘等
/// 不经过 WebDavEntry 的入口复用它，白名单与平台解码限制只在这一处维护。
bool isPlayablePath(String path, {required bool ios}) {
  final ext = extensionOf(path);
  if (!audioExtensions.contains(ext)) return false;
  return !(ios ? audioUnsupportedOnIos.contains(ext) : audioUnsupportedOnAndroid.contains(ext));
}

/// 文件名去掉扩展名，用作集名。
String displayName(String fileName) {
  final dot = fileName.lastIndexOf('.');
  return dot > 0 ? fileName.substring(0, dot) : fileName;
}

/// 展示用标题清理：去扩展名/推广尾巴，合并中文之间的规避连字符，
/// 竖线统一成间隔点。只影响展示，不改真实文件名。
String cleanAudioTitle(String raw) {
  var s = raw.trim();
  final dot = s.lastIndexOf('.');
  if (dot > 0 && dot >= s.length - 6) s = s.substring(0, dot);
  // 长分隔线之后基本都是资源站/公众号广告：整段丢掉。
  s = s.replaceAll(RegExp(r'[-—_=]{4,}.*$'), '');
  for (final marker in const ['更多免费', '公众号', '唯心阁']) {
    final i = s.indexOf(marker);
    if (i > 0) s = s.substring(0, i);
  }
  // 中文字符之间用于规避的单个连字符。
  s = s.replaceAllMapped(RegExp(r'([\u4e00-\u9fff])-(?=[\u4e00-\u9fff])'), (m) => m.group(1)!);
  // 竖线分隔统一成间隔点，压缩空白和首尾分隔符。
  s = s.replaceAll(RegExp(r'[|｜]'), ' · ').replaceAll(RegExp(r'\s+'), ' ').trim();
  s = s.replaceAll(RegExp(r'^[·\-\s]+|[·\-\s]+$'), '').trim();
  return s.isEmpty ? raw : s;
}

/// 目录里能播的音频，保持传入的顺序。
List<WebDavEntry> audioFilesOf(List<WebDavEntry> entries, {required bool ios}) {
  return [for (final entry in entries) if (isPlayableEntry(entry, ios: ios)) entry];
}

/// 按文件名排序（稳定；名字完全一样时按路径，保证每次结果都一样）。
List<WebDavEntry> sortByName(Iterable<WebDavEntry> entries) {
  final list = entries.toList();
  list.sort((a, b) {
    final byName = compareNames(a.name, b.name);
    return byName != 0 ? byName : a.hrefPath.compareTo(b.hrefPath);
  });
  return list;
}

/// 目录条目的顺序：文件夹在前，同类的按名字。
int compareEntries(WebDavEntry a, WebDavEntry b) {
  if (a.isCollection != b.isCollection) return a.isCollection ? -1 : 1;
  final byName = compareNames(a.name, b.name);
  return byName != 0 ? byName : a.hrefPath.compareTo(b.hrefPath);
}

typedef WebDavLister = Future<List<WebDavEntry>> Function(String path);

/// 播放列表里的一段：书目录里直接放的文件算一组（[title] 为空串），每个第一层
/// 子文件夹算一组。
class WebDavBookGroup {
  const WebDavBookGroup({required this.title, required this.startIndex, required this.count});

  final String title;
  final int startIndex;
  final int count;
}

/// 一本书的完整播放列表。
class WebDavBookPlaylist {
  const WebDavBookPlaylist({
    required this.files,
    required this.groups,
    this.failedFolders = 0,
    this.truncated = false,
    this.unsafeNames = false,
  });

  /// 全书能播的文件，按播放顺序。
  final List<WebDavEntry> files;
  final List<WebDavBookGroup> groups;

  /// 没列出来的子文件夹个数（多半是断网或超时）。
  final int failedFolders;

  /// 子文件夹太多，超过上限没有继续展开。
  final bool truncated;

  /// 文件名只在大小写上不同（`A.mp3` / `a.mp3`）。iOS 默认文件系统大小写
  /// 不敏感，落盘会互相覆盖；这种书不能当完整缓存，也不应自动缓存。
  final bool unsafeNames;

  bool get isEmpty => files.isEmpty;

  /// 清单是否可信地完整：没截断、没列失败、文件路径没有重复、没有大小写冲突。
  bool get complete {
    if (truncated || failedFolders > 0 || unsafeNames) return false;
    if (files.any((file) => file.hrefPath.isEmpty)) return false;
    final paths = <String>{};
    for (final file in files) {
      if (!paths.add(file.hrefPath)) return false;
    }
    return true;
  }

  /// 书目录里没有直接的音频、是从子文件夹展开出来的。
  bool get isMultiFolder => groups.any((group) => group.title.isNotEmpty);
}

/// 部分清单升级为完整清单的决策。
enum PartialUpgrade {
  /// 新清单不能安全升级（缺集、路径对不上、有重复）。
  none,

  /// 新旧清单是同一组文件：可以只把 partial 标记清掉。
  markComplete,

  /// 新清单是旧清单的超集：需要用新清单重新载入播放器。
  reload,
}

/// 比较当前部分清单和服务器返回的完整清单，决定怎么升级。
///
/// 必须比较实际相对路径，不能只比 `files.length`：同样长度但换了集数的列表
/// 不能当成完整书，否则「听完」判定和自动缓存都会失真。
PartialUpgrade decidePartialUpgrade({
  required List<WebDavEntry> current,
  required List<WebDavEntry> next,
  required String bookPath,
  String? playingPath,
}) {
  if (current.isEmpty || next.isEmpty) return PartialUpgrade.none;
  final currentPaths = <String>{};
  for (final file in current) {
    if (!currentPaths.add(file.relPathUnder(bookPath))) return PartialUpgrade.none;
  }
  final nextPaths = <String>{};
  for (final file in next) {
    if (!nextPaths.add(file.relPathUnder(bookPath))) return PartialUpgrade.none;
  }
  if (!nextPaths.containsAll(currentPaths)) {
    // 服务器删掉/改名了旧集：不能因为旧清单多出文件就永远停在 partial。
    // 只要当前正在播的那一集还在新清单里，就换成新队列（丢掉已不存在的旧集）。
    if (playingPath == null || playingPath.isEmpty || !nextPaths.contains(playingPath)) {
      return PartialUpgrade.none;
    }
    return PartialUpgrade.reload;
  }
  return nextPaths.length == currentPaths.length ? PartialUpgrade.markComplete : PartialUpgrade.reload;
}

/// 生成一本书的播放列表。
///
/// 书目录里直接放的音频排在最前（按名字），然后按文件夹名字的顺序逐个展开
/// 子文件夹，每个文件夹里先排直接放的音频、再进下一层文件夹，深度优先，全部
/// 连成一张列表。根目录既有音频又有子文件夹（例如 `第001回.mp3` + `CD2/`）时
/// 两边都要收，不能因为有根目录音频就把子文件夹整个丢掉——离线重建
/// （[orderRelPaths]）就是这么排的，在线也要一致。
///
/// [list] 负责列目录（调用方可以接缓存）；[maxFolders]/[maxDepth] 给展开规模封顶，
/// 防止把一个其实是「分类」的大目录整个铺开。
Future<WebDavBookPlaylist> buildWebDavPlaylist({
  required WebDavLister list,
  required String bookPath,
  required List<WebDavEntry> topEntries,
  required bool ios,
  int maxDepth = 4,
  int maxFolders = 200,
  // 换书瞬间旧书还在给播放器供流，4 路并发 PROPFIND 会把 CD2 这类网盘代理
  // 压到超时（一个目录超时整本书就列不出来）。2 路慢一点但稳得多，时间预算
  // 由 WebDavPlayback.listBookTimeout(60s) 兜底。
  int concurrency = 2,
}) async {
  // 自己排一遍，不依赖列目录那头返回的先后。
  final direct = sortByName(audioFilesOf(topEntries, ios: ios));
  final folders = sortByName(topEntries.where((entry) => entry.isCollection));
  final files = <WebDavEntry>[...direct];
  final groups = <WebDavBookGroup>[
    if (direct.isNotEmpty) WebDavBookGroup(title: '', startIndex: 0, count: direct.length),
  ];
  if (folders.isEmpty) {
    return WebDavBookPlaylist(
      files: files,
      // 一本空书也保留一个空组：界面按组渲染，别让调用方处理 null。
      groups: groups.isEmpty ? [const WebDavBookGroup(title: '', startIndex: 0, count: 0)] : groups,
      unsafeNames: ios && _hasCaseInsensitiveDuplicate(files),
    );
  }

  final walker = _Walker(list, ios, maxDepth, maxFolders, concurrency);
  final results = await walker.runAll(folders, (folder) => walker.walk(folder, 1));
  for (final result in results) {
    if (result.files.isEmpty) continue;
    groups.add(WebDavBookGroup(title: result.title, startIndex: files.length, count: result.files.length));
    files.addAll(result.files);
  }
  return WebDavBookPlaylist(
    files: files,
    // 和上面「空书也留一个空组」同一个契约：有子文件夹但全列失败/被截断时 groups
    // 也是空的，按组渲染的调用方不该拿到两种形态。
    groups: groups.isEmpty ? const [WebDavBookGroup(title: '', startIndex: 0, count: 0)] : groups,
    failedFolders: walker.failed,
    truncated: walker.truncated,
    unsafeNames: ios && _hasCaseInsensitiveDuplicate(files),
  );
}

/// iOS 默认 APFS 大小写不敏感：只在大小写上不同的路径会落到同一个本地文件。
bool _hasCaseInsensitiveDuplicate(List<WebDavEntry> files) {
  final seen = <String>{};
  for (final file in files) {
    if (!seen.add(file.hrefPath.toLowerCase())) return true;
  }
  return false;
}

/// 离线时把本地已有文件的相对路径排回播放顺序。
///
/// 规则和 [buildWebDavPlaylist] 完全一样：每个目录里先排直接放的文件（按名字），
/// 再按名字顺序进子文件夹。这样断网时从缓存重建出来的列表和在线时逐项一致。
List<String> orderRelPaths(Iterable<String> relPaths) {
  final root = _PathNode('', false);
  for (final relPath in relPaths) {
    final segments = relPath.split('/').where((segment) => segment.isNotEmpty).toList();
    if (segments.isEmpty) continue;
    var node = root;
    for (var i = 0; i < segments.length; i++) {
      final isFile = i == segments.length - 1;
      final child = node.children.putIfAbsent(segments[i], () => _PathNode(segments[i], isFile));
      if (isFile) child.isFile = true;
      node = child;
    }
  }
  final ordered = <String>[];
  void visit(_PathNode dir, String prefix) {
    final files = dir.children.values.where((node) => node.isFile).toList()
      ..sort((a, b) => compareNames(a.name, b.name));
    for (final file in files) {
      ordered.add('$prefix${file.name}');
    }
    final dirs = dir.children.values.where((node) => node.isDirectory).toList()
      ..sort((a, b) => compareNames(a.name, b.name));
    for (final sub in dirs) {
      visit(sub, '$prefix${sub.name}/');
    }
  }

  visit(root, '');
  return ordered;
}

class _PathNode {
  _PathNode(this.name, this.isFile);

  final String name;
  bool isFile;
  final Map<String, _PathNode> children = {};

  bool get isDirectory => children.isNotEmpty;
}

class _FolderResult {
  const _FolderResult(this.title, this.files);

  final String title;
  final List<WebDavEntry> files;
}

class _Walker {
  _Walker(this._list, this._ios, this._maxDepth, this._maxFolders, this._concurrency);

  final WebDavLister _list;
  final bool _ios;
  final int _maxDepth;
  final int _maxFolders;
  final int _concurrency;

  int _listed = 0;
  int _running = 0;
  final List<void Function()> _waiting = [];
  int failed = 0;
  bool truncated = false;

  /// 展开一个文件夹：自己的音频在前，下一层文件夹的结果按顺序接在后面。
  Future<_FolderResult> walk(WebDavEntry folder, int depth) async {
    if (_listed >= _maxFolders) {
      truncated = true;
      return _FolderResult(folder.name, const []);
    }
    _listed++;
    List<WebDavEntry> entries;
    try {
      // 只有网络请求占并发名额，等子文件夹的时候不占，否则会互相等死。
      entries = await _schedule(() => _list(folder.hrefPath));
    } catch (e) {
      failed++;
      return _FolderResult(folder.name, const []);
    }
    final own = sortByName(audioFilesOf(entries, ios: _ios));
    var nested = const <WebDavEntry>[];
    final subs = sortByName(entries.where((entry) => entry.isCollection)).toList();
    if (depth < _maxDepth) {
      final results = await runAll(subs, (sub) => walk(sub, depth + 1));
      nested = [for (final result in results) ...result.files];
    } else if (subs.isNotEmpty) {
      // 到底了但下面还有文件夹：那些章节没载入。不标记的话，不完整的列表会被
      // 当成整本书拿去缓存和续播。
      truncated = true;
    }
    return _FolderResult(folder.name, [...own, ...nested]);
  }

  /// 并发跑一批任务，结果按传入顺序返回（不是完成顺序）。
  Future<List<_FolderResult>> runAll(
    List<WebDavEntry> folders,
    Future<_FolderResult> Function(WebDavEntry folder) task,
  ) async {
    if (folders.isEmpty) return const [];
    final results = List<_FolderResult?>.filled(folders.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= folders.length) break;
        results[index] = await task(folders[index]);
      }
    }

    final workers = math.min(_concurrency, folders.length);
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    return [for (final result in results) result!];
  }

  /// 全局并发上限：无论嵌套多深，同时在途的列目录请求不超过 [_concurrency]。
  Future<List<WebDavEntry>> _schedule(Future<List<WebDavEntry>> Function() job) {
    final completer = Completer<List<WebDavEntry>>();
    void start() {
      _running++;
      job().then(
        (entries) {
          if (!completer.isCompleted) completer.complete(entries);
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) completer.completeError(error, stack);
        },
      ).whenComplete(() {
        _running--;
        _drain();
      });
    }

    if (_running < _concurrency) {
      start();
    } else {
      _waiting.add(start);
    }
    return completer.future;
  }

  void _drain() {
    while (_running < _concurrency && _waiting.isNotEmpty) {
      _waiting.removeAt(0)();
    }
  }
}
