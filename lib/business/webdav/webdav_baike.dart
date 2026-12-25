import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import 'package:echoread/business/utils/log_utils.dart';

/// 百度百科源（BaikeLemmaCardApi 官方开放接口，无鉴权）。
/// 强项是**书籍简介**与词条配图：书名搜索命中词条后补简介/封面。
class BaikeEntry {
  const BaikeEntry({
    required this.title,
    this.abstract = '',
    this.photoUrl = '',
  });

  final String title;
  final String abstract;
  final String photoUrl;
}

class BaikeApi {
  /// 解析词条响应（纯函数供单测）：errno!=0 / 缺 abstract → null。
  @visibleForTesting
  static BaikeEntry? parseEntry(dynamic decoded, {String fallbackTitle = ''}) {
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded['errno'] != 0) return null;
    final abstract = decoded['abstract'] is String ? decoded['abstract'] as String : '';
    if (abstract.isEmpty) return null;
    return BaikeEntry(
      title: decoded['lemmaTitle'] is String ? decoded['lemmaTitle'] as String : fallbackTitle,
      abstract: abstract,
      photoUrl: decoded['photo'] is String ? decoded['photo'] as String : '',
    );
  }

  BaikeApi._();

  /// 开放接口的公共 appid（业界通用的演示凭据）。
  static const int _appId = 379020;

  /// 查词条：命中返回 [BaikeEntry]；未命中/错误返回 null（简介源，失败不致命）。
  static Future<BaikeEntry?> lookup(String keyword, {http.Client? client}) async {
    final ownClient = client == null;
    final http.Client httpClient = client ?? http.Client();
    try {
      final uri = Uri.parse('https://baike.baidu.com/api/openapi/BaikeLemmaCardApi').replace(
        queryParameters: {
          'scope': '103',
          'format': 'json',
          'appid': '$_appId',
          'bk_key': keyword,
          'bk_length': '600',
        },
      );
      final response =
          await httpClient.get(uri, headers: const {'Accept': 'application/json'}).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      return parseEntry(decoded, fallbackTitle: keyword);
    } catch (e) {
      LogUtils.logw('BAIKE', 'lookup failed: ${e.runtimeType}');
      return null;
    } finally {
      if (ownClient) httpClient.close();
    }
  }
}
