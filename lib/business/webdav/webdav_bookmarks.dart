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

  static List<WebDavBookmark> load(String bookPath) {
    final json = WebDavStore.readScopedRecord(_key(bookPath));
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

  static void _save(String bookPath, List<WebDavBookmark> bookmarks) {
    WebDavStore.writeScopedRecord(_key(bookPath), jsonEncode([for (final b in bookmarks) b.toJson()]));
  }

  /// 加一条（新的在最前面），超出上限丢最旧的。
  static void add(WebDavBookmark bookmark) {
    final list = load(bookmark.bookPath);
    list.insert(0, bookmark);
    if (list.length > maxPerBook) list.removeRange(maxPerBook, list.length);
    _save(bookmark.bookPath, list);
  }

  static void remove(String bookPath, WebDavBookmark bookmark) {
    final list = load(bookPath);
    // 同一集可能有多条，按创建时间区分。
    list.removeWhere((b) => b.filePath == bookmark.filePath && b.createdAt == bookmark.createdAt);
    _save(bookPath, list);
  }

  static void clear(String bookPath) => _save(bookPath, <WebDavBookmark>[]);
}
