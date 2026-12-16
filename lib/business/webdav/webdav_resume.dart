import 'package:echoread/business/webdav/webdav_models.dart';

/// 启动时恢复上次在听的书，用哪份清单。
///
/// * 缓存已经是整本：直接用缓存，不用等网络，没网也一样能恢复。
/// * 没网：只能用缓存，哪怕只有前几集。
/// * 其它情况：联网取完整清单（取不到再退回缓存）。
///
/// 纯函数，单独测试。[cacheTotal] 是缓存清单里记的整本文件数。
({bool useCache, bool partial}) planLaunch({
  required WebDavProgress? progress,
  required List<WebDavEntry> cached,
  required int? cacheTotal,
  required bool offline,
}) {
  final complete = cacheTotal != null && cached.isNotEmpty && cached.length >= cacheTotal;
  if (complete) return (useCache: true, partial: false);
  if (offline) return (useCache: true, partial: true);
  return (useCache: false, partial: true);
}
