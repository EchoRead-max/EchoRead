import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_store.dart';

/// 一条书签：某本书某一集的某个位置（±15 秒跳不回去的“这里有个坑”就靠它）。
class WebDavBookmark {
  const WebDavBookmark({
    required this.bookPath,
    required this.filePath,
    required this.fileIndex,
    required this.positionSeconds,
    required this.label,
    required this.episodeTitle,
    required this.createdAt,
  });

  final String bookPath;
  final String filePath;

  /// 当时所在集的下标。书源没变过就直接用它跳；跳之前仍会按 filePath 校验。
  final int fileIndex;
  final double positionSeconds;

  /// 自动生成：第几集 + 位置。
  final String label;

  /// 当时的集名。
  final String episodeTitle;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
        'bookPath': bookPath,
        'filePath': filePath,
        'fileIndex': fileIndex,
        'positionSeconds': positionSeconds,
        'label': label,
        'episodeTitle': episodeTitle,
        'createdAt': createdAt.millisecondsSinceEpoch,
      };

  static WebDavBookmark? fromJson(Object? json) {
    if (json is! Map) return null;
    final bookPath = json['bookPath'];
    if (bookPath is! String || bookPath.isEmpty) return null;
    return WebDavBookmark(
      bookPath: bookPath,
      filePath: (json['filePath'] ?? '').toString(),
      fileIndex: json['fileIndex'] is num ? (json['fileIndex'] as num).toInt() : 0,
      positionSeconds: json['positionSeconds'] is num ? (json['positionSeconds'] as num).toDouble() : 0,
      label: (json['label'] ?? '').toString(),
      episodeTitle: (json['episodeTitle'] ?? '').toString(),
      createdAt: DateTime.fromMillisecondsSinceEpoch(json['createdAt'] is num ? (json['createdAt'] as num).toInt() : 0),
    );
  }
}

/// 书签的存与取：每本书一个键，新的在前，上限 50 条（再多这书也就听出套路了）。
class WebDavBookmarks {
  WebDavBookmarks._();

  static const int maxPerBook = 50;

  /// 每本书一个键，带书库隔离：两台服务器同路径的书签不会互相串。
  static String _key(String bookPath) => 'webdav_bookmarks_${WebDavApi.djb2Hex(bookPath)}';

  static List<WebDavBookmark> load(String bookPath, {String? scopeKey}) {
    // 播上一台服务器的书时（切了服务器但还在放 A 的书），currentScopeKey 已经
    // 是 B；书签必须显式落到 A，不能读/写串库。
    final json = scopeKey == null || scopeKey == WebDavStore.currentScopeKey
        ? WebDavStore.readScopedRecord(_key(bookPath))
        : WebDavStore.readScopedRecordAt(_key(bookPath), scopeKey);
    if (json == null || json.isEmpty) return <WebDavBookmark>[];
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List) return <WebDavBookmark>[];
      return decoded
          .map(WebDavBookmark.fromJson)
          .whereType<WebDavBookmark>()
          .toList();
    } catch (_) {
      return <WebDavBookmark>[];
    }
  }

  static Future<void>? _lastWrite;

  static bool _isCurrentScope(String? scopeKey) =>
      scopeKey == null || scopeKey == WebDavStore.currentScopeKey;

  static void _write(String baseKey, String json, String? scopeKey) {
    final prefs = SPUtils.prefs;
    if (prefs == null) return;
    final key = WebDavStore.scopedRecordKey(baseKey);
    try {
      final Future<bool> future = _isCurrentScope(scopeKey)
          ? prefs.setString(key, json)
          : prefs.setString('${baseKey}_$scopeKey', json);
      _lastWrite = future.then<void>((_) {});
    } catch (_) {}
  }

  static String? _read(String baseKey, String? scopeKey) {
    if (_isCurrentScope(scopeKey)) return WebDavStore.readScopedRecord(baseKey);
    return WebDavStore.readScopedRecordAt(baseKey, scopeKey!);
  }

  /// 等书签、索引与墓碑全部真正落盘（备份/恢复返回前调用）。
  static Future<void> flushWrites() async {
    while (true) {
      final pending = _lastWrite;
      if (pending == null) return;
      await pending;
      if (identical(_lastWrite, pending)) return;
    }
  }

  /// 书路径索引：书签主键里含 djb2 哈希，无法从键反推书路径；索引让全量打包
  /// 不漏掉「加了书签但还没产生播放进度/置顶」的书。旧数据没有索引时由调用方
  /// 把进度书与置顶书路径作为 [knownBookPaths] 传进 [loadAll] 补齐。
  static const String _indexKey = 'webdav_bookmark_books';

  static List<String> _loadIndex(String? scopeKey) {
    final raw = _read(_indexKey, scopeKey);
    if (raw == null || raw.isEmpty) return <String>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <String>[];
      return [
        for (final item in decoded)
          if (item is String && item.isNotEmpty) item,
      ];
    } catch (_) {
      return <String>[];
    }
  }

  static void _touchIndex(String bookPath, String? scopeKey) {
    final index = _loadIndex(scopeKey);
    if (index.contains(bookPath)) return;
    index.add(bookPath);
    _write(_indexKey, jsonEncode(index), scopeKey);
  }

  static void _save(String bookPath, List<WebDavBookmark> bookmarks, {String? scopeKey}) {
    final json = jsonEncode([for (final b in bookmarks) b.toJson()]);
    if (_isCurrentScope(scopeKey)) {
      WebDavStore.writeScopedRecord(_key(bookPath), json);
    } else {
      WebDavStore.writeScopedRecordAt(_key(bookPath), json, scopeKey!);
    }
    _touchIndex(bookPath, scopeKey);
  }

  /// 一条书签的全局稳定身份：书路径 + 文件 + 创建毫秒。同一书签在不同设备
  /// 上用同一身份去重；删除后也不会被「同位置新加」的另一条误伤（时间不同）。
  static String keyOf(WebDavBookmark bookmark) =>
      '${bookmark.bookPath}\u0000${bookmark.filePath}\u0000${bookmark.createdAt.millisecondsSinceEpoch}';

  static const String _tombstoneKey = 'webdav_bookmark_tombstones';

  /// 墓碑保留 180 天：足够覆盖换机/多设备同步窗口，又不会无限膨胀。
  static const Duration tombstoneRetention = Duration(days: 180);

  static Map<String, int> loadTombstones({String? scopeKey}) {
    final raw = _read(_tombstoneKey, scopeKey);
    if (raw == null || raw.isEmpty) return <String, int>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, int>{};
      final result = <String, int>{};
      decoded.forEach((key, value) {
        if (key is String && key.isNotEmpty && key.length <= 1200 && value is num) {
          final ms = value.toInt();
          if (ms > 0) result[key] = ms;
        }
      });
      return result;
    } catch (_) {
      return <String, int>{};
    }
  }

  static void _saveTombstones(Map<String, int> tombstones, String? scopeKey) {
    final cutoff = DateTime.now().millisecondsSinceEpoch - tombstoneRetention.inMilliseconds;
    tombstones.removeWhere((key, at) => at < cutoff);
    _write(_tombstoneKey, jsonEncode(tombstones), scopeKey);
  }

  static void _recordTombstones(Iterable<WebDavBookmark> removed, String? scopeKey) {
    final items = removed.toList();
    if (items.isEmpty) return;
    final tombstones = loadTombstones(scopeKey: scopeKey);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final b in items) {
      tombstones[keyOf(b)] = nowMs;
    }
    _saveTombstones(tombstones, scopeKey);
  }

  /// 本地书签增删回调（由 WebDavProgressBackup 挂接 3 秒防抖同步；测试默认 null）。
  static void Function()? onLocalChange;

  /// 加一条（新的在最前面），超出上限丢最旧的。
  static void add(WebDavBookmark bookmark, {String? scopeKey}) {
    final list = load(bookmark.bookPath, scopeKey: scopeKey);
    list.insert(0, bookmark);
    if (list.length > maxPerBook) list.removeRange(maxPerBook, list.length);
    _save(bookmark.bookPath, list, scopeKey: scopeKey);
    onLocalChange?.call();
  }

  static void remove(String bookPath, WebDavBookmark bookmark, {String? scopeKey}) {
    final list = load(bookPath, scopeKey: scopeKey);
    // 同一集可能有多条，按创建时间区分。
    final removed = list
        .where((b) => b.filePath == bookmark.filePath && b.createdAt == bookmark.createdAt)
        .toList();
    list.removeWhere((b) => b.filePath == bookmark.filePath && b.createdAt == bookmark.createdAt);
    _save(bookPath, list, scopeKey: scopeKey);
    _recordTombstones(removed, scopeKey);
    if (removed.isNotEmpty) onLocalChange?.call();
  }

  static void clear(String bookPath, {String? scopeKey}) {
    final removed = load(bookPath, scopeKey: scopeKey);
    _save(bookPath, <WebDavBookmark>[], scopeKey: scopeKey);
    _recordTombstones(removed, scopeKey);
    if (removed.isNotEmpty) onLocalChange?.call();
  }

  /// 当前书库全部书签（按创建时间新→旧），含索引书与 [knownBookPaths] 里的书。
  static List<WebDavBookmark> loadAll({String? scopeKey, Iterable<String> knownBookPaths = const []}) {
    final bookPaths = <String>{
      ..._loadIndex(scopeKey),
      for (final p in knownBookPaths)
        if (p.isNotEmpty) p,
    };
    final byKey = <String, WebDavBookmark>{};
    for (final bookPath in bookPaths) {
      for (final b in load(bookPath, scopeKey: scopeKey)) {
        byKey.putIfAbsent(keyOf(b), () => b);
      }
    }
    final all = byKey.values.toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return all;
  }

  /// 跨设备合并书签与删除墓碑（墓碑集合取并集，命中墓碑的书签不落地）：
  /// - 本设备删掉、其他设备还留着的书签会被墓碑清掉；
  /// - 其他设备新加的书签合并进来（按键去重、每本仍受 [maxPerBook] 上限约束）。
  /// 返回新增/因墓碑或上限移除的本地条数。
  static ({int added, int removed}) merge({
    required List<WebDavBookmark> incoming,
    required Map<String, int> incomingTombstones,
    String? scopeKey,
    Iterable<String> localKnownBookPaths = const [],
  }) {
    final tombstones = loadTombstones(scopeKey: scopeKey);
    for (final entry in incomingTombstones.entries) {
      if (entry.key.isEmpty || entry.key.length > 1200 || entry.value <= 0) continue;
      final prev = tombstones[entry.key];
      if (prev == null || entry.value > prev) tombstones[entry.key] = entry.value;
    }
    _saveTombstones(tombstones, scopeKey);

    final localByBook = <String, List<WebDavBookmark>>{};
    for (final b in loadAll(scopeKey: scopeKey, knownBookPaths: localKnownBookPaths)) {
      localByBook.putIfAbsent(b.bookPath, () => <WebDavBookmark>[]).add(b);
    }
    final incomingByBook = <String, List<WebDavBookmark>>{};
    for (final b in incoming) {
      if (b.bookPath.isEmpty) continue;
      incomingByBook.putIfAbsent(b.bookPath, () => <WebDavBookmark>[]).add(b);
    }
    final allBooks = <String>{...localByBook.keys, ...incomingByBook.keys};
    var added = 0;
    var removed = 0;
    for (final bookPath in allBooks) {
      final local = localByBook[bookPath] ?? const <WebDavBookmark>[];
      final localKeys = {for (final b in local) keyOf(b)};
      final byKey = <String, WebDavBookmark>{
        for (final b in local)
          if (!tombstones.containsKey(keyOf(b))) keyOf(b): b,
      };
      for (final b in incomingByBook[bookPath] ?? const <WebDavBookmark>[]) {
        final k = keyOf(b);
        if (tombstones.containsKey(k)) continue;
        byKey.putIfAbsent(k, () => b);
      }
      final merged = byKey.values.toList()
        ..sort((a, b) {
          final byTime = b.createdAt.compareTo(a.createdAt);
          return byTime != 0 ? byTime : a.filePath.compareTo(b.filePath);
        });
      if (merged.length > maxPerBook) merged.removeRange(maxPerBook, merged.length);
      final mergedKeys = {for (final b in merged) keyOf(b)};
      added += mergedKeys.difference(localKeys).length;
      removed += localKeys.difference(mergedKeys).length;
      _save(bookPath, merged, scopeKey: scopeKey);
    }
    return (added: added, removed: removed);
  }
}
