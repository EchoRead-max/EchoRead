import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import 'package:echoread/business/utils/log_utils.dart';

/// Apple 播客源（iTunes Search API 官方接口，无鉴权、结构化 JSON、无反爬）。
/// 大量有声书以播客形式上架；封面 100x100 可替换成 600x600 大图。
class ApplePodcast {
  const ApplePodcast({
    required this.trackId,
    required this.title,
    this.author = '',
    this.artworkUrl = '',
    this.genre = '',
  });

  final int trackId;
  final String title;
  final String author;
  final String artworkUrl;
  final String genre;

  /// 搜索结果给的是 100x100 角标，替换成 600x600 大图（官方 URL 约定）。
  String get bigArtworkUrl => artworkUrl.replaceAll('100x100', '600x600');
}

class ApplePodcastApi {
  /// 解析搜索响应（纯函数供单测）：过滤空标题/非法 id。
  @visibleForTesting
  static List<ApplePodcast> parseResults(dynamic decoded) {
    if (decoded is! Map<String, dynamic>) return const [];
    final results = decoded['results'];
    if (results is! List) return const [];
    return [
      for (final item in results)
        if (item is Map<String, dynamic>)
          ApplePodcast(
            trackId: item['collectionId'] is int
                ? item['collectionId'] as int
                : int.tryParse('${item['collectionId']}') ?? 0,
            title: item['collectionName'] is String ? item['collectionName'] as String : '',
            author: item['artistName'] is String ? item['artistName'] as String : '',
            artworkUrl: item['artworkUrl100'] is String ? item['artworkUrl100'] as String : '',
            genre: item['primaryGenreName'] is String ? item['primaryGenreName'] as String : '',
          ),
    ].where((p) => p.title.isNotEmpty && p.trackId > 0).toList();
  }

  ApplePodcastApi._();

  /// 搜播客：`media=podcast&country=CN&limit=8`。
  static Future<List<ApplePodcast>> search(String keyword, {http.Client? client}) async {
    final ownClient = client == null;
    final http.Client httpClient = client ?? http.Client();
    try {
      final uri = Uri.parse('https://itunes.apple.com/search').replace(queryParameters: {
        'term': keyword,
        'media': 'podcast',
        'country': 'CN',
        'limit': '8',
      });
      final response =
          await httpClient.get(uri, headers: const {'Accept': 'application/json'}).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        throw const AppleApiError('Apple 播客搜索 HTTP 非法状态');
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      return parseResults(decoded);
    } catch (e) {
      LogUtils.logw('APPLE', 'podcast search failed: ${e.runtimeType}');
      // 失败要抛给调用方：返回空列表会被当成「明确没搜到」，把书标记成
      // 已自动检查，之后网络恢复也不会再试。
      rethrow;
    } finally {
      // 自己建的 client 自己关：每次搜索漏一个连接池会累积文件句柄。
      if (ownClient) httpClient.close();
    }
  }
}

class AppleApiError implements Exception {
  const AppleApiError(this.message);
  final String message;
  @override
  String toString() => message;
}
