import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:echoread/business/player/cover_palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoverPalette 色彩数学', () {
    test('safeTopTint 对鲜艳高亮色均保证白字对比度 >= 7.0（AAA）', () {
      const samples = [
        Color(0xFFFF0000), // 纯红
        Color(0xFFFFFF00), // 亮黄
        Color(0xFFFFFFFF), // 纯白
        Color(0xFF00FF00), // 亮绿
        Color(0xFF00FFFF), // 青色
        Color(0xFFFF00FF), // 品红
        Color(0xFF101115), // 本就深色
      ];
      for (final accent in samples) {
        final tint = CoverPalette.safeTopTint(accent);
        final ratio = CoverPalette.contrastRatio(Colors.white, tint);
        expect(ratio, greaterThanOrEqualTo(7.0), reason: 'accent=$accent tint=$tint ratio=$ratio');
      }
    });

    test('relativeLuminance / contrastRatio 单调性与白黑锚点', () {
      expect(CoverPalette.relativeLuminance(Colors.white), closeTo(1.0, 1e-6));
      expect(CoverPalette.relativeLuminance(Colors.black), closeTo(0.0, 1e-9));
      expect(CoverPalette.contrastRatio(Colors.white, Colors.black), closeTo(21.0, 1e-6));
      final mid = CoverPalette.relativeLuminance(const Color(0xFF808080));
      expect(mid, greaterThan(CoverPalette.relativeLuminance(Colors.black)));
      expect(mid, lessThan(CoverPalette.relativeLuminance(Colors.white)));
    });

    test('dominantFromRgba 选出饱和主色，忽略透明/纯黑/纯白，全无效像素返回 null', () {
      final pixels = <int>[];
      void addPx(int r, int g, int b, int a, int times) {
        for (var i = 0; i < times; i++) {
          pixels.addAll([r, g, b, a]);
        }
      }

      addPx(205, 40, 35, 255, 30); // 主色红
      addPx(120, 122, 121, 255, 8); // 少量灰背景
      addPx(0, 255, 0, 10, 100); // 大量透明像素应忽略
      addPx(255, 255, 255, 255, 50); // 纯白忽略
      addPx(0, 0, 0, 255, 50); // 纯黑忽略
      final dominant = CoverPalette.dominantFromRgba(pixels);
      expect(dominant, isNotNull);
      expect(dominant!.r * 255, closeTo(205, 4));
      expect(dominant.g * 255, lessThan(60));

      expect(CoverPalette.dominantFromRgba([255, 255, 255, 255, 0, 0, 0, 255]), isNull);
      expect(CoverPalette.dominantFromRgba(const []), isNull);
    });

    test('extractForItem：file:// artUri 读取封面、走 decodeBytesOverride 且按路径+长度缓存', () async {
      final dir = await Directory.systemTemp.createTemp('cover_palette_test_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/cover.bin');
      await file.writeAsBytes(List<int>.filled(64, 7));
      final expected = const Color(0xFF336699);
      var decodeCalls = 0;
      CoverPalette.decodeBytesOverride = (bytes) async {
        decodeCalls++;
        expect(bytes, hasLength(64));
        return expected;
      };
      addTearDown(() => CoverPalette.decodeBytesOverride = null);
      CoverPalette.resetForTesting();

      final item = MediaItem(id: '1', title: 't', artUri: file.uri);
      final c1 = await CoverPalette.extractForItem(item);
      final c2 = await CoverPalette.extractForItem(item);
      expect(c1, expected);
      expect(c2, expected);
      expect(decodeCalls, 1, reason: '第二次命中内存缓存');

      // 无 artUri 且无 bookPath → null；网络 http artUri 不读取
      expect(await CoverPalette.extractForItem(const MediaItem(id: 'n', title: 'n')), isNull);
      expect(await CoverPalette.extractForItem(MediaItem(
        id: 'http',
        title: 'n',
        artUri: Uri.parse('https://example.com/a.jpg'),
      )), isNull);
    });
  });

  testWidgets('CoverBackgroundGradient 使用 fallbackAccent 平滑过渡且无异常', (tester) async {
    const red = Color(0xFF882222);
    const blue = Color(0xFF223388);
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: CoverBackgroundGradient(fallbackAccent: red)),
    ));
    await tester.pump();

    BoxDecoration decoOfTopBox() {
      final box = tester.widget<DecoratedBox>(find.descendant(
        of: find.byType(CoverBackgroundGradient),
        matching: find.byType(DecoratedBox),
      ).first);
      return box.decoration as BoxDecoration;
    }

    LinearGradient gradient = decoOfTopBox().gradient as LinearGradient;
    expect(gradient.colors.first, CoverPalette.safeTopTint(red));

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: CoverBackgroundGradient(fallbackAccent: blue)),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 700));
    expect(tester.takeException(), isNull);
  });
}
