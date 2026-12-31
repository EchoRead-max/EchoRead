import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/utils/storage_space.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_cache_manager.dart';
import 'package:echoread/business/webdav/webdav_models.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

/// 音频扫描（静音段 + 整册响度）：调原生 `echoread/audio_scan` 通道读本地
/// 缓存文件的 PCM，得到
///   * 静音段表 `segments`（毫秒，`[[起,止],…]`，段长 ≥0.8s、低于 -45 dBFS）；
///   * 整册平均响度 `meanDbfs`（供响度均衡用）。
///
/// 结果按文件缓存成 `<缓存根>/webdav_silence/<书库>/<djb2>.json`，带
/// `etag`/`size` 版本：服务器上文件没换就直接用表，换了才重扫。
///
/// 只有 iOS 实现了原生扫描（Android 通道返回未实现）；通道不在（测试环境/
/// 旧版本）一律返回 null，功能自动关闭，不报错。
class WebDavAudioScan {
  WebDavAudioScan._();

  static const MethodChannel _channel = MethodChannel('echoread/audio_scan');

  /// 段表缓存目录（相对缓存根），init 时解析一次。
  static const String _dirName = 'webdav_silence';
  static Directory? _root;

  /// 扫描函数（测试注入；默认走原生通道）。
  @visibleForTesting
  static Future<WebDavAudioScanTable?> Function(File file)? nativeScanForTesting;

  /// main() 里调一次：解析段表缓存目录。
  ///
  /// 目录在这里就建出来并排除 iCloud 备份：段表是可再生的派生数据，不该占
  /// 用户备份空间；同时避免第一次扫描时因为目录不存在而写失败。
  static Future<void> init() async {
    try {
      final root = await WebDavCacheManager.cacheRoot();
      // 和 webdav_chapters 一样放在缓存根旁边：webdav_cache 下面只放「书目录」，
      // 放在里面会被旧目录迁移 / 缓存列表当成一本已缓存的书。
      final dir = Directory(_join(root.parent.path, _dirName));
      if (!await dir.exists()) await dir.create(recursive: true);
      await StorageSpace.excludeFromBackup(dir.path);
      _root = dir;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'silence cache root failed: $e');
    }
  }

  /// 测试用：直接指定段表缓存目录（null = 关闭缓存读写）。
  @visibleForTesting
  static void setRootForTesting(Directory? root) => _root = root;

  /// 扫描（带缓存的）一本书的某个文件。
  ///
  /// [entry] 用于版本标识（etag/size；取不到也能用，只是服务器换文件后不会
  /// 自动重扫）。缓存有效直接返回；文件没缓存过返回 null。
  static Future<WebDavAudioScanTable?> scanFile(
    WebDavConfig config,
    String bookPath,
    WebDavEntry entry, {
    String? scopeKey,
    bool force = false,
  }) async {
    final scope = scopeKey ?? WebDavApi(config).scopeKey;
    if (!force) {
      final cached = loadCached(scope, entry);
      if (cached != null) return cached;
    }

    final dir = await WebDavCacheManager.existingBookDir(bookPath, scopeKey: scope);
    if (dir == null) return null;
    final rel = entry.hrefPath.startsWith('$bookPath/')
        ? entry.hrefPath.substring(bookPath.length + 1)
        : entry.hrefPath;
    final file = File(WebDavCacheManager.localFilePath(dir, rel));
    if (!await file.exists()) return null;
    if (entry.contentLength != null && entry.contentLength! > audioScanMaxBytes) return null;
    // 服务器没给文件大小（contentLength 为 null）时用本地实际大小兜底：
    // 几小时的整册 PCM 扫一遍要很久，不能因为清单缺大小就放行。
    try {
      if (await file.length() > audioScanMaxBytes) return null;
    } catch (e) {
      LogUtils.loge('WEBDAV', 'silence scan size check failed: $e');
    }

    final table = await _scanNative(file);
    if (table != null) await _saveCache(scope, entry, table);
    return table;
  }

  /// 读缓存的段表；没有或版本对不上（服务器文件换过）返回 null。同步：跳过
  /// 判定每个节拍都要查，不能是异步。
  static WebDavAudioScanTable? loadCached(String scope, WebDavEntry entry) {
    final root = _root;
    if (root == null) return null;
    try {
      final file = File(_join(_join(root.path, scope), '${WebDavApi.djb2Hex(entry.hrefPath)}.json'));
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return null;
      final cachedEtag = decoded['etag'] is String ? decoded['etag'] as String : '';
      final cachedSize = decoded['size'] is int ? decoded['size'] as int : null;
      final cachedLm = decoded['lm'] is String ? decoded['lm'] as String : '';
      // 版本比对：双方都有且不同 → 过期；扫描时没记上版本、这次知道了 → 也重扫
      // （宁可多扫一次，不把换过内容的文件当没换）。Last-Modified 兜住没有
      // ETag 的服务器：文件被原地替换但大小不变时，旧段表不能继续用。
      // 任何一侧有版本、另一侧没有，都不能证明是同一份文件：重扫一次，
      // 避免扩展队列/离线重建出来的条目（不带 ETag/LM）误用旧段表。
      if (entry.etag.isNotEmpty) {
        // 有强 ETag 就以它为准；LM 变化但 ETag 相同说明内容没变。
        if (entry.etag != cachedEtag) return null;
      } else if (cachedEtag.isNotEmpty) {
        return null;
      } else if (entry.lastModified.isNotEmpty && entry.lastModified != cachedLm) {
        return null;
      } else if (entry.lastModified.isEmpty && cachedLm.isNotEmpty) {
        return null;
      }
      if (cachedSize != entry.contentLength) return null;
      final segs = decoded['segments'];
      if (segs is! List) return null;
      return WebDavAudioScanTable(
        segments: [
          for (final seg in segs)
            if (seg is List && seg.length >= 2) [for (final v in seg) (v is num ? v.toInt() : 0)],
        ],
        meanDbfs: decoded['meanDbfs'] is num ? (decoded['meanDbfs'] as num).toDouble() : null,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _saveCache(String scope, WebDavEntry entry, WebDavAudioScanTable table) async {
    final root = _root;
    if (root == null) return;
    File? tmp;
    try {
      final dir = Directory(_join(root.path, scope));
      if (!await dir.exists()) await dir.create(recursive: true);
      final target = File(_join(dir.path, '${WebDavApi.djb2Hex(entry.hrefPath)}.json'));
      // 临时文件名带 pid + 微秒时间戳：两路并发写同一集时不会互踩同一个 .tmp。
      tmp = File('${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
      // 先写临时文件再原子替换：写到一半被杀掉，留下的还是上一份完整段表。
      // 异步写盘，不在 UI isolate 上同步阻塞（段表可能有几万字节）。
      await tmp.writeAsString(
        jsonEncode({
          'v': 1,
          'etag': entry.etag,
          'lm': entry.lastModified,
          'size': entry.contentLength,
          'meanDbfs': table.meanDbfs,
          'segments': table.segments,
        }),
        flush: true,
      );
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
    } catch (e) {
      LogUtils.loge('WEBDAV', 'save silence table failed: $e');
      final leftover = tmp;
      if (leftover != null) {
        try {
          if (await leftover.exists()) await leftover.delete();
        } catch (_) {}
      }
    }
  }

  static Future<WebDavAudioScanTable?> _scanNative(File file) async {
    final override = nativeScanForTesting;
    if (override != null) return override(file);
    try {
      // 整册解码是重活：给原生扫描一个总时限，卡住/超长时取消原生任务并放弃，
      // 不能让一个永不回包的通道把后台任务永远挂住。
      final raw = await _channel
          .invokeMethod('scanSilence', file.path)
          .timeout(const Duration(seconds: 180));
      if (raw is! Map) return null;
      final segs = raw['segments'];
      if (segs is! List) return null;
      return WebDavAudioScanTable(
        segments: [
          for (final seg in segs)
            if (seg is List && seg.length >= 2) [for (final v in seg) (v is num ? v.toInt() : 0)],
        ],
        meanDbfs: raw['meanDbfs'] is num ? (raw['meanDbfs'] as num).toDouble() : null,
      );
    } on TimeoutException {
      // 通知原生层停止后台解码（旧版本没有 cancelScan 会抛 MissingPlugin，忽略）。
      unawaited(_channel.invokeMethod<void>('cancelScan').catchError((Object _) {}));
      LogUtils.logw('WEBDAV', 'audio scan timed out after 180s, cancelled');
      return null;
    } catch (e) {
      // 通道不在（Android/测试/旧原生层）：功能自动关闭。
      LogUtils.log('WEBDAV', 'audio scan unavailable: $e');
      return null;
    }
  }

  static String _join(String a, String b) =>
      a.endsWith(Platform.pathSeparator) ? '$a$b' : '$a${Platform.pathSeparator}$b';
}

/// 扫描文件的大小上限：超过不扫（几百 MB 单文件的 PCM 全走一遍太久）。
const int audioScanMaxBytes = 600 * 1024 * 1024;

/// 一份扫描结果：静音段表（毫秒）+ 整册平均响度。
class WebDavAudioScanTable {
  const WebDavAudioScanTable({required this.segments, this.meanDbfs});

  final List<List<int>> segments;
  final double? meanDbfs;
}
