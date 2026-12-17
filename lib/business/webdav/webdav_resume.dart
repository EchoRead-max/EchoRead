import 'package:echoread/business/webdav/webdav_models.dart';

/// 启动时恢复上次在听的书，用哪份清单。
///
/// * 缓存已经是整本：直接用缓存，不用等网络，没网也一样能恢复。
/// * 没网：只能用缓存，哪怕只有前几集。
/// * 其它情况：联网取完整清单（取不到再退回缓存）。
///
/// 纯函数，单独测试。[cacheComplete] 是清单按期望文件路径集合算出的完整性；
/// 旧版清单没有期望集合时为 null，退回按 [cacheTotal] 数量判断。
({bool useCache, bool partial}) planLaunch({
  required WebDavProgress? progress,
  required List<WebDavEntry> cached,
  required int? cacheTotal,
  bool? cacheComplete,
  required bool offline,
}) {
  final complete = cacheComplete ??
      (cacheTotal != null && cached.isNotEmpty && cached.length == cacheTotal);
  if (complete) return (useCache: true, partial: false);
  if (offline) return (useCache: true, partial: true);
  return (useCache: false, partial: true);
}
