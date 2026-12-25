import 'dart:convert';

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

  static void _save(String bookPath, List<WebDavBookmark> bookmarks, {String? scopeKey}) {
    final json = jsonEncode([for (final b in bookmarks) b.toJson()]);
    if (scopeKey == null || scopeKey == WebDavStore.currentScopeKey) {
      WebDavStore.writeScopedRecord(_key(bookPath), json);
    } else {
      WebDavStore.writeScopedRecordAt(_key(bookPath), json, scopeKey);
    }
  }

  /// 加一条（新的在最前面），超出上限丢最旧的。
  static void add(WebDavBookmark bookmark, {String? scopeKey}) {
    final list = load(bookmark.bookPath, scopeKey: scopeKey);
    list.insert(0, bookmark);
    if (list.length > maxPerBook) list.removeRange(maxPerBook, list.length);
    _save(bookmark.bookPath, list, scopeKey: scopeKey);
  }

  static void remove(String bookPath, WebDavBookmark bookmark, {String? scopeKey}) {
    final list = load(bookPath, scopeKey: scopeKey);
    // 同一集可能有多条，按创建时间区分。
    list.removeWhere((b) => b.filePath == bookmark.filePath && b.createdAt == bookmark.createdAt);
    _save(bookPath, list, scopeKey: scopeKey);
  }

  static void clear(String bookPath, {String? scopeKey}) =>
      _save(bookPath, <WebDavBookmark>[], scopeKey: scopeKey);
}
