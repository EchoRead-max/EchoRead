import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'package:echoread/business/utils/log_utils.dart';

/// 矢量书封兜底：刮削链全空时按书名本地生成一张封面——
/// 6 套配色按书名哈希选取，深色底 + 双层波浪 + 居中书名（自动换行 ≤4 行）。
/// 纯 Canvas 绘制，不依赖网络与字体包（用系统字体）。
class WebDavVectorCover {
  WebDavVectorCover._();

  static const Size _size = Size(600, 600);

  /// 6 套配色（底色 / 波浪 / 文字）。
  static const List<List<Color>> _palettes = [
    [Color(0xFF244D3D), Color(0xFF3B7A5F), Color(0xFFF4F3ED)],
    [Color(0xFF2C3E6B), Color(0xFF4A6BB0), Color(0xFFEFF1F7)],
    [Color(0xFF6B3A3A), Color(0xFFA86060), Color(0xFFF9F0EE)],
    [Color(0xFF4A3B6B), Color(0xFF7A63AE), Color(0xFFF2EFF7)],
    [Color(0xFF5B4A2C), Color(0xFF9C8552), Color(0xFFF9F5EC)],
    [Color(0xFF1F4A5B), Color(0xFF3D7A96), Color(0xFFEDF5F7)],
  ];

  static List<Color> _paletteFor(String name) {
    var hash = 0;
    for (final code in name.codeUnits) {
      hash = (hash * 31 + code) & 0x7FFFFFFF;
    }
    return _palettes[hash % _palettes.length];
  }

  /// 生成 600x600 PNG 到临时文件；失败返回 null。
  static Future<File?> generate(String bookName) async {
    try {
      final name = bookName.trim().isEmpty ? '听书' : bookName.trim();
      final palette = _paletteFor(name);
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder, Offset.zero & _size);

      // 底色。
      final bgPaint = Paint()..color = palette[0];
      canvas.drawRect(Offset.zero & _size, bgPaint);

      // 双层波浪（装饰）。
      final wavePaint = Paint()..color = palette[1].withValues(alpha: 0.55);
      _drawWave(canvas, _size.height * 0.62, _size.height * 0.10, 2.2, wavePaint);
      final wavePaint2 = Paint()..color = palette[1].withValues(alpha: 0.30);
      _drawWave(canvas, _size.height * 0.78, _size.height * 0.13, 1.6, wavePaint2);

      // 书名：垂直中上区域，自动换行，最多 4 行，缩字号到放得下。
      final textSpan = TextSpan(
        text: name,
        style: TextStyle(
          fontSize: 64,
          fontWeight: FontWeight.w700,
          height: 1.25,
          color: palette[2],
        ),
      );
      final maxWidth = _size.width - 96;
      var tp = TextPainter(
        text: textSpan,
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
        maxLines: 4,
        ellipsis: '…',
      )..layout(maxWidth: maxWidth);
      try {
        for (var size = 64.0; size >= 36 && tp.height > _size.height * 0.5; size -= 6) {
          // 被替换掉的 TextPainter 不再使用，释放它持有的原生段落资源。
          tp.dispose();
          tp = TextPainter(
            text: TextSpan(
              text: name,
              style: TextStyle(
                fontSize: size,
                fontWeight: FontWeight.w700,
                height: 1.25,
                color: palette[2],
              ),
            ),
            textAlign: TextAlign.center,
            textDirection: TextDirection.ltr,
            maxLines: 4,
            ellipsis: '…',
          )..layout(maxWidth: maxWidth);
        }
        tp.paint(canvas, Offset((_size.width - tp.width) / 2, _size.height * 0.30 - tp.height / 2));

        final picture = recorder.endRecording();
        final image = await picture.toImage(_size.width.toInt(), _size.height.toInt());
        try {
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          if (bytes == null) return null;

          final dir = await Directory.systemTemp.createTemp('echoread_vcover_');
          final file = File('${dir.path}${Platform.pathSeparator}cover.png');
          await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
          return file;
        } finally {
          // 600x600 的 GPU 图像/录制资源不释放会累积（反复刮削时尤其明显）。
          image.dispose();
          picture.dispose();
        }
      } finally {
        // 段落已经画进 picture；即使光栅化中途抛错也要释放最后一个 TextPainter。
        tp.dispose();
      }
    } catch (e) {
      LogUtils.loge('COVER', 'vector cover generate failed: ${e.runtimeType}');
      return null;
    }
  }

  /// 一条正弦波浪：从 (0, baseY) 沿 x 起伏到 (width, baseY±amp)。
  static void _drawWave(Canvas canvas, double baseY, double amp, double freq, Paint paint) {
    final path = ui.Path()..moveTo(0, _size.height);
    path.lineTo(0, baseY);
    for (var x = 0.0; x <= _size.width; x += 8) {
      path.lineTo(x, baseY - math.sin(x / _size.width * math.pi * freq) * amp);
    }
    path.lineTo(_size.width, _size.height);
    path.close();
    canvas.drawPath(path, paint);
  }
}
