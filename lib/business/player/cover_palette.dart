import 'dart:async';
import 'dart:math' as math;
import 'dart:io';
import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/utils/log_utils.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:echoread/business/webdav/webdav_ui.dart';
import 'package:flutter/material.dart';

/// 封面取色与对比度保护：纯颜色数学部分不依赖平台通道，可直接单测；
/// 解码部分把封面缩到 24×24 再统计主色桶，开销极小。
class CoverPalette {
  CoverPalette._();

  /// WCAG 相对亮度（0~1）。
  static double relativeLuminance(Color color) {
    double channel(double v) =>
        v <= 0.03928 ? v / 12.92 : _pow((v + 0.055) / 1.055, 2.4);
    return 0.2126 * channel(color.r) +
        0.7152 * channel(color.g) +
        0.0722 * channel(color.b);
  }

  static double _pow(double base, double exp) {
    return math.pow(base, exp).toDouble();
  }

  static double contrastRatio(Color a, Color b) {
    final la = relativeLuminance(a);
    final lb = relativeLuminance(b);
    final lighter = la >= lb ? la : lb;
    final darker = la >= lb ? lb : la;
    return (lighter + 0.05) / (darker + 0.05);
  }

  /// 把封面主色压成深色背景顶部色，并保证对白色文字的对比度 >= 7:1（AAA 级）。
  static Color safeTopTint(
    Color accent, {
    Color darkBase = const Color(0xFF101115),
  }) {
    var tint = Color.lerp(accent, darkBase, 0.80)!;
    // 若某些高明度高饱和颜色混完仍偏亮，继续向黑色压，直到白字对比度达标。
    var guard = 0;
    while (contrastRatio(Colors.white, tint) < 7.0 && guard < 20) {
      tint = Color.lerp(tint, const Color(0xFF000000), 0.15)!;
      guard++;
    }
    return tint;
  }

  /// 从 RGBA8888 像素缓冲里挑「最有代表性、又不太灰/太白/太黑」的主色：
  /// 按 32 级桶量化，得分 = 桶内像素数 × (1 + 饱和度权重)，返回得分最高桶的平均 RGB。
  static Color? dominantFromRgba(List<int> rgba, {int pixelCountHint = 0}) {
    final count = pixelCountHint > 0 ? pixelCountHint : rgba.length ~/ 4;
    if (count <= 0 || rgba.length < 4) return null;
    final buckets =
        <int, ({int count, int rSum, int gSum, int bSum, double satSum})>{};
    for (var i = 0; i < count * 4 && i + 3 < rgba.length; i += 4) {
      final r = rgba[i];
      final g = rgba[i + 1];
      final b = rgba[i + 2];
      final a = rgba[i + 3];
      if (a < 128) continue;
      final maxC = r > g ? (r > b ? r : b) : (g > b ? g : b);
      final minC = r < g ? (r < b ? r : b) : (g < b ? g : b);
      if (maxC < 18 || minC > 240) continue; // 跳过纯黑阴影与纯白底
      final sat = maxC - minC;
      final key = ((r >> 5) << 10) | ((g >> 5) << 5) | (b >> 5);
      final prev = buckets[key];
      buckets[key] = (
        count: (prev?.count ?? 0) + 1,
        rSum: (prev?.rSum ?? 0) + r,
        gSum: (prev?.gSum ?? 0) + g,
        bSum: (prev?.bSum ?? 0) + b,
        satSum: (prev?.satSum ?? 0) + sat,
      );
    }
    if (buckets.isEmpty) return null;
    double bestScore = -1;
    int? bestKey;
    buckets.forEach((key, b) {
      final avgSat = b.satSum / b.count;
      // 饱和一点的色彩桶加权更高，避免大片米白/灰背景盖过真正的主题色。
      final score = b.count * (1.0 + avgSat / 85.0);
      if (score > bestScore) {
        bestScore = score;
        bestKey = key;
      }
    });
    final winner = buckets[bestKey]!;
    return Color.fromARGB(
      255,
      (winner.rSum / winner.count).round().clamp(0, 255),
      (winner.gSum / winner.count).round().clamp(0, 255),
      (winner.bSum / winner.count).round().clamp(0, 255),
    );
  }

  static final Map<String, Color?> _memoryCache = <String, Color?>{};

  static void resetForTesting() => _memoryCache.clear();

  /// 测试可注入的字节解码器：默认用 dart:ui instantiateImageCodec。
  static Future<Color?> Function(List<int> bytes)? decodeBytesOverride;

  /// 从封面图片字节提取主色（解码到 24×24）。
  static Future<Color?> accentFromBytes(List<int> bytes) async {
    final override = decodeBytesOverride;
    if (override != null) return override(bytes);
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
        targetWidth: 24,
        targetHeight: 24,
      );
      final frame = await codec.getNextFrame();
      try {
        final data = await frame.image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (data == null) return null;
        // 必须按 ByteData 自己的 offset/length 取：底层 buffer 可能比这份
        // 像素数据大，直接 asUint8List() 会把后面的脏字节也算进像素统计。
        return dominantFromRgba(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        );
      } finally {
        frame.image.dispose();
      }
    } catch (e) {
      LogUtils.loge('COVER', 'palette decode failed: $e');
      return null;
    } finally {
      codec?.dispose();
    }
  }

  /// 解析当前 MediaItem 对应的封面主色：优先本地封面文件（自定义/目录缓存），
  /// 其次 file:// artUri；带内存缓存。失败返回 null，由调用方回退主题色。
  static Future<Color?> extractForItem(MediaItem? item) async {
    if (item == null) return null;
    final extras = item.extras;
    final bookPath = extras?['webdavBookPath'] as String? ?? '';
    final extrasScope = extras?['webdavScopeKey'] as String?;
    final scopeKey = extrasScope != null && extrasScope.isNotEmpty
        ? extrasScope
        : WebDavStore.currentScopeKey;

    File? candidate;
    if (bookPath.isNotEmpty) {
      candidate = await BookCover.resolveLocalCover(bookPath, scopeKey);
    }
    final localFile = candidate ?? _fileFromArtUri(item.artUri);
    if (localFile == null) return null;
    final path = localFile.path;
    try {
      if (!await localFile.exists()) return null;
      final len = await localFile.length();
      if (len <= 0 || len > 30 * 1024 * 1024) return null;
      final cacheKey = '$path@$len';
      if (_memoryCache.containsKey(cacheKey)) return _memoryCache[cacheKey];
      if (_memoryCache.length > 120) _memoryCache.clear();
      final accent = await accentFromBytes(await localFile.readAsBytes());
      _memoryCache[cacheKey] = accent;
      return accent;
    } catch (e) {
      LogUtils.loge('COVER', 'palette extract failed: $e');
      return null;
    }
  }

  static File? _fileFromArtUri(Uri? artUri) {
    if (artUri == null || artUri.scheme != 'file') return null;
    try {
      return File.fromUri(artUri);
    } catch (_) {
      return null;
    }
  }
}

/// 随封面主色平滑过渡的播放页深色背景：取色异步完成/切歌时交叉淡入，
/// 所有文字区域所在渐变都经过 [CoverPalette.safeTopTint] 保证白字对比度。
class CoverBackgroundGradient extends StatefulWidget {
  const CoverBackgroundGradient({
    super.key,
    required this.fallbackAccent,
    this.mediaItem,
  });

  final Color fallbackAccent;
  final MediaItem? mediaItem;

  @override
  State<CoverBackgroundGradient> createState() =>
      _CoverBackgroundGradientState();
}

class _CoverBackgroundGradientState extends State<CoverBackgroundGradient> {
  Color? _coverAccent;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadAccent());
  }

  @override
  void didUpdateWidget(covariant CoverBackgroundGradient oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaItem?.id != widget.mediaItem?.id ||
        oldWidget.mediaItem?.extras?['webdavFilePath'] !=
            widget.mediaItem?.extras?['webdavFilePath']) {
      unawaited(_loadAccent());
    }
  }

  Future<void> _loadAccent() async {
    final generation = ++_generation;
    final extracted = await CoverPalette.extractForItem(widget.mediaItem);
    if (!mounted || generation != _generation) return;
    setState(() => _coverAccent = extracted);
  }

  @override
  Widget build(BuildContext context) {
    final accent = _coverAccent ?? widget.fallbackAccent;
    final top = CoverPalette.safeTopTint(accent);
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 600),
      layoutBuilder: (currentChild, previousChildren) => Stack(
        fit: StackFit.expand,
        children: [...previousChildren, ?currentChild],
      ),
      child: DecoratedBox(
        key: ValueKey<int>(accent.toARGB32()),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [top, const Color(0xFF121318), const Color(0xFF0A0B0E)],
            stops: const [0, 0.52, 1],
          ),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              top: -140,
              left: -70,
              right: -70,
              height: 400,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      accent.withValues(alpha: 0.22),
                      accent.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
